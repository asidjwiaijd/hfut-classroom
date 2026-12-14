import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hfut_live/classroom_core/models.dart';
import 'package:hfut_live/classroom_core/rain_client.dart';
import 'package:hfut_live/classroom_core/store.dart';
import 'package:hfut_live/cli/store.dart';

class _MockAdapter implements HttpClientAdapter {
  final Future<ResponseBody> Function(RequestOptions options) handler;

  _MockAdapter(this.handler);

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<List<int>>? requestStream,
    Future<void>? cancelFuture,
  ) => handler(options);

  @override
  void close({bool force = false}) {}
}

ResponseBody _jsonResp(
  Map<String, dynamic> body, {
  int status = 200,
  Map<String, List<String>>? headers,
}) => ResponseBody.fromString(
  jsonEncode(body),
  status,
  headers: {
    Headers.contentTypeHeader: ['application/json; charset=utf-8'],
    ...?headers,
  },
);

void main() {
  group('雨课堂 1.3.7 方案 A（verify_qr + ticket + 角色保护 + 51201/51203）', () {
    late Directory tempDir;
    late HelperStore helperStore;
    late HelperAccount acc;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('rain_137_test_');
      final agentStore = AgentStore(tempDir.path);
      await agentStore.initialize();
      helperStore = HelperStore(agentStore);
      acc = HelperAccount(
        uid: '10086',
        name: '测试同学',
        platform: HelperPlatform.rainClassroom,
        server: RainServer.changjiang,
      );
      await helperStore.saveAccount(acc);
    });

    tearDown(() async {
      await tempDir.delete(recursive: true);
    });

    test(
      '带 X-App-Flow: v3、qrContent/qrTime 完成 verify -> checkin(ticket) 全链路',
      () async {
        final calls = <RequestOptions>[];
        final dio = Dio();
        dio.httpClientAdapter = _MockAdapter((opts) async {
          calls.add(opts);
          if (opts.path.endsWith('/api/v3/app/qr-code/verify')) {
            expect(opts.headers['X-App-Flow'], 'v3');
            expect(opts.headers['buildnumber'], '2000');
            expect(
              opts.headers['xtua'],
              'client=app&tag=1.3.7&platform=Android',
            );
            final map = opts.data as Map;
            expect(
              map['qrContent'],
              'https://changjiang.yuketang.cn/v2/qr/abc',
            );
            expect(map['qrTime'], isA<int>());
            return _jsonResp({
              'code': 0,
              'msg': 'OK',
              'data': {
                'role': 5,
                'lessonId': '987654321',
                'ScanBean': {'ticket': 'tk_live_137'},
              },
            });
          }
          if (opts.path.endsWith('/api/v3/lesson/checkin')) {
            final map = opts.data as Map;
            expect(map['lessonId'], '987654321');
            expect(map['ticket'], 'tk_live_137');
            return _jsonResp(
              {
                'code': 0,
                'msg': '签到成功',
                'data': {'lessonToken': 'lt_ok'},
              },
              headers: {
                'set-auth': ['bearer_137'],
              },
            );
          }
          return _jsonResp({'code': -1});
        });

        final client = HeadlessRainClient(helperStore, dio: dio);
        final res = await client.signInByQrUrl(
          'https://changjiang.yuketang.cn/v2/qr/abc',
        );
        expect(res.results, hasLength(1));
        expect(res.results.first.success, isTrue);
        expect(calls.map((c) => c.path).toList(), [
          '/api/v3/app/qr-code/verify',
          '/api/v3/lesson/checkin',
        ]);
      },
    );

    test('51203 要求升级时不回退旧 /app/scan；51201 不合规范可回退兼容静态码', () async {
      final paths51203 = <String>[];
      final dio1 = Dio()
        ..httpClientAdapter = _MockAdapter((opts) async {
          paths51203.add(opts.path);
          return _jsonResp({'code': 51203, 'msg': '请升级到最新版本'});
        });
      final c1 = HeadlessRainClient(helperStore, dio: dio1);
      final r1 = await c1.signInByQrUrl(
        'https://changjiang.yuketang.cn/qr/old',
      );
      expect(r1.results.first.success, isFalse);
      expect(r1.results.first.message, contains('升级'));
      expect(paths51203, ['/api/v3/app/qr-code/verify']);

      final paths51201 = <String>[];
      final dio2 = Dio()
        ..httpClientAdapter = _MockAdapter((opts) async {
          paths51201.add(opts.path);
          if (opts.path.endsWith('/api/v3/app/qr-code/verify')) {
            return _jsonResp({'code': 51201, 'msg': '动态二维码不合规范'});
          }
          if (opts.path.endsWith('/api/v3/app/scan')) {
            return _jsonResp({
              'code': 0,
              'data': {'value': '555666'},
            });
          }
          if (opts.path.endsWith('/api/v3/lesson/checkin')) {
            return _jsonResp({'code': 0, 'msg': 'OK'});
          }
          return _jsonResp({'code': -1});
        });
      final c2 = HeadlessRainClient(helperStore, dio: dio2);
      final r2 = await c2.signInByQrUrl(
        'https://changjiang.yuketang.cn/qr/static',
      );
      expect(r2.results.first.success, isTrue);
      expect(paths51201, [
        '/api/v3/app/qr-code/verify',
        '/api/v3/app/scan',
        '/api/v3/lesson/checkin',
      ]);
    });

    test(
      '非学生角色（role!=5）直接跳过不调 checkin；allowLidFetch=false 不消耗 /app/scan',
      () async {
        final paths = <String>[];
        final dio = Dio()
          ..httpClientAdapter = _MockAdapter((opts) async {
            paths.add(opts.path);
            if (opts.path.endsWith('/api/v3/app/qr-code/verify')) {
              return _jsonResp({
                'code': 0,
                'data': {'role': 1, 'ticket': 'tk_teacher', 'lessonId': '111'},
              });
            }
            return _jsonResp({'code': 0});
          });
        final c = HeadlessRainClient(helperStore, dio: dio);
        final r = await c.signInByQrUrl('https://changjiang.yuketang.cn/qr/t');
        expect(r.results.first.success, isTrue);
        expect(r.results.first.message, contains('非学生'));
        expect(paths, ['/api/v3/app/qr-code/verify']);

        // ticket 缺 lessonId 且 allowLidFetch=false 时不调用 /app/scan
        final pathsNoScan = <String>[];
        final dio2 = Dio()
          ..httpClientAdapter = _MockAdapter((opts) async {
            pathsNoScan.add(opts.path);
            return _jsonResp({
              'code': 0,
              'data': {'role': 5, 'ticket': 'tk_only'},
            });
          });
        final c2 = HeadlessRainClient(helperStore, dio: dio2);
        final r2 = await c2.signInByQrUrl(
          'https://changjiang.yuketang.cn/qr/fast',
          allowLidFetch: false,
        );
        expect(r2.results.first.success, isFalse);
        expect(pathsNoScan, ['/api/v3/app/qr-code/verify']);
      },
    );

    test('verify 返回 code 0 但没有 ticket 时必须实际 checkin，失败不得误报成功', () async {
      final paths = <String>[];
      final dio = Dio()
        ..httpClientAdapter = _MockAdapter((opts) async {
          paths.add(opts.path);
          if (opts.path.endsWith('/api/v3/app/qr-code/verify')) {
            return _jsonResp({
              'code': 0,
              'msg': 'OK',
              'data': {'role': 5, 'lessonId': '654321'},
            });
          }
          if (opts.path.endsWith('/api/v3/lesson/checkin')) {
            return _jsonResp({'code': 500, 'msg': '进班失败'});
          }
          return _jsonResp({'code': -1});
        });
      final client = HeadlessRainClient(helperStore, dio: dio);
      final res = await client.signInByQrUrl(
        'https://changjiang.yuketang.cn/qr/no-ticket',
      );
      expect(res.results.single.success, isFalse);
      expect(res.results.single.message, contains('进班失败'));
      expect(paths, ['/api/v3/app/qr-code/verify', '/api/v3/lesson/checkin']);
    });

    test('雨课堂设备 uuid 在同一 store 内持久复用', () async {
      final first = helperStore.deviceUuid;
      final second = helperStore.deviceUuid;
      expect(first, isNotEmpty);
      expect(second, first);
      expect(
        await File(helperStore.store.path('helper-device-uuid.txt')).exists(),
        isTrue,
      );
    });

    test('verify 返回 code 0、没有 ticket 也没有 lessonId 时直接失败', () async {
      final paths = <String>[];
      final dio = Dio()
        ..httpClientAdapter = _MockAdapter((opts) async {
          paths.add(opts.path);
          return _jsonResp({
            'code': 0,
            'msg': 'OK',
            'data': {'role': 5},
          });
        });
      final client = HeadlessRainClient(helperStore, dio: dio);
      final res = await client.signInByQrUrl(
        'https://changjiang.yuketang.cn/qr/no-lid',
        allowLidFetch: false,
      );
      expect(res.results.single.success, isFalse);
      expect(res.results.single.message, contains('lessonId'));
      expect(paths, ['/api/v3/app/qr-code/verify', '/api/v3/app/scan']);
    });

    test(
      'verify 无 ticket 且缺 lessonId 时允许用 /app/scan 补 lessonId 再 checkin',
      () async {
        final paths = <String>[];
        final dio = Dio()
          ..httpClientAdapter = _MockAdapter((opts) async {
            paths.add(opts.path);
            if (opts.path.endsWith('/api/v3/app/qr-code/verify')) {
              return _jsonResp({
                'code': 0,
                'msg': 'OK',
                'data': {'role': 5},
              });
            }
            if (opts.path.endsWith('/api/v3/app/scan')) {
              return _jsonResp({
                'code': 0,
                'data': {'value': '777'},
              });
            }
            if (opts.path.endsWith('/api/v3/lesson/checkin')) {
              return _jsonResp({'code': 0, 'msg': 'success'});
            }
            return _jsonResp({'code': -1});
          });
        final client = HeadlessRainClient(helperStore, dio: dio);
        final res = await client.signInByQrUrl(
          'https://changjiang.yuketang.cn/qr/scan-lid',
        );
        expect(res.results.single.success, isTrue);
        expect(paths, [
          '/api/v3/app/qr-code/verify',
          '/api/v3/app/scan',
          '/api/v3/lesson/checkin',
        ]);
      },
    );
  });
}
