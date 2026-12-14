import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hfut_live/classroom_core/models.dart';
import 'package:hfut_live/classroom_core/rain_client.dart';
import 'package:hfut_live/classroom_core/store.dart';
import 'package:hfut_live/cli/store.dart';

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

ResponseBody _jsonBody(
  Object data, {
  int status = 200,
  Map<String, List<String>>? extraHeaders,
}) {
  return ResponseBody.fromString(
    jsonEncode(data),
    status,
    headers: {
      Headers.contentTypeHeader: ['application/json; charset=utf-8'],
      ...?extraHeaders,
    },
  );
}

void main() {
  group('雨课堂 Web / App 双 Cookie 槽隔离与签到判定', () {
    late Directory tempDir;
    late AgentStore agentStore;
    late HelperStore helperStore;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('rain_dual_slot_');
      agentStore = AgentStore(tempDir.path);
      await agentStore.initialize();
      helperStore = HelperStore(agentStore);
    });

    tearDown(() async {
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });

    test('CookieSlot.web 与 CookieSlot.app 文件隔离且互不覆盖', () async {
      const uid = 'rc_1001';
      final uri = Uri.https('changjiang.yuketang.cn', '/');

      await helperStore.saveCookies(
        uid,
        uri,
        [Cookie('sessionid', 'web_sess_1')],
        platform: HelperPlatform.rainClassroom,
        server: RainServer.changjiang,
        slot: CookieSlot.web,
      );
      await helperStore.saveCookies(
        uid,
        uri,
        [Cookie('sessionid', 'app_sess_2')],
        platform: HelperPlatform.rainClassroom,
        server: RainServer.changjiang,
        slot: CookieSlot.app,
      );

      expect(await helperStore.hasSlotCookies(uid, CookieSlot.web), isTrue);
      expect(await helperStore.hasSlotCookies(uid, CookieSlot.app), isTrue);
      expect(
        helperStore.cookieFilePath(uid, slot: CookieSlot.web),
        endsWith('helper-cookies-$uid.json'),
      );
      expect(
        helperStore.cookieFilePath(uid, slot: CookieSlot.app),
        endsWith('helper-cookies-$uid-app.json'),
      );

      final webJar = await helperStore.cookieJarFor(
        uid,
        HelperPlatform.rainClassroom,
        server: RainServer.changjiang,
        slot: CookieSlot.web,
      );
      final appJar = await helperStore.cookieJarFor(
        uid,
        HelperPlatform.rainClassroom,
        server: RainServer.changjiang,
        slot: CookieSlot.app,
      );

      final webCookies = await webJar.loadForRequest(uri);
      final appCookies = await appJar.loadForRequest(uri);
      expect(webCookies.single.value, 'web_sess_1');
      expect(appCookies.single.value, 'app_sess_2');

      // 清理 App 槽不影响 Web 槽
      await helperStore.clearCookies(uid, slot: CookieSlot.app);
      expect(await helperStore.hasSlotCookies(uid, CookieSlot.app), isFalse);
      expect(await helperStore.hasSlotCookies(uid, CookieSlot.web), isTrue);
    });

    test('verifyAppIdentity 准确识别未配置、过期与有效三种状态', () async {
      const account = HelperAccount(
        uid: 'rc_verify',
        name: '测试同学',
        platform: HelperPlatform.rainClassroom,
        server: RainServer.changjiang,
      );

      var basicCode = 0;
      var onLessonCode = 0;
      final dio = Dio()
        ..httpClientAdapter = _StubAdapter((options) async {
          if (options.uri.path.endsWith('/api/v3/user/basic-info')) {
            return _jsonBody({'code': basicCode});
          }
          if (options.uri.path.endsWith('/api/v3/classroom/on-lesson')) {
            return _jsonBody({'code': onLessonCode});
          }
          return _jsonBody({'code': 404});
        });

      final client = HeadlessRainClient(helperStore, dio: dio);

      // 未配置 App 槽
      final noApp = await client.verifyAppIdentity(account);
      expect(noApp.valid, isFalse);
      expect(noApp.detail, contains('未配置'));

      await helperStore.saveCookies(
        account.uid,
        Uri.https('changjiang.yuketang.cn', '/'),
        [Cookie('sessionid', 'app_tok')],
        platform: HelperPlatform.rainClassroom,
        server: RainServer.changjiang,
        slot: CookieSlot.app,
      );

      // 过期
      basicCode = 50000;
      final expired = await client.verifyAppIdentity(account);
      expect(expired.valid, isFalse);
      expect(expired.code, 50000);

      // 有效
      basicCode = 0;
      onLessonCode = 0;
      final ok = await client.verifyAppIdentity(account);
      expect(ok.valid, isTrue);
      expect(ok.code, 0);
    });

    test('signinFull 精确区分 joined / checked / need_scan / already', () async {
      const account = HelperAccount(
        uid: 'rc_sign',
        name: '雨课堂测试号',
        platform: HelperPlatform.rainClassroom,
        server: RainServer.changjiang,
      );
      await helperStore.saveCookies(
        account.uid,
        Uri.https('changjiang.yuketang.cn', '/'),
        [Cookie('sessionid', 'web_tok')],
        platform: HelperPlatform.rainClassroom,
        server: RainServer.changjiang,
        slot: CookieSlot.web,
      );

      var checkinCode = 0;
      var checkinMsg = 'OK';
      Map<String, dynamic> rollcallData = const {};
      var locationNeed = false;
      int? submittedSource;
      Map<String, dynamic>? submittedLoc;

      final dio = Dio()
        ..httpClientAdapter = _StubAdapter((options) async {
          final path = options.uri.path;
          if (path.endsWith('/api/v3/lesson/checkin')) {
            return _jsonBody(
              {
                'code': checkinCode,
                'msg': checkinMsg,
                'data': {'lessonToken': 'lt_1'},
              },
              extraHeaders: {
                'set-auth': ['bearer_123'],
              },
            );
          }
          if (path.endsWith('/v2/api/web/lesson/rollcall')) {
            return _jsonBody({'code': 0, 'data': rollcallData});
          }
          if (path.endsWith('/api/v3/lesson/location-checkin/eligibility')) {
            return _jsonBody({
              'code': 0,
              'data': {
                'needLocationSignIn': locationNeed,
                'canSign': true,
                'session': {
                  'centerLat': 31.7731,
                  'centerLng': 117.2061,
                  'locationName': '科教楼B201',
                },
              },
            });
          }
          if (path.endsWith('/api/v3/lesson/location-checkin/submit')) {
            submittedSource = (options.data as Map)['source'] as int?;
            submittedLoc = Map<String, dynamic>.from(options.data as Map);
            return _jsonBody({'code': 0, 'msg': 'OK'});
          }
          return _jsonBody({'code': 0, 'data': {}});
        });

      final client = HeadlessRainClient(helperStore, dio: dio);

      // 1) 仅有 Web 槽且收到 50070 -> need_scan
      checkinCode = 50070;
      checkinMsg = 'DYNAMIC_QR';
      final needScan = await client.signinFull(
        account,
        lessonId: 'L1',
        classroomId: 'C1',
      );
      expect(needScan.status, 'need_scan');
      expect(needScan.needsAction, isTrue);

      // 2) 收到已签到 -> already
      checkinCode = 50004;
      checkinMsg = '请勿重复签到';
      final already = await client.signinFull(
        account,
        lessonId: 'L1',
        classroomId: 'C1',
      );
      expect(already.status, 'already');
      expect(already.completed, isTrue);

      // 3) 配置独立 App 槽 + rollcall 无活动 -> joined
      await helperStore.saveCookies(
        account.uid,
        Uri.https('changjiang.yuketang.cn', '/'),
        [Cookie('sessionid', 'app_tok')],
        platform: HelperPlatform.rainClassroom,
        server: RainServer.changjiang,
        slot: CookieSlot.app,
      );
      checkinCode = 0;
      checkinMsg = 'OK';
      rollcallData = const {};
      final joined = await client.signinFull(
        account,
        lessonId: 'L1',
        classroomId: 'C1',
      );
      expect(joined.status, 'joined');
      expect(joined.completed, isFalse);

      // 服务端只回 msg:'success' 也代表签到成功，不能落到 joined
      checkinCode = 0;
      checkinMsg = 'success';
      rollcallData = const {};
      final successChecked = await client.signinFull(
        account,
        lessonId: 'L1',
        classroomId: 'C1',
      );
      expect(successChecked.status, 'checked');
      expect(successChecked.completed, isTrue);

      // 4) rollcall 有活动 + 服务端下发中心点位置签到 -> source=27 自动提交并返回 checked
      rollcallData = {'roll1': 1};
      locationNeed = true;
      checkinMsg = 'OK';
      final checked = await client.signinFull(
        account,
        lessonId: 'L1',
        classroomId: 'C1',
      );
      expect(checked.status, 'checked');
      expect(checked.completed, isTrue);
      expect(submittedSource, 27);
      expect(double.parse('${submittedLoc?['lat']}'), closeTo(31.7731, 1e-5));
      expect(double.parse('${submittedLoc?['lng']}'), closeTo(117.2061, 1e-5));
    });
  });
}
