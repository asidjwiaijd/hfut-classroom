import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hfut_live/classroom_core/auto_sign_engine.dart';
import 'package:hfut_live/classroom_core/chaoxing_client.dart';
import 'package:hfut_live/classroom_core/easemob_msync.dart';
import 'package:hfut_live/classroom_core/models.dart';
import 'package:hfut_live/classroom_core/rain_client.dart';
import 'package:hfut_live/classroom_core/store.dart';
import 'package:hfut_live/classroom_core/webhook_notifier.dart';
import 'package:hfut_live/cli/store.dart';
import 'package:hfut_live/models/settings.dart';
import 'package:hfut_live/relay/server.dart';
import 'package:hfut_live/services/hfut_api.dart';

class _StubAdapter implements HttpClientAdapter {
  final Future<ResponseBody> Function(RequestOptions options) handler;

  _StubAdapter(this.handler);

  @override
  void close({bool force = false}) {}

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) => handler(options);
}

ResponseBody _jsonBody(Object data, {int status = 200}) {
  return ResponseBody.fromString(
    jsonEncode(data),
    status,
    headers: {
      Headers.contentTypeHeader: ['application/json; charset=utf-8'],
    },
  );
}

class _FakeMsyncClient extends EasemobMsyncClient {
  final void Function(List<EasemobActivityEvent> events, bool realtime) _emit;
  final bool _fakeConnected;
  bool started = false;
  bool stopped = false;

  _FakeMsyncClient(this._emit, {bool connected = true})
    : _fakeConnected = connected;

  @override
  bool get connected => _fakeConnected;

  @override
  Future<void> start(String uid, String password) async {
    started = true;
  }

  @override
  Future<void> stop() async {
    stopped = true;
  }

  void pushEvents(List<EasemobActivityEvent> events, {bool realtime = true}) {
    _emit(events, realtime);
  }
}

void main() {
  group('AutoSignEngine 自动签到引擎、去人脸兜底与中继接口', () {
    late Directory tempDir;
    late AgentStore agentStore;
    late HelperStore helperStore;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('auto_sign_engine_test_');
      agentStore = AgentStore(tempDir.path);
      await agentStore.initialize();
      helperStore = HelperStore(agentStore);
    });

    tearDown(() async {
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });

    test('IM 实时推送秒签 + 本地防重 + 离线收紧 45s 轮询 + need_action 告警去重', () async {
      await helperStore.saveAccount(
        const HelperAccount(
          uid: 'cx_2001',
          name: '张三',
          platform: HelperPlatform.chaoxing,
          imAccount: {'userName': 'cx_im_1', 'password': 'secret'},
        ),
      );

      var signCalls = 0;
      var otherId = 0; // 0=normal, 3=pattern
      final helperDio = Dio()
        ..httpClientAdapter = _StubAdapter((options) async {
          final uri = options.uri.toString();
          if (uri.contains('/v2/apis/active/getPPTActiveInfo')) {
            return _jsonBody({
              'result': 1,
              'data': {
                'otherId': otherId,
                'showVCode': 0,
                'openCheckFaceFlag': 0,
                'ifphoto': 0,
              },
            });
          }
          if (uri.contains('/v2/apis/sign/getAttendInfo')) {
            return _jsonBody({
              'result': 1,
              'data': {'status': 0},
            });
          }
          if (uri.contains('/pptSign/stuSignajax')) {
            signCalls++;
            return ResponseBody.fromString('success', 200);
          }
          return _jsonBody({'result': 1, 'data': {}});
        });

      final webhookRequests = <Map<String, dynamic>>[];
      final hookDio = Dio()
        ..httpClientAdapter = _StubAdapter((options) async {
          webhookRequests.add(
            jsonDecode('${options.data}') as Map<String, dynamic>,
          );
          return ResponseBody.fromString('ok', 200);
        });

      final alerts = <String>[];
      _FakeMsyncClient? fakeIm;
      var imOnline = false;

      final engine = AutoSignEngine(
        helperStore: helperStore,
        chaoxing: HeadlessChaoxingClient(helperStore, dio: helperDio),
        rain: HeadlessRainClient(helperStore, dio: helperDio),
        webhook: WebhookNotifier(dio: hookDio),
        msyncFactory: (account, onEvents) {
          fakeIm = _FakeMsyncClient(onEvents, connected: imOnline);
          return fakeIm!;
        },
        onAlert:
            ({
              required String title,
              required String body,
              required String level,
              required Map<String, dynamic> meta,
            }) {
              alerts.add(title);
            },
      );

      await engine.updateConfig(
        const AutoSignConfig(
          enabled: true,
          pollIntervalSec: 180,
          webhookUrl: 'https://example.com/hook',
        ),
      );
      await engine.start();
      addTearDown(engine.stop);

      expect(fakeIm?.started, isTrue);
      // 有 IM 凭据但长连接离线 -> 兜底轮询自动收紧至 45s
      expect(engine.hasOfflineImClient, isTrue);
      expect(engine.effectiveChaoxingPollSeconds(), 45);

      const signEv = EasemobActivityEvent(
        activeId: 'act_001',
        courseId: 'c_1',
        classId: 'cl_1',
        courseName: '计算机网络',
        title: '课堂签到',
        atype: 2,
        atypeName: '签到',
        url: 'https://mobilelearn.chaoxing.com/widget/sign/e?id=act_001',
        msgId: 'm1',
      );

      // 1) 第一次收到秒签事件：成功提交并触发告警/Webhook
      final n1 = await engine.onImActivities(
        const HelperAccount(
          uid: 'cx_2001',
          name: '张三',
          platform: HelperPlatform.chaoxing,
        ),
        const [signEv],
        realtime: true,
      );
      expect(n1, 1);
      expect(signCalls, 1);
      expect(alerts.length, 1);
      expect(alerts.first, contains('自动签到成功'));

      // 2) 同一活动二次推送：本地已签防重直接跳过
      final n2 = await engine.onImActivities(
        const HelperAccount(
          uid: 'cx_2001',
          name: '张三',
          platform: HelperPlatform.chaoxing,
        ),
        const [signEv],
        realtime: true,
      );
      expect(n2, 0);
      expect(signCalls, 1);

      // 3) 手势签到 (need_action)：首次触发 need_action 通知，第二次静默去重不刷屏
      otherId = 3;
      const patternEv = EasemobActivityEvent(
        activeId: 'act_pattern',
        courseId: 'c_1',
        classId: 'cl_1',
        courseName: '计算机网络',
        title: '手势签到',
        atype: 2,
        atypeName: '签到',
        url: '',
        msgId: 'm2',
      );
      final acc = const HelperAccount(
        uid: 'cx_2001',
        name: '张三',
        platform: HelperPlatform.chaoxing,
      );
      await engine.onImActivities(acc, const [patternEv], realtime: false);
      await engine.onImActivities(acc, const [patternEv], realtime: false);

      expect(engine.events.where((e) => e.activeId == 'act_pattern').length, 1);
      expect(alerts.where((t) => t.contains('需人工干预')).length, 1);
      await Future<void>.delayed(Duration.zero);
      expect(webhookRequests.length, 2); // 1 次 signed + 1 次 need_action
    });

    test('登录失效：轮询持续失败只告警一次，状态里可见；恢复后清零', () async {
      const cx = HelperAccount(
        uid: 'cx_exp',
        name: '王五',
        platform: HelperPlatform.chaoxing,
      );
      const rc = HelperAccount(
        uid: 'rc_exp',
        name: '王五',
        platform: HelperPlatform.rainClassroom,
        server: RainServer.changjiang,
      );
      await helperStore.saveAccount(cx);
      await helperStore.saveAccount(rc);

      var expired = true;
      final dio = Dio()
        ..httpClientAdapter = _StubAdapter((options) async {
          final uri = options.uri.toString();
          if (uri.contains('/mycourse/backclazzdata')) {
            return expired
                ? _jsonBody({'result': 0, 'msg': '请重新登录'})
                : _jsonBody({'result': 1, 'channelList': []});
          }
          if (uri.contains('/api/v3/classroom/on-lesson')) {
            return expired
                ? _jsonBody({'code': 50000, 'msg': 'no login'})
                : _jsonBody({
                    'code': 0,
                    'data': {'onLessonClassrooms': []},
                  });
          }
          return _jsonBody({'result': 1, 'data': {}});
        });
      final alerts = <String>[];
      final engine = AutoSignEngine(
        helperStore: helperStore,
        chaoxing: HeadlessChaoxingClient(helperStore, dio: dio),
        rain: HeadlessRainClient(helperStore, dio: dio),
        healthAlertAfter: Duration.zero,
        onAlert:
            ({
              required String title,
              required String body,
              required String level,
              required Map<String, dynamic> meta,
            }) {
              alerts.add('$title|$body');
            },
      );
      await engine.load();

      for (var i = 0; i < 3; i++) {
        await engine.pollChaoxingOnce();
        await engine.pollRainOnce();
      }
      expect(alerts.where((a) => a.contains('学习通 账号轮询持续失败')).length, 1);
      expect(alerts.where((a) => a.contains('雨课堂 账号轮询持续失败')).length, 1);
      final health = engine.statusPayload()['health'] as Map;
      final cxHealth = (health['cx']['accounts'] as Map)['cx_exp'] as Map;
      expect(cxHealth['ok'], isFalse);
      expect(cxHealth['failures'], 3);
      expect('${cxHealth['lastError']}', contains('请重新登录'));
      final rcHealth = (health['rain']['accounts'] as Map)['rc_exp'] as Map;
      expect('${rcHealth['lastError']}', contains('登录可能已失效'));

      expired = false;
      await engine.pollChaoxingOnce();
      await engine.pollRainOnce();
      final after = engine.statusPayload()['health'] as Map;
      expect(((after['cx']['accounts'] as Map)['cx_exp'] as Map)['ok'], isTrue);
      expect(
        ((after['rain']['accounts'] as Map)['rc_exp'] as Map)['ok'],
        isTrue,
      );
      expect(alerts.length, 2);
    });

    test('中继重启后不重复推送同一活动的「需人工干预」', () async {
      const acc = HelperAccount(
        uid: 'cx_restart',
        name: '赵六',
        platform: HelperPlatform.chaoxing,
      );
      await helperStore.saveAccount(acc);
      final dio = Dio()
        ..httpClientAdapter = _StubAdapter((options) async {
          if (options.uri.toString().contains('getPPTActiveInfo')) {
            return _jsonBody({
              'result': 1,
              'data': {'otherId': 3, 'showVCode': 0, 'ifphoto': 0},
            });
          }
          return _jsonBody({'result': 1, 'data': {}});
        });
      final alerts = <String>[];
      AutoSignEngine build() => AutoSignEngine(
        helperStore: helperStore,
        chaoxing: HeadlessChaoxingClient(helperStore, dio: dio),
        rain: HeadlessRainClient(helperStore, dio: dio),
        onAlert:
            ({
              required String title,
              required String body,
              required String level,
              required Map<String, dynamic> meta,
            }) {
              alerts.add(title);
            },
      );
      await helperStore.store.write('auto-sign-config.json', {'enabled': true});
      const ev = EasemobActivityEvent(
        activeId: 'act_restart',
        courseId: 'c_9',
        classId: 'cl_9',
        courseName: '信号与系统',
        title: '手势签到',
        atype: 2,
        atypeName: '签到',
        url: '',
        msgId: 'm9',
      );

      await build().onImActivities(acc, const [ev], realtime: false);
      expect(alerts.length, 1);
      // 模拟中继重启：新引擎实例，开机漫游再次带来同一活动
      await build().onImActivities(acc, const [ev], realtime: false);
      expect(alerts.length, 1);
    });

    test('二维码签到交给直播画面识别；签上后记成功并不再重复处理', () async {
      const acc = HelperAccount(
        uid: 'cx_qr',
        name: '孙七',
        platform: HelperPlatform.chaoxing,
      );
      await helperStore.saveAccount(acc);
      final dio = Dio()
        ..httpClientAdapter = _StubAdapter((options) async {
          if (options.uri.toString().contains('getPPTActiveInfo')) {
            return _jsonBody({
              'result': 1,
              'data': {'otherId': 2, 'showVCode': 0, 'ifphoto': 0},
            });
          }
          return _jsonBody({'result': 1, 'data': {}});
        });
      final alerts = <String>[];
      final hooks = <String>[];
      final engine = AutoSignEngine(
        helperStore: helperStore,
        chaoxing: HeadlessChaoxingClient(helperStore, dio: dio),
        rain: HeadlessRainClient(helperStore, dio: dio),
        onQrNeeded:
            ({
              required HelperAccount account,
              required String activeId,
              required String courseId,
              required String label,
            }) async {
              hooks.add('${account.uid}:$activeId:$label');
              return true;
            },
        onAlert:
            ({
              required String title,
              required String body,
              required String level,
              required Map<String, dynamic> meta,
            }) {
              alerts.add('$title|$body');
            },
      );
      await helperStore.store.write('auto-sign-config.json', {'enabled': true});
      const ev = EasemobActivityEvent(
        activeId: 'act_qr',
        courseId: 'c_q',
        classId: 'cl_q',
        courseName: '概率论与数理统计',
        title: '二维码签到',
        atype: 2,
        atypeName: '签到',
        url: '',
        msgId: 'mq',
      );
      await engine.onImActivities(acc, const [ev]);
      expect(hooks, ['cx_qr:act_qr:概率论与数理统计 · 二维码签到']);
      expect(alerts.single, contains('中继正在从 PPT 直播画面识别二维码'));

      await engine.recordExternalResult(
        account: acc,
        activeId: 'act_qr',
        signed: true,
        label: '概率论与数理统计 · 二维码签到',
        detail: '从直播画面识别二维码签到成功',
      );
      expect(alerts.last, contains('自动签到成功'));
      expect(engine.events.first.status, 'signed');
      expect(engine.events.first.trigger, 'live');

      await engine.onImActivities(acc, const [ev]);
      expect(hooks.length, 1);
      expect(alerts.length, 2);
    });

    test('HeadlessChaoxingClient 带人脸提交被判「环境异常」时自动去人脸重交', () async {
      const account = HelperAccount(
        uid: 'cx_face',
        name: '李四',
        platform: HelperPlatform.chaoxing,
        deviceInfo: {'cid': 'cid1', 'sc': 'sc1'},
      );
      final requests = <Map<String, dynamic>>[];

      final dio = Dio()
        ..httpClientAdapter = _StubAdapter((options) async {
          final uri = options.uri.toString();
          if (uri.contains('/v2/apis/active/getPPTActiveInfo')) {
            return _jsonBody({
              'result': 1,
              'data': {
                'otherId': 0,
                'showVCode': 0,
                'openCheckFaceFlag': 1,
                'ifphoto': 0,
              },
            });
          }
          if (uri.contains('/v2/apis/sign/getAttendInfo')) {
            return _jsonBody({
              'result': 1,
              'data': {'status': 0},
            });
          }
          if (uri.contains('passport2-api.chaoxing.com/api/getUserFaceid')) {
            return _jsonBody({
              'result': 1,
              'data': {'objectid': 'face_obj_999', 'http': ''},
            });
          }
          if (uri.contains('/pptSign/check-face-result')) {
            return _jsonBody({'status': 1, 'enc': 'enc_face_abc'});
          }
          if (uri.contains('/pptSign/stuSignajax')) {
            final rawData = options.data;
            final data = rawData is Map
                ? Map<String, dynamic>.from(rawData)
                : Map<String, dynamic>.from(options.queryParameters);
            requests.add(data);
            // 带人脸时返回「签到环境异常」，去人脸后返回 success
            if ((data['currentFaceId'] ?? '').toString().isNotEmpty) {
              return ResponseBody.fromString('签到环境异常，请重试', 200);
            }
            return ResponseBody.fromString('success', 200);
          }
          return _jsonBody({'result': 1, 'data': {}});
        });

      final client = HeadlessChaoxingClient(helperStore, dio: dio);
      final outcome = await client.signActivity(
        account,
        activeId: 'act_face_1',
      );
      expect(outcome.ok, isTrue);
      expect(requests.length, 2);
      expect(requests[0]['currentFaceId'], 'face_obj_999');
      expect(requests[0]['ifCFP'], '1');
      expect(requests[1].containsKey('currentFaceId'), isFalse);
    });

    test('RelayServer /v1/autosign/* 接口鉴权、读写配置与事件清理', () async {
      const ownerKey = '0123456789abcdef0123456789abcdef';
      final hfutDio = Dio()
        ..httpClientAdapter = _StubAdapter(
          (_) async => _jsonBody({'success': true, 'data': {}}),
        );
      final api = HfutApi(AppSettings(), client: hfutDio);
      await api.restoreToken('tok');

      final server = RelayServer(
        api: api,
        store: agentStore,
        origin: Uri.parse('https://relay.example.com'),
        ownerKey: ownerKey,
        mediaHosts: const {'172.31.241.177'},
        readSecret: (_) async => '',
        chaoxing: HeadlessChaoxingClient(helperStore, dio: hfutDio),
        rain: HeadlessRainClient(helperStore, dio: hfutDio),
      );
      final port = await server.start(port: 0);
      final http = Dio(
        BaseOptions(
          baseUrl: 'http://127.0.0.1:$port',
          validateStatus: (_) => true,
        ),
      );
      addTearDown(() async {
        http.close(force: true);
        await server.close();
      });

      // 配对拿设备 token
      final pair = await http.post<Map<String, dynamic>>('/v1/pair');
      final pData = pair.data!['data'] as Map<String, dynamic>;
      final pairId = pData['id'] as String;
      await http.post<String>(
        '/pair/$pairId',
        data: 'key=$ownerKey',
        options: Options(contentType: 'application/x-www-form-urlencoded'),
      );
      final claim = await http.post<Map<String, dynamic>>(
        '/v1/pair/$pairId',
        data: {'verifier': pData['verifier']},
      );
      final token =
          (claim.data!['data'] as Map<String, dynamic>)['token'] as String;
      final auth = Options(headers: {'Authorization': 'Bearer $token'});

      // 未鉴权 -> 401
      expect((await http.get<dynamic>('/v1/autosign/status')).statusCode, 401);

      // 读状态与更新配置（同时确认三角定位默认 false）
      final st1 = await http.get<Map<String, dynamic>>(
        '/v1/autosign/status',
        options: auth,
      );
      expect(st1.statusCode, 200);
      expect(st1.data!['data']['config']['triangulationEnabled'], isFalse);

      final putRes = await http.put<Map<String, dynamic>>(
        '/v1/autosign/config',
        data: {
          'enabled': true,
          'rainSignMode': 'app',
          'triangulationEnabled': true,
          'webhookUrl': 'https://api.day.app/demo/',
        },
        options: auth,
      );
      expect(putRes.statusCode, 200);
      expect(putRes.data!['data']['enabled'], isTrue);
      expect(putRes.data!['data']['config']['rainSignMode'], 'app');
      expect(putRes.data!['data']['config']['triangulationEnabled'], isTrue);

      final trig = await http.post<Map<String, dynamic>>(
        '/v1/autosign/trigger',
        options: auth,
      );
      expect(trig.statusCode, 200);

      final clr = await http.post<Map<String, dynamic>>(
        '/v1/autosign/clear-events',
        options: auth,
      );
      expect(clr.statusCode, 200);
      expect(clr.data!['data']['events'], isEmpty);
    });
  });

  group('AutoSignEngine 夜间休眠与学习通频控', () {
    test('403 只在 HTTP 状态码命中时限流，错误文本里的 403 不触发冷却', () async {
      final tempDir = await Directory.systemTemp.createTemp('auto_sign_guard_');
      addTearDown(() => tempDir.delete(recursive: true));
      final agentStore = AgentStore(tempDir.path);
      await agentStore.initialize();
      final helperStore = HelperStore(agentStore);

      expect(
        AutoSignEngine.isNightSleepWindow(DateTime(2026, 12, 14, 2, 0)),
        isTrue,
      );
      expect(
        AutoSignEngine.isNightSleepWindow(DateTime(2026, 12, 14, 8, 0)),
        isFalse,
      );
      expect(
        AutoSignEngine.isChaoxingRateLimitError('DioException: HTTP 403 访问频繁'),
        isTrue,
      );
      expect(
        AutoSignEngine.isChaoxingRateLimitError('SocketException: timeout'),
        isFalse,
      );
      expect(
        AutoSignEngine.isChaoxingRateLimitError(
          StateError('GET https://example.com/course/403 failed'),
        ),
        isFalse,
      );

      final cxAcc = HelperAccount(
        uid: 'cx_1',
        name: '学习通测试',
        platform: HelperPlatform.chaoxing,
      );
      await helperStore.saveAccount(cxAcc);
      var callCount = 0;
      final dio = Dio()
        ..httpClientAdapter = _StubAdapter((opts) async {
          callCount++;
          return _jsonBody({'msg': '访问频繁'}, status: 403);
        });
      final engine = AutoSignEngine(
        helperStore: helperStore,
        chaoxing: HeadlessChaoxingClient(helperStore, dio: dio),
        rain: HeadlessRainClient(helperStore, dio: dio),
      );
      await engine.pollChaoxingOnce(trigger: 'poll');
      expect(engine.chaoxingBlockedUntil('cx_1'), isNotNull);
      final afterFirst = callCount;
      // 冷却期间自动轮询静默跳过，不再打学习通接口
      await engine.pollChaoxingOnce(trigger: 'poll');
      expect(callCount, afterFirst);
    });
  });
}
