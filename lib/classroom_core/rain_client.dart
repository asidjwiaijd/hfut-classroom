import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cookie_jar/cookie_jar.dart';
import 'package:dio/dio.dart';
import 'package:dio_cookie_manager/dio_cookie_manager.dart';

import '../course_helper/utils/encrypt.dart';
import '../services/ai_quiz_service.dart';
import '../services/classroom_answer.dart';
import 'models.dart';
import 'store.dart';

enum RcQrAuthStatus { pending, confirmed, expired, failed }

class RcQrLoginSession {
  final String sessionId;
  final String token;
  final String qrImage;
  final String qrContent;
  final RainServer server;

  const RcQrLoginSession({
    required this.sessionId,
    required this.token,
    required this.qrImage,
    required this.qrContent,
    required this.server,
  });

  Map<String, dynamic> toJson() => {
    'sessionId': sessionId,
    'token': token,
    'qrImage': qrImage,
    'qrContent': qrContent,
    'server': server.name,
  };
}

class RcQrPollResult {
  final RcQrAuthStatus status;
  final String message;
  final HelperAccount? account;

  const RcQrPollResult({
    required this.status,
    required this.message,
    this.account,
  });

  Map<String, dynamic> toJson() => {
    'status': status.name,
    'message': message,
    if (account != null) 'account': account!.toJson(),
  };
}

/// 雨课堂 App 身份校验结果
class AppIdentityStatus {
  final bool valid;
  final int? code;
  final String detail;

  const AppIdentityStatus({
    required this.valid,
    this.code,
    required this.detail,
  });

  Map<String, dynamic> toJson() => {
    'valid': valid,
    if (code != null) 'code': code,
    'detail': detail,
  };
}

/// 雨课堂单节课程完整签到判定结果
class RainSignResult {
  final bool ok;

  /// checked / already / joined / need_scan / need_location / ended / failed
  final String status;
  final String detail;
  final int? code;
  final String msg;
  final String channel;
  final String? lessonToken;
  final String? bearer;
  final double? locationLat;
  final double? locationLng;
  final String? locationSource;

  const RainSignResult({
    required this.ok,
    required this.status,
    required this.detail,
    this.code,
    this.msg = '',
    this.channel = '',
    this.lessonToken,
    this.bearer,
    this.locationLat,
    this.locationLng,
    this.locationSource,
  });

  bool get completed => status == 'checked' || status == 'already';
  bool get needsAction => status == 'need_scan' || status == 'need_location';

  Map<String, dynamic> toJson() => {
    'ok': ok,
    'status': status,
    'detail': detail,
    if (code != null) 'code': code,
    if (msg.isNotEmpty) 'msg': msg,
    if (channel.isNotEmpty) 'channel': channel,
    if (locationLat != null && locationLng != null)
      'loc': {
        'lat': locationLat,
        'lng': locationLng,
        if (locationSource != null) 'source': locationSource,
      },
  };
}

class _RcQrSessionState {
  final String token;
  final RainServer server;
  final CookieJar jar;
  final Dio dio;

  _RcQrSessionState({
    required this.token,
    required this.server,
    required this.jar,
    required this.dio,
  });
}

/// 雨课堂 1.3.7 动态码校验元数据（对齐 HFUTone yktapi.verify_qr）
class RainQrVerifyResult {
  final bool ok;
  final int? code;
  final String msg;
  final String channel;
  final String lessonId;
  final String ticket;
  final String bearer;
  final String lessonToken;
  final bool qrExpired;
  final bool qrInvalid;
  final bool needUpgrade;
  final bool ticketChecked;
  final bool skippedRole;
  final String raw;

  const RainQrVerifyResult({
    required this.ok,
    this.code,
    this.msg = '',
    this.channel = 'verify',
    this.lessonId = '',
    this.ticket = '',
    this.bearer = '',
    this.lessonToken = '',
    this.qrExpired = false,
    this.qrInvalid = false,
    this.needUpgrade = false,
    this.ticketChecked = false,
    this.skippedRole = false,
    this.raw = '',
  });
}

/// 纯 Dart 雨课堂协议客户端（支持雨课堂/荷塘/长江/黄河）
class HeadlessRainClient {
  /// 鉴权失效码：碰到后回退旧接口无意义，直接上抛
  static const Set<int> authFailCodes = {50000, 50005, 50026};

  /// 2026-12-13 对齐官方 1.3.7（versionCode 2000）+ X-App-Flow: v3 公共头
  static const Map<String, String> _baseHeaders = {
    'user-agent': 'Android',
    'brand': 'google Pixel 9 Pro',
    'uuid': '',
    'buildnumber': '2000',
    'xtua': 'client=app&tag=1.3.7&platform=Android',
    'systemversion': '16',
    'incremental': '14624737',
    'accept': 'application/json',
    'isphysicaldevice': 'true',
    'xtbz': 'ykt',
    'x-client': 'app',
    'X-App-Flow': 'v3',
  };

  final HelperStore store;
  final Dio? _baseDio;
  final Map<String, _RcQrSessionState> _qrSessions = {};
  final String _deviceUuid;

  HeadlessRainClient(this.store, {Dio? dio, String? deviceUuid})
      : _baseDio = dio,
        _deviceUuid = (deviceUuid != null && deviceUuid.trim().isNotEmpty)
            ? deviceUuid.trim()
            : store.deviceUuid;

  Dio _createDio(
    RainServer server,
    CookieJar jar, {
    String uid = '',
    bool isAppSlot = false,
  }) {
    final dio =
        _baseDio ??
        Dio(
          BaseOptions(
            connectTimeout: const Duration(seconds: 15),
            sendTimeout: const Duration(seconds: 15),
            receiveTimeout: const Duration(seconds: 20),
          ),
        );
    final headers = Map<String, String>.of(_baseHeaders);
    headers['uuid'] = _deviceUuid;
    if (uid.isNotEmpty) {
      headers['x-uid'] = uid;
    }
    final client = Dio(
      dio.options.copyWith(baseUrl: server.baseUrl, headers: headers),
    );
    client.httpClientAdapter = dio.httpClientAdapter;
    client.interceptors.add(CookieManager(jar));
    client.interceptors.add(
      InterceptorsWrapper(
        onRequest: (options, handler) async {
          try {
            final cookies = await jar.loadForRequest(options.uri);
            for (final c in cookies) {
              if (c.name == 'csrftoken' && c.value.isNotEmpty) {
                options.headers['x-csrftoken'] ??= c.value;
              } else if (c.name == 'sessionid' && c.value.isNotEmpty) {
                options.headers['sessionid'] ??= c.value;
              }
            }
            if (isAppSlot) {
              options.headers.remove('Referer');
              options.headers.remove('referer');
            }
          } catch (_) {}
          handler.next(options);
        },
      ),
    );
    return client;
  }

  Future<Dio> _dioForAccount(
    HelperAccount account, {
    RainServer? serverOverride,
    CookieSlot slot = CookieSlot.web,
  }) async {
    final server = serverOverride ?? account.effectiveServer;
    final jar = await store.cookieJarFor(
      account.uid,
      HelperPlatform.rainClassroom,
      server: server,
      slot: slot,
    );
    return _createDio(
      server,
      jar,
      uid: account.uid,
      isAppSlot: slot == CookieSlot.app,
    );
  }

  Map<String, dynamic>? _asJsonMap(dynamic data) {
    if (data is Map) return Map<String, dynamic>.from(data);
    if (data is String && data.trim().isNotEmpty) {
      try {
        final decoded = jsonDecode(data);
        if (decoded is Map) return Map<String, dynamic>.from(decoded);
      } catch (_) {}
    }
    return null;
  }

  /// 发起雨课堂二维码登录（pre-info）
  Future<RcQrLoginSession> startQrLogin({
    RainServer server = RainServer.yuketang,
  }) async {
    final jar = CookieJar();
    final dio = _createDio(server, jar);

    final resp = await dio.get<dynamic>('/api/v3/user/login/pre-info');
    final body = _asJsonMap(resp.data);
    if (body == null || body['code'] != 0) {
      throw StateError('获取雨课堂登录二维码失败: ${body?['msg'] ?? resp.data}');
    }
    final data = _asJsonMap(body['data']) ?? const {};
    final token = (data['token'] ?? '').toString();
    final qrImage = (data['qrImage'] ?? '').toString();
    final qrContent = (data['qrContent'] ?? '').toString();
    if (token.isEmpty) {
      throw StateError('雨课堂返回空的登录 token');
    }

    final sessionId = EncryptionUtil.getUniqueId();
    _qrSessions[sessionId] = _RcQrSessionState(
      token: token,
      server: server,
      jar: jar,
      dio: dio,
    );

    return RcQrLoginSession(
      sessionId: sessionId,
      token: token,
      qrImage: qrImage,
      qrContent: qrContent,
      server: server,
    );
  }

  /// 轮询雨课堂扫码登录状态，成功后拉取用户信息并保存账号与 Cookie
  Future<RcQrPollResult> pollQrLogin(String sessionId) async {
    final session = _qrSessions[sessionId];
    if (session == null) {
      return const RcQrPollResult(
        status: RcQrAuthStatus.expired,
        message: '二维码会话不存在或已过期',
      );
    }

    final resp = await session.dio.post<dynamic>(
      '/api/v3/user/login',
      data: {'token': session.token},
      options: Options(receiveTimeout: const Duration(seconds: 31)),
    );
    final body = _asJsonMap(resp.data);
    if (body == null) {
      return const RcQrPollResult(
        status: RcQrAuthStatus.failed,
        message: '雨课堂登录响应异常',
      );
    }

    final code = body['code'];
    if (code == 0) {
      final account = await _fetchUserInfo(session.dio, session.server);
      if (account == null || account.uid.isEmpty) {
        return const RcQrPollResult(
          status: RcQrAuthStatus.failed,
          message: '扫码成功但获取雨课堂用户信息失败',
        );
      }

      await _persistSessionCookies(account.uid, session.server, session.jar);
      await store.saveAccount(account, setActive: true);
      _qrSessions.remove(sessionId);

      return RcQrPollResult(
        status: RcQrAuthStatus.confirmed,
        message: '登录成功',
        account: account,
      );
    }

    if (code == 50001) {
      return const RcQrPollResult(
        status: RcQrAuthStatus.pending,
        message: '等待扫码超时，请继续轮询',
      );
    }

    return RcQrPollResult(
      status: RcQrAuthStatus.pending,
      message: (body['msg'] ?? '等待扫码 ($code)').toString(),
    );
  }

  Future<void> _persistSessionCookies(
    String uid,
    RainServer server,
    CookieJar jar, {
    CookieSlot slot = CookieSlot.web,
  }) async {
    if (jar is! DefaultCookieJar) return;
    for (final domainEntry in jar.domainCookies.entries) {
      final rawDomain = domainEntry.key;
      final cleanDomain = rawDomain.startsWith('.')
          ? rawDomain.substring(1)
          : rawDomain;
      if (!cleanDomain.endsWith('yuketang.cn')) continue;
      final cookies = <Cookie>[];
      for (final pathEntry in domainEntry.value.entries) {
        for (final cookieEntry in pathEntry.value.entries) {
          cookies.add(cookieEntry.value.cookie);
        }
      }
      if (cookies.isNotEmpty) {
        await store.saveCookies(
          uid,
          Uri.https(cleanDomain, '/'),
          cookies,
          platform: HelperPlatform.rainClassroom,
          server: server,
          slot: slot,
        );
      }
    }
  }

  /// 雨课堂 App 身份登录（写入独立 App Cookie 槽，不覆盖已有的 Web 扫码槽）
  /// type: 1=手机号+密码, 2=邮箱+密码, 3=手机号+短信验证码
  Future<({bool ok, String message, HelperAccount? account})> loginWithApp({
    required String account,
    required String secret,
    required int type,
    required String ticket,
    required String rand,
    RainServer server = RainServer.changjiang,
  }) async {
    final jar = CookieJar();
    final dio = _createDio(server, jar, isAppSlot: true);
    final payload = <String, dynamic>{
      'type': type == 2 && !account.contains('@') ? 1 : type,
      'phoneNumber': account.contains('@') ? '' : account,
      'email': account.contains('@') ? account : '',
      'password': type == 3 ? '' : secret,
      'code': type == 3 ? secret : '',
      'pushDeviceId': DateTime.now().microsecondsSinceEpoch.toString(),
      'ticket': ticket,
      'rand': rand,
    };

    final resp = await dio.post<dynamic>(
      '/api/v3/user/login/app',
      data: payload,
    );
    final body = _asJsonMap(resp.data);
    final code = body?['code'];
    if (body == null || code != 0) {
      return (
        ok: false,
        message: (body?['msg'] ?? 'App 登录失败 (code=$code)').toString(),
        account: null,
      );
    }

    final user = await _fetchUserInfo(dio, server);
    if (user == null || user.uid.isEmpty) {
      return (ok: false, message: 'App 登录成功但拉取用户信息失败', account: null);
    }

    await _persistSessionCookies(user.uid, server, jar, slot: CookieSlot.app);
    // 若尚无 Web 槽 Cookie，则同时写一份作为课程/课件初始兜底；绝不覆盖已有 Web 扫码会话
    if (!await store.hasSlotCookies(user.uid, CookieSlot.web)) {
      await _persistSessionCookies(user.uid, server, jar, slot: CookieSlot.web);
    }
    await store.saveAccount(user, setActive: true);
    return (ok: true, message: 'App 身份登录成功', account: user);
  }

  /// 校验雨课堂 App Cookie 槽是否有效且支持免扫接口
  Future<AppIdentityStatus> verifyAppIdentity(HelperAccount account) async {
    final hasApp = await store.hasSlotCookies(account.uid, CookieSlot.app);
    if (!hasApp) {
      return const AppIdentityStatus(
        valid: false,
        detail: '当前仅保存 Web 扫码凭据，未配置独立 App 身份',
      );
    }
    try {
      final dio = await _dioForAccount(account, slot: CookieSlot.app);
      final basicResp = await dio.get<dynamic>('/api/v3/user/basic-info');
      final basicBody = _asJsonMap(basicResp.data);
      final basicCode = basicBody?['code'] as int?;
      if (basicCode != 0) {
        return AppIdentityStatus(
          valid: false,
          code: basicCode,
          detail: 'App 基础身份已失效 (code=$basicCode)',
        );
      }

      final onLessonResp = await dio.get<dynamic>(
        '/api/v3/classroom/on-lesson',
      );
      final onBody = _asJsonMap(onLessonResp.data);
      final onCode = onBody?['code'] as int?;
      if (onCode != 0) {
        return AppIdentityStatus(
          valid: false,
          code: onCode,
          detail: 'App 在课接口不可用 (code=$onCode)',
        );
      }
      return const AppIdentityStatus(
        valid: true,
        code: 0,
        detail: 'App 身份有效（可免扫动态二维码）',
      );
    } catch (e) {
      return AppIdentityStatus(valid: false, detail: 'App 身份校验失败: $e');
    }
  }

  Future<HelperAccount?> _fetchUserInfo(Dio dio, RainServer server) async {
    final resp = await dio.get<dynamic>('/v/course_meta/user_info');
    final body = _asJsonMap(resp.data);
    final data = _asJsonMap(body?['data']);
    final profile = _asJsonMap(data?['user_profile']);
    if (profile == null) return null;

    final avatar = (profile['avatar'] ?? '').toString();
    return HelperAccount(
      uid: (profile['user_id'] ?? '').toString(),
      name: (profile['name'] ?? '未知用户').toString(),
      phone: (profile['phone_number'] ?? '').toString(),
      school: (profile['school'] ?? '').toString(),
      avatar: avatar.isNotEmpty
          ? avatar
          : (profile['avatar_96'] ?? '').toString(),
      platform: HelperPlatform.rainClassroom,
      server: server,
    );
  }

  /// 获取正在上课的课程列表
  /// [strict] 为 true 时接口异常（多为登录失效）直接抛错，而不是返回空列表
  Future<List<dynamic>> onLesson(
    HelperAccount account, {
    bool strict = false,
  }) async {
    final dio = await _dioForAccount(account);
    final resp = await dio.get<dynamic>('/api/v3/classroom/on-lesson');
    final body = _asJsonMap(resp.data);
    if (body?['code'] != 0) {
      if (strict) {
        final msg = (body?['msg'] ?? body?['message'] ?? '').toString();
        throw StateError('雨课堂上课接口返回异常${msg.isEmpty ? '' : '：$msg'}（登录可能已失效）');
      }
      return const [];
    }
    final data = _asJsonMap(body?['data']);
    final list = data?['onLessonClassrooms'];
    return list is List ? list : const [];
  }

  /// 获取雨课堂课程列表（正在上课置顶并附带 lessonId）
  Future<List<HelperCourse>> courses(HelperAccount account) async {
    final dio = await _dioForAccount(account);
    final coursesFuture = dio.get<dynamic>('/v/course_meta/learning_list/');
    final onLessonFuture = onLesson(account);
    final coursesResp = await coursesFuture;
    final onLessonList = await onLessonFuture;

    final rawBody = _asJsonMap(coursesResp.data);
    final rawCourses = rawBody?['data'];
    if (rawCourses is! List) return const [];

    final onLessonCourses = <HelperCourse>[];
    final matched = <int>{};

    for (final item in onLessonList.whereType<Map>()) {
      final courseId = item['courseId']?.toString() ?? '';
      final classroomId = item['classroomId']?.toString() ?? '';
      var matchIdx = -1;
      for (var i = 0; i < rawCourses.length; i++) {
        if (matched.contains(i)) continue;
        final c = rawCourses[i];
        if (c is! Map) continue;
        final cClassroomId = c['classroom_id']?.toString() ?? '';
        final cCourseId = c['course_id']?.toString() ?? '';
        if (classroomId.isNotEmpty && cClassroomId == classroomId) {
          matchIdx = i;
          break;
        }
        if (matchIdx == -1 && courseId.isNotEmpty && cCourseId == courseId) {
          matchIdx = i;
        }
      }
      if (matchIdx != -1) {
        matched.add(matchIdx);
        onLessonCourses.add(
          _courseFromJson(
            Map<String, dynamic>.from(rawCourses[matchIdx] as Map),
            account.effectiveServer,
            lessonId: item['lessonId']?.toString(),
          ),
        );
      }
    }

    final restCourses = <HelperCourse>[];
    for (var i = 0; i < rawCourses.length; i++) {
      if (matched.contains(i)) continue;
      final c = rawCourses[i];
      if (c is! Map) continue;
      restCourses.add(
        _courseFromJson(Map<String, dynamic>.from(c), account.effectiveServer),
      );
    }

    return [...onLessonCourses, ...restCourses];
  }

  HelperCourse _courseFromJson(
    Map<String, dynamic> json,
    RainServer server, {
    String? lessonId,
  }) {
    final teacher = json['teacher'] is Map ? json['teacher'] as Map : const {};
    return HelperCourse(
      courseId: (json['course_id'] ?? '').toString(),
      classId: (json['classroom_id'] ?? '').toString(),
      name: (json['course_name'] ?? '未知课程').toString(),
      teacher: (teacher['name'] ?? '').toString(),
      image: (teacher['avatar'] ?? '').toString(),
      note: (json['classroom_name'] ?? '').toString(),
      platform: HelperPlatform.rainClassroom,
      server: server,
      lessonId: lessonId ?? json['lesson_id']?.toString(),
    );
  }

  /// 从 verify 响应体递归提取 ticket（兼容 data.ticket / data.ScanBean.ticket / 顶层）
  static String extractTicketFromBody(Map<String, dynamic>? body) {
    if (body == null) return '';
    const keys = ['ticket', 'scanTicket', 'checkinTicket', 'qrTicket'];
    final containers = <Map<String, dynamic>>[body];
    final data = body['data'];
    if (data is Map) {
      final dataMap = Map<String, dynamic>.from(data);
      containers.insert(0, dataMap);
      for (final subKey in const [
        'scanBean',
        'ScanBean',
        'qrCode',
        'qr',
        'result',
      ]) {
        final sub = dataMap[subKey];
        if (sub is Map) {
          containers.insert(0, Map<String, dynamic>.from(sub));
        }
      }
    }
    for (final box in containers) {
      for (final k in keys) {
        final v = box[k];
        if (v is String && v.trim().isNotEmpty) {
          return v.trim();
        }
      }
    }
    return '';
  }

  /// 从 verify 响应体提取数字 lessonId / value
  static String extractLessonIdFromBody(Map<String, dynamic>? body) {
    if (body == null) return '';
    final containers = <Map<String, dynamic>>[
      if (body['data'] is Map) Map<String, dynamic>.from(body['data'] as Map),
      body,
    ];
    for (final box in containers) {
      for (final k in const ['lessonId', 'lesson_id', 'value']) {
        final v = (box[k] ?? '').toString().trim();
        if (v.isNotEmpty && RegExp(r'^\d+$').hasMatch(v)) {
          return v;
        }
      }
    }
    return '';
  }

  /// 雨课堂 1.3.7 官方动态码三段校验链路（方案 A）：
  /// 1. POST /api/v3/app/qr-code/verify（头 X-App-Flow: v3，体 qrContent + qrTime）→ ticket
  /// 2. 校验非学生角色（role != 5 跳过）与错误分类（51201 不合规范 / 51203 需升级 / 过期）
  /// 3. 若返回 ticket：仅当 checkin(lessonId, ticket: ticket) 返回 code == 0 才算签到成功；
  ///    allowLidFetch=false 时禁止在 5 秒动态码窗口内多花一次 /app/scan 往返。
  Future<RainQrVerifyResult> verifyQr(
    Dio dio,
    String qrText, {
    String lessonId = '',
    bool allowLidFetch = true,
  }) async {
    final text = qrText.trim();
    if (text.isEmpty) {
      return const RainQrVerifyResult(
        ok: false,
        code: -1,
        msg: 'empty qr text',
      );
    }

    final verifyResp = await dio.post<dynamic>(
      '/api/v3/app/qr-code/verify',
      data: {
        'qrContent': text,
        'qrTime': DateTime.now().millisecondsSinceEpoch,
      },
      options: Options(headers: const {'X-App-Flow': 'v3'}),
    );
    final body = _asJsonMap(verifyResp.data);
    final raw = body != null ? jsonEncode(body) : '${verifyResp.data ?? ''}';
    final code = body?['code'] is int
        ? body!['code'] as int
        : int.tryParse('${body?['code'] ?? ''}');
    final msg = (body?['msg'] ?? '').toString();
    final blob = '$msg $raw'.toUpperCase();

    var qrInvalid = false;
    var qrExpired = false;
    var needUpgrade = false;
    if (code == 51201) {
      qrInvalid = true;
    } else if (blob.contains('EXPIRED') ||
        msg.contains('过期') ||
        msg.contains('失效') ||
        blob.contains('INVALID')) {
      qrExpired = true;
    }
    if (code == 51203 || msg.contains('请升级') || blob.contains('UPGRADE')) {
      needUpgrade = true;
    }

    if (code != 0) {
      return RainQrVerifyResult(
        ok: false,
        code: code,
        msg: msg,
        qrExpired: qrExpired,
        qrInvalid: qrInvalid,
        needUpgrade: needUpgrade,
        raw: raw,
      );
    }

    // role == 5 为学生；教师/助教跳过签到防污染名单
    final dataMap = body?['data'] is Map
        ? Map<String, dynamic>.from(body!['data'] as Map)
        : null;
    final roleRaw = dataMap?['role'];
    if (roleRaw != null && roleRaw.toString().trim().isNotEmpty) {
      final roleInt = int.tryParse(roleRaw.toString().trim());
      if (roleInt != null && roleInt != 5) {
        return RainQrVerifyResult(
          ok: true,
          code: 0,
          msg: 'skipped non-student (role=$roleInt)',
          skippedRole: true,
          raw: raw,
        );
      }
    }

    final ticket = extractTicketFromBody(body);
    var lid = lessonId.trim().isNotEmpty
        ? lessonId.trim()
        : extractLessonIdFromBody(body);

    if (ticket.isNotEmpty) {
      if (lid.isEmpty && allowLidFetch) {
        try {
          final scanResp = await dio.post<dynamic>(
            '/api/v3/app/scan',
            data: {'url': text},
          );
          final scanBody = _asJsonMap(scanResp.data);
          if (scanBody?['code'] == 0) {
            lid = (scanBody?['data']?['value'] ?? '').toString().trim();
          }
        } catch (_) {}
      }
      if (lid.isEmpty) {
        return RainQrVerifyResult(
          ok: false,
          code: -1,
          msg: 'missing lessonId for ticket checkin',
          ticket: ticket,
          ticketChecked: true,
          raw: raw,
        );
      }

      final checkResp = await dio.post<dynamic>(
        '/api/v3/lesson/checkin',
        data: {
          'source': 21,
          'lessonId': lid,
          'joinIfNotIn': true,
          'ticket': ticket,
        },
        options: Options(headers: const {'X-App-Flow': 'v3'}),
      );
      final checkBody = _asJsonMap(checkResp.data);
      final checkRaw = checkBody != null
          ? jsonEncode(checkBody)
          : '${checkResp.data ?? ''}';
      final ccode = checkBody?['code'] is int
          ? checkBody!['code'] as int
          : int.tryParse('${checkBody?['code'] ?? ''}');
      final cmsg = (checkBody?['msg'] ?? '').toString();
      final cblob = '$cmsg $checkRaw'.toUpperCase();
      final cUpgrade =
          ccode == 51203 || cmsg.contains('请升级') || cblob.contains('UPGRADE');
      final cExpired =
          !cUpgrade &&
          ccode != 0 &&
          (cblob.contains('EXPIRED') ||
              cmsg.contains('过期') ||
              cmsg.contains('失效'));

      if (ccode == 0) {
        final bearer =
            checkResp.headers.value('set-auth') ??
            verifyResp.headers.value('set-auth') ??
            '';
        final lessonToken =
            (checkBody?['data']?['lessonToken'] ??
                    body?['data']?['lessonToken'] ??
                    '')
                .toString();
        return RainQrVerifyResult(
          ok: true,
          code: 0,
          msg: cmsg,
          lessonId: lid,
          ticket: ticket,
          bearer: bearer,
          lessonToken: lessonToken,
          ticketChecked: true,
          raw: checkRaw,
        );
      }

      return RainQrVerifyResult(
        ok: false,
        code: ccode,
        msg: cmsg,
        lessonId: lid,
        ticket: ticket,
        qrExpired: cExpired,
        needUpgrade: cUpgrade,
        ticketChecked: true,
        raw: checkRaw,
      );
    }

    // 没有 ticket 时，verify 只证明二维码本身有效，绝不能据此判定签到成功。
    // 必须实际调用 checkin 并检查结果；拿不到 lessonId 时允许回退旧 scan 链路，
    // 不能标记 ticketChecked，否则会堵死本来可用的 /app/scan。
    final verifyBearer = verifyResp.headers.value('set-auth') ?? '';
    final verifyLessonToken = (body?['data']?['lessonToken'] ?? '').toString();
    if (lid.isEmpty && allowLidFetch) {
      try {
        final scanResp = await dio.post<dynamic>(
          '/api/v3/app/scan',
          data: {'url': text},
        );
        final scanBody = _asJsonMap(scanResp.data);
        if (scanBody?['code'] == 0) {
          lid = (scanBody?['data']?['value'] ?? '').toString().trim();
        }
      } catch (_) {}
    }
    if (lid.isEmpty) {
      return RainQrVerifyResult(
        ok: false,
        code: -1,
        msg: 'verify succeeded without ticket or lessonId',
        ticketChecked: false,
        raw: raw,
      );
    }

    try {
      final checkResp = await dio.post<dynamic>(
        '/api/v3/lesson/checkin',
        data: {'source': 21, 'lessonId': lid, 'joinIfNotIn': true},
        options: Options(headers: const {'X-App-Flow': 'v3'}),
      );
      final checkBody = _asJsonMap(checkResp.data);
      final checkRaw = checkBody != null
          ? jsonEncode(checkBody)
          : '${checkResp.data ?? ''}';
      final ccode = checkBody?['code'] is int
          ? checkBody!['code'] as int
          : int.tryParse('${checkBody?['code'] ?? ''}');
      final cmsg = (checkBody?['msg'] ?? '').toString();
      final cblob = '$cmsg $checkRaw'.toUpperCase();
      final cUpgrade =
          ccode == 51203 || cmsg.contains('请升级') || cblob.contains('UPGRADE');
      final cExpired =
          !cUpgrade &&
          ccode != 0 &&
          (cblob.contains('EXPIRED') ||
              cmsg.contains('过期') ||
              cmsg.contains('失效'));

      if (ccode == 0) {
        final lessonToken = (checkBody?['data']?['lessonToken'] ?? '')
            .toString()
            .trim();
        return RainQrVerifyResult(
          ok: true,
          code: 0,
          msg: cmsg.isNotEmpty ? cmsg : msg,
          lessonId: lid,
          bearer: checkResp.headers.value('set-auth') ?? verifyBearer,
          lessonToken: lessonToken.isNotEmpty ? lessonToken : verifyLessonToken,
          ticketChecked: true,
          raw: checkRaw,
        );
      }
      return RainQrVerifyResult(
        ok: false,
        code: ccode,
        msg: cmsg,
        lessonId: lid,
        qrExpired: cExpired,
        needUpgrade: cUpgrade,
        ticketChecked: true,
        raw: checkRaw,
      );
    } on DioException catch (e) {
      return RainQrVerifyResult(
        ok: false,
        code: -1,
        msg: 'checkin failed: ${e.message ?? e}',
        lessonId: lid,
        ticketChecked: true,
        raw: raw,
      );
    }
  }

  /// 解析雨课堂动态二维码 URL 并完成多账号签到（优先 1.3.7 verify+ticket，必要时回退旧 scan）
  Future<QrSignResult> signInByQrUrl(
    String qrUrl, {
    List<HelperAccount>? accounts,
    String lessonId = '',
    bool allowLidFetch = true,
  }) async {
    final server = RainServer.fromUrl(qrUrl) ?? RainServer.yuketang;
    var targetAccounts =
        accounts ??
        await store.accountsFor(HelperPlatform.rainClassroom, server: server);
    if (accounts == null && targetAccounts.isEmpty) {
      targetAccounts = await store.accountsFor(HelperPlatform.rainClassroom);
    }

    if (targetAccounts.isEmpty) {
      return QrSignResult(
        platform: HelperPlatform.rainClassroom,
        server: server,
        url: qrUrl,
        results: const [],
      );
    }

    final results = await Future.wait(
      targetAccounts.map((account) async {
        try {
          final hasApp = await store.hasSlotCookies(
            account.uid,
            CookieSlot.app,
          );
          final dio = await _dioForAccount(
            account,
            serverOverride: server,
            slot: hasApp ? CookieSlot.app : CookieSlot.web,
          );

          // 1) 优先走 1.3.7 官方 qr-code/verify + ticket 链路
          RainQrVerifyResult? vRes;
          try {
            vRes = await verifyQr(
              dio,
              qrUrl,
              lessonId: lessonId,
              allowLidFetch: allowLidFetch,
            );
          } catch (_) {
            vRes = null;
          }

          if (vRes != null) {
            if (vRes.ok) {
              return AccountSignResult(
                uid: account.uid,
                name: account.name,
                success: true,
                message: vRes.skippedRole ? '非学生角色，已跳过' : '签到成功',
                raw: vRes.raw,
              );
            }
            final stopFallback =
                (vRes.code != null && authFailCodes.contains(vRes.code)) ||
                vRes.ticketChecked ||
                vRes.qrExpired ||
                vRes.needUpgrade;
            if (stopFallback) {
              final reason = vRes.needUpgrade
                  ? '服务端要求升级客户端 (错误码: ${vRes.code ?? 51203})'
                  : vRes.qrExpired
                  ? '动态二维码已过期'
                  : (vRes.msg.isNotEmpty
                        ? vRes.msg
                        : '签到失败 (错误码: ${vRes.code ?? '-'})');
              return AccountSignResult(
                uid: account.uid,
                name: account.name,
                success: false,
                message: reason,
                raw: vRes.raw,
              );
            }
          }

          // 2) 回退旧两步链路（兼容普通静态码或 51201 / 404 接口差异）
          final scanResp = await dio.post<dynamic>(
            '/api/v3/app/scan',
            data: {'url': qrUrl},
          );
          final scanBody = _asJsonMap(scanResp.data);
          final scanCode = scanBody?['code'];
          if (scanCode != 0) {
            final fallbackMsg = scanCode == 51203
                ? '动态二维码已过期或需升级'
                : (scanCode == 51201
                      ? '动态二维码不合规范 (51201)'
                      : '扫码失败 (错误码: $scanCode)');
            return AccountSignResult(
              uid: account.uid,
              name: account.name,
              success: false,
              message: fallbackMsg,
              raw: jsonEncode(scanBody),
            );
          }

          final resolvedLid = (scanBody?['data']?['value'] ?? lessonId)
              .toString()
              .trim();
          if (resolvedLid.isEmpty) {
            return AccountSignResult(
              uid: account.uid,
              name: account.name,
              success: false,
              message: '未获取到 lessonId',
            );
          }

          final checkInResp = await dio.post<dynamic>(
            '/api/v3/lesson/checkin',
            data: {'source': 21, 'lessonId': resolvedLid, 'joinIfNotIn': true},
          );
          final checkInBody = _asJsonMap(checkInResp.data);
          final checkCode = checkInBody?['code'];
          final ok = checkCode == 0;
          return AccountSignResult(
            uid: account.uid,
            name: account.name,
            success: ok,
            message: ok
                ? '签到成功'
                : (checkCode == 51203 ? '动态二维码已过期' : '签到失败 (错误码: $checkCode)'),
            raw: jsonEncode(checkInBody),
          );
        } catch (e) {
          return AccountSignResult(
            uid: account.uid,
            name: account.name,
            success: false,
            message: '签到请求失败: $e',
          );
        }
      }),
    );

    return QrSignResult(
      platform: HelperPlatform.rainClassroom,
      server: server,
      url: qrUrl,
      results: results,
    );
  }

  /// 查询某节课的位置签到资格并用服务端下发的中心点（或回退坐标）提交
  Future<RainSignResult> checkAndSubmitLocation(
    HelperAccount account, {
    required String lessonId,
    required String bearer,
    ({double lat, double lng, String address})? fallbackLocation,
    Dio? dioOverride,
  }) async {
    final dio = dioOverride ?? await _dioForAccount(account);
    final authHdr = <String, dynamic>{
      if (bearer.isNotEmpty) 'authorization': 'Bearer $bearer',
    };
    final eligResp = await dio.get<dynamic>(
      '/api/v3/lesson/location-checkin/eligibility',
      options: Options(headers: authHdr),
    );
    final eligBody = _asJsonMap(eligResp.data);
    if (eligBody?['code'] != 0) {
      return RainSignResult(
        ok: true,
        status: 'unknown',
        detail: eligBody?['msg']?.toString() ?? '无法探测位置签到状态',
        code: eligBody?['code'] as int?,
      );
    }
    final data = _asJsonMap(eligBody?['data']) ?? const {};
    if (data['needLocationSignIn'] != true) {
      return const RainSignResult(
        ok: true,
        status: 'skipped',
        detail: '本次课程无需位置签到',
      );
    }

    final sess = _asJsonMap(data['session']) ?? const {};
    double? lat = (sess['centerLat'] as num?)?.toDouble();
    double? lng = (sess['centerLng'] as num?)?.toDouble();
    var source = 'server';
    var address = (sess['locationName'] ?? '').toString();

    if (lat == null || lng == null) {
      if (fallbackLocation != null) {
        lat = fallbackLocation.lat;
        lng = fallbackLocation.lng;
        if (address.isEmpty) address = fallbackLocation.address;
        source = 'config';
      } else {
        return const RainSignResult(
          ok: false,
          status: 'need_location',
          detail: '需要位置签到，但服务端未下发签到坐标且未配置本地位置',
        );
      }
    }

    if (data['canSign'] == false) {
      return RainSignResult(
        ok: false,
        status: 'need_location',
        detail: (data['reason'] ?? '当前不可提交位置签到（可能不在范围或已超时）').toString(),
        locationLat: lat,
        locationLng: lng,
        locationSource: source,
      );
    }

    final submitResp = await dio.post<dynamic>(
      '/api/v3/lesson/location-checkin/submit',
      data: {
        'lat': lat.toString(),
        'lng': lng.toString(),
        'lessonId': lessonId,
        'source': 27,
        'address': address,
      },
      options: Options(headers: authHdr),
    );
    final submitBody = _asJsonMap(submitResp.data);
    final code = submitBody?['code'] as int?;
    final msg = (submitBody?['msg'] ?? '').toString();
    if (code == 0) {
      return RainSignResult(
        ok: true,
        status: 'checked',
        detail: '位置签到成功（坐标来自${source == 'server' ? '服务端' : '配置'}）',
        code: 0,
        msg: msg,
        channel: 'location',
        locationLat: lat,
        locationLng: lng,
        locationSource: source,
      );
    }
    return RainSignResult(
      ok: false,
      status: 'failed',
      detail: msg.isNotEmpty ? msg : '位置签到失败 (code=$code)',
      code: code,
      msg: msg,
      locationLat: lat,
      locationLng: lng,
      locationSource: source,
    );
  }

  /// 雨课堂完整签到判定（对齐 HFUTone yktapi.signin_full）：
  /// - 优先用 App Cookie 槽免扫过 50070；仅有 Web 槽时按 `mode` 尝试扫码或 App 头对照；
  /// - 检查 rollcall 区分「已进班待签到 (joined)」与「真正已签 (checked)」；
  /// - 若开启位置签到则自动用服务端下发中心点提交。
  Future<RainSignResult> signinFull(
    HelperAccount account, {
    required String lessonId,
    String classroomId = '',
    String mode = 'both',
    String qrUrl = '',
    ({double lat, double lng, String address})? fallbackLocation,
    bool? knownSigned,
  }) async {
    var effectiveMode = mode.trim().toLowerCase();
    if (!const {'app', 'scan', 'both'}.contains(effectiveMode)) {
      effectiveMode = 'both';
    }
    final trimmedQr = qrUrl.trim();
    if (effectiveMode == 'scan' && trimmedQr.isEmpty) {
      return const RainSignResult(
        ok: false,
        status: 'need_scan',
        detail: '当前设为仅扫码通道，需要动态二维码',
        channel: 'scan',
      );
    }

    final webDio = await _dioForAccount(account, slot: CookieSlot.web);
    final hasApp = await store.hasSlotCookies(account.uid, CookieSlot.app);
    final appDio = hasApp
        ? await _dioForAccount(account, slot: CookieSlot.app)
        : webDio;

    int? code;
    String msg = '';
    String bearer = '';
    String lessonToken = '';
    var channel = '';
    var usedDio = webDio;

    Future<void> runCheckin(
      Dio dio,
      int source,
      String ch, {
      bool withReferer = false,
      String? overrideLessonId,
    }) async {
      final targetLessonId =
          (overrideLessonId != null && overrideLessonId.isNotEmpty)
          ? overrideLessonId
          : lessonId;
      final resp = await dio.post<dynamic>(
        '/api/v3/lesson/checkin',
        data: {
          'source': source,
          'lessonId': targetLessonId,
          'joinIfNotIn': true,
        },
        options: Options(
          headers: withReferer
              ? {
                  'Referer':
                      '${account.effectiveServer.baseUrl}/lesson/fullscreen/v3/$targetLessonId',
                }
              : const <String, dynamic>{},
        ),
      );
      final body = _asJsonMap(resp.data);
      code = body?['code'] as int?;
      msg = (body?['msg'] ?? '').toString();
      bearer = resp.headers.value('set-auth') ?? '';
      lessonToken = (body?['data']?['lessonToken'] ?? '').toString();
      channel = ch;
      usedDio = dio;
    }

    if (trimmedQr.isNotEmpty &&
        (effectiveMode == 'scan' || effectiveMode == 'both')) {
      // 优先走 1.3.7 verify_qr + ticket 链路（自动签到已有 lessonId，避免多一次 /app/scan 吃掉 5s 窗口）
      RainQrVerifyResult? vRes;
      try {
        vRes = await verifyQr(
          appDio,
          trimmedQr,
          lessonId: lessonId,
          allowLidFetch: lessonId.isEmpty,
        );
      } catch (_) {
        vRes = null;
      }

      var shouldLegacyScan = true;
      if (vRes != null) {
        if (vRes.ok) {
          code = 0;
          msg = vRes.msg.isNotEmpty ? vRes.msg : '签到成功';
          bearer = vRes.bearer;
          lessonToken = vRes.lessonToken;
          channel = 'verify';
          usedDio = appDio;
          shouldLegacyScan = false;
        } else if ((vRes.code != null && authFailCodes.contains(vRes.code)) ||
            vRes.ticketChecked ||
            vRes.qrExpired ||
            vRes.needUpgrade) {
          code = vRes.code;
          msg = vRes.msg;
          channel = 'verify';
          usedDio = appDio;
          shouldLegacyScan = false;
        }
      }

      if (shouldLegacyScan) {
        final scanResp = await appDio.post<dynamic>(
          '/api/v3/app/scan',
          data: {'url': trimmedQr},
        );
        final scanBody = _asJsonMap(scanResp.data);
        final scanCode = scanBody?['code'] as int?;
        if (scanCode == 0) {
          final scannedLesson = (scanBody?['data']?['value'] ?? lessonId)
              .toString();
          if (scannedLesson.isNotEmpty) {
            await runCheckin(
              appDio,
              21,
              'scan',
              overrideLessonId: scannedLesson,
            );
          }
        } else {
          code = scanCode;
          msg = (scanBody?['msg'] ?? '').toString();
        }
      }
    }

    if (effectiveMode != 'scan' && (code == null || code != 0)) {
      await runCheckin(appDio, 21, hasApp ? 'app_slot' : 'app_hdr');
      // App 槽认证失败 (50000/50005/50026) 时回退 Web 槽
      if (hasApp && const {50000, 50005, 50026}.contains(code)) {
        await runCheckin(webDio, 21, 'plain', withReferer: true);
      }
      if (code == 50070) {
        await runCheckin(webDio, 21, 'plain', withReferer: true);
      }
      if (code == 50070) {
        await Future<void>.delayed(const Duration(milliseconds: 300));
        await runCheckin(webDio, 9, 'source9', withReferer: true);
      }
    }

    var nAct = 0;
    if (lessonId.isNotEmpty && classroomId.isNotEmpty) {
      try {
        final rcResp = await webDio.get<dynamic>(
          '/v2/api/web/lesson/rollcall',
          queryParameters: {'lesson_id': lessonId, 'classroom_id': classroomId},
        );
        final rcBody = _asJsonMap(rcResp.data);
        final rcData = rcBody?['data'];
        if (rcData is Map) nAct = rcData.length;
      } catch (_) {}
    }

    bool isAlreadyMsg(String s) =>
        s.toUpperCase().contains('ALREADY') ||
        s.contains('已签到') ||
        s.contains('请勿重复');
    bool isCheckinSuccessMsg(String s) {
      final lower = s.trim().toLowerCase();
      return s.contains('签到成功') || lower == 'success';
    }

    if (code == 0) {
      if (isCheckinSuccessMsg(msg)) {
        return RainSignResult(
          ok: true,
          status: 'checked',
          detail: '签到成功（$msg）',
          code: code,
          msg: msg,
          channel: channel,
          lessonToken: lessonToken,
          bearer: bearer,
        );
      }
      if (isAlreadyMsg(msg) || knownSigned == true) {
        return RainSignResult(
          ok: true,
          status: 'already',
          detail: msg.isNotEmpty ? '服务器提示已签到（$msg）' : '服务器已记录签到',
          code: code,
          msg: msg,
          channel: channel,
          lessonToken: lessonToken,
          bearer: bearer,
        );
      }
      if (nAct > 0) {
        try {
          final loc = await checkAndSubmitLocation(
            account,
            lessonId: lessonId,
            bearer: bearer,
            fallbackLocation: fallbackLocation,
            dioOverride: usedDio,
          );
          if (loc.status == 'checked') {
            return RainSignResult(
              ok: true,
              status: 'checked',
              detail: loc.detail,
              code: 0,
              channel: channel,
              lessonToken: lessonToken,
              bearer: bearer,
              locationLat: loc.locationLat,
              locationLng: loc.locationLng,
              locationSource: loc.locationSource,
            );
          }
          if (loc.status == 'need_location' || loc.status == 'failed') {
            return loc;
          }
        } catch (_) {}
        return RainSignResult(
          ok: true,
          status: 'checked',
          detail: '已进班且老师已发起签到（活动 $nAct 条）',
          code: 0,
          msg: msg,
          channel: channel,
          lessonToken: lessonToken,
          bearer: bearer,
        );
      }
      return RainSignResult(
        ok: true,
        status: 'joined',
        detail: '进班成功，老师尚未发起签到',
        code: 0,
        msg: msg,
        channel: channel,
        lessonToken: lessonToken,
        bearer: bearer,
      );
    }

    if (isAlreadyMsg(msg)) {
      return RainSignResult(
        ok: true,
        status: 'already',
        detail: '服务器提示已签到（$msg）',
        code: code,
        msg: msg,
        channel: channel,
      );
    }

    if (code == 50070 || msg.toUpperCase().contains('DYNAMIC_QR')) {
      return RainSignResult(
        ok: false,
        status: 'need_scan',
        detail: '动态二维码签到：需要扫码或有效 App 身份',
        code: code,
        msg: msg,
        channel: channel,
      );
    }

    if (msg.toUpperCase().contains('LESSON_END')) {
      return RainSignResult(
        ok: false,
        status: 'ended',
        detail: '课堂已结束（LESSON_END）',
        code: code,
        msg: msg,
        channel: channel,
      );
    }

    return RainSignResult(
      ok: false,
      status: 'failed',
      detail: '签到失败 code=${code ?? '-'} $msg'.trim(),
      code: code,
      msg: msg,
      channel: channel,
    );
  }

  /// 连接雨课堂课堂 WebSocket，监听题目解锁并自动生成/提交答案
  /// 支持文字 + 对应 PPT 课件图像双保险解析（多协议 AiQuizService 或兼容旧 ClassroomAnswer）
  Future<void> watchLessonAndAnswer({
    required HelperAccount account,
    required String lessonId,
    String apiKey = '',
    bool autoSubmit = false,
    Duration delay = const Duration(seconds: 3),
    void Function(AutoAnswerEvent event)? onEvent,
    Future<void>? cancelSignal,
    ClassroomAnswer? answerClient,
    AiQuizConfig? aiQuizConfig,
    AiQuizService? aiQuizService,
  }) async {
    final server = account.effectiveServer;
    final dio = await _dioForAccount(account, serverOverride: server);

    final checkInResp = await dio.post<dynamic>(
      '/api/v3/lesson/checkin',
      data: {'source': 21, 'lessonId': lessonId, 'joinIfNotIn': true},
    );
    final checkInBody = _asJsonMap(checkInResp.data);
    if (checkInBody == null || checkInBody['code'] != 0) {
      throw StateError('加入课堂失败: ${checkInBody?['msg'] ?? checkInResp.data}');
    }

    final bearerToken = checkInResp.headers.value('set-auth') ?? '';
    final lessonToken = checkInBody['data']?['lessonToken']?.toString() ?? '';
    if (bearerToken.isEmpty || lessonToken.isEmpty) {
      throw StateError('缺少课堂认证令牌');
    }

    final ws = await WebSocket.connect(server.wsUrl);
    final done = Completer<void>();
    final llm =
        answerClient ?? (apiKey.trim().isNotEmpty ? ClassroomAnswer() : null);
    final shouldCloseLlm = answerClient == null && llm != null;
    final quizSvc =
        aiQuizService ?? (aiQuizConfig != null ? AiQuizService() : null);
    final shouldCloseQuizSvc = aiQuizService == null && quizSvc != null;

    var cancelled = false;
    String? currentPresId;
    final Map<String, Map<String, dynamic>> problemCache = {};
    final Map<String, String> problemSlideImageCache = {};
    final Set<String> handledProblems = {};

    cancelSignal?.then((_) {
      cancelled = true;
      if (!done.isCompleted) done.complete();
      ws.close();
    });

    Future<void> ensurePresentationLoaded(String presId) async {
      if (presId.isEmpty) return;
      currentPresId = presId;
      final resp = await dio.get<dynamic>(
        '/api/v3/lesson/presentation/fetch',
        queryParameters: {'presentation_id': presId},
        options: Options(headers: {'authorization': 'Bearer $bearerToken'}),
      );
      final body = _asJsonMap(resp.data);
      final slides = body?['data']?['slides'];
      if (slides is List) {
        for (final slide in slides.whereType<Map>()) {
          final prob = slide['problem'];
          if (prob is Map) {
            final pid = (prob['problemId'] ?? prob['id'] ?? '').toString();
            if (pid.isNotEmpty) {
              problemCache[pid] = Map<String, dynamic>.from(prob);
              final imgUrl =
                  (slide['cover'] ??
                          slide['pic'] ??
                          slide['thumbnail'] ??
                          prob['pic'] ??
                          '')
                      .toString()
                      .trim();
              if (imgUrl.startsWith('http://') ||
                  imgUrl.startsWith('https://')) {
                problemSlideImageCache[pid] = imgUrl;
              }
            }
          }
        }
      }
    }

    Future<void> handleUnlockProblem(Map<String, dynamic> data) async {
      final problemData = _asJsonMap(data['problem']);
      if (problemData == null) return;
      final problemId = (problemData['prob'] ?? problemData['sid'] ?? '')
          .toString();
      if (problemId.isEmpty || handledProblems.contains(problemId)) return;
      handledProblems.add(problemId);

      if (!problemCache.containsKey(problemId) && currentPresId != null) {
        await ensurePresentationLoaded(currentPresId!);
      }
      final detail = problemCache[problemId];
      if (detail == null) {
        onEvent?.call(
          AutoAnswerEvent(
            problemId: problemId,
            question: '',
            answer: '',
            submitted: false,
            message: '收到题目解锁但未找到题目详情',
          ),
        );
        return;
      }

      final questionText = classroomProblemText(detail);
      final problemType = detail['problemType'] as int? ?? 1;
      final typeLabel = switch (problemType) {
        1 => '单选题',
        2 => '多选题',
        3 => '投票题',
        4 => '填空题',
        5 => '主观题',
        6 => '判断题',
        _ => '',
      };

      // 同时拉取对应 PPT 课件图像，实现「题干文字 + 课件截图」双保险解析。
      // 只有确实配置了 AI（或旧版 DashScope Key）时才下载图片，避免无 Key 时
      // 每道题都白等一次最长 8 秒的图片请求。
      Uint8List? slideBytes;
      var slideMime = 'image/jpeg';
      final slideImgUrl = problemSlideImageCache[problemId] ?? '';
      final quizConfig = aiQuizConfig;
      final effectiveQuizKey = quizConfig?.apiKey.trim().isNotEmpty == true
          ? quizConfig!.apiKey.trim()
          : apiKey.trim();
      final quizReady =
          quizSvc != null &&
          quizConfig != null &&
          (effectiveQuizKey.isNotEmpty ||
              quizConfig.baseUrl.contains('localhost') ||
              quizConfig.baseUrl.contains('127.0.0.1'));
      final legacyReady = llm != null && apiKey.trim().isNotEmpty;
      final wantVision = quizReady ? quizConfig.enableVision : legacyReady;
      if (wantVision && slideImgUrl.isNotEmpty) {
        try {
          final imgResp = await dio.get<List<int>>(
            slideImgUrl,
            options: Options(
              responseType: ResponseType.bytes,
              receiveTimeout: const Duration(seconds: 8),
            ),
          );
          final rawBytes = imgResp.data;
          if (rawBytes != null &&
              rawBytes.isNotEmpty &&
              rawBytes.length <= 6 * 1024 * 1024) {
            slideBytes = Uint8List.fromList(rawBytes);
            final ct = (imgResp.headers.value('content-type') ?? '')
                .toLowerCase();
            var headerMime = 'image/jpeg';
            if (ct.contains('png')) {
              headerMime = 'image/png';
            } else if (ct.contains('webp')) {
              headerMime = 'image/webp';
            } else if (ct.contains('jpeg') || ct.contains('jpg')) {
              headerMime = 'image/jpeg';
            }
            // HTTP 头不可靠（很多课件图片是 JPEG 但返回 octet-stream），
            // 优先按文件头识别真实格式，避免把 JPEG 当成 PNG 发给模型。
            slideMime = _sniffImageMime(slideBytes, headerMime);
          }
        } catch (_) {
          slideBytes = null;
        }
      }

      var aiAnswer = '';
      var answerSourceTag = '';
      if (quizReady) {
        final effectiveCfg =
            quizConfig.apiKey.trim().isEmpty && apiKey.trim().isNotEmpty
            ? quizConfig.copyWith(apiKey: apiKey.trim())
            : quizConfig;
        final res = await quizSvc.solve(
          config: effectiveCfg,
          typeName: typeLabel,
          questionText: questionText,
          imageBytes: slideBytes,
          imageMime: slideMime,
        );
        if (res.ok) {
          aiAnswer = res.suggested.isNotEmpty ? res.suggested : res.raw;
          final parts = <String>[
            if (res.usedImage) '文字+PPT识图' else '纯文字',
            if (res.confidenceLabel.isNotEmpty) res.confidenceLabel,
          ];
          if (parts.isNotEmpty) answerSourceTag = '（${parts.join(' · ')}）';
        }
      } else if (llm != null &&
          apiKey.trim().isNotEmpty &&
          (questionText.isNotEmpty || slideBytes != null)) {
        aiAnswer = await llm.generate(
          apiKey: apiKey,
          input: questionText,
          png: slideBytes,
          imageMime: slideMime,
        );
        if (slideBytes != null) answerSourceTag = '（文字+PPT识图）';
      }

      if (delay > Duration.zero) {
        await Future<void>.delayed(delay);
      }
      if (cancelled) return;

      final parsedResult = _parseRainAnswer(problemType, aiAnswer);

      var submitted = false;
      var msg = aiAnswer.isEmpty
          ? '未配置 API Key，仅记录题目'
          : '已生成答案草稿$answerSourceTag';

      if (autoSubmit && parsedResult != null) {
        final submitResp = await dio.post<dynamic>(
          '/api/v3/lesson/problem/answer',
          data: {
            'problemId': problemId,
            'dt': DateTime.now().millisecondsSinceEpoch,
            'problemType': problemType,
            'result': parsedResult,
          },
          options: Options(headers: {'authorization': 'Bearer $bearerToken'}),
        );
        final submitBody = _asJsonMap(submitResp.data);
        submitted = submitBody?['code'] == 0;
        msg = submitted
            ? '自动提交成功'
            : '提交失败 (${submitBody?['code'] ?? 'unknown'})';
      }

      onEvent?.call(
        AutoAnswerEvent(
          problemId: problemId,
          question: questionText,
          answer: aiAnswer,
          submitted: submitted,
          message: msg,
        ),
      );
    }

    ws.listen(
      (raw) async {
        try {
          final data = _asJsonMap(raw);
          if (data == null) return;
          final op = data['op']?.toString();
          switch (op) {
            case 'hello':
              if (data['message'] == 'lesson finished') {
                if (!done.isCompleted) done.complete();
                await ws.close();
                return;
              }
              final presId = data['presentation']?.toString() ?? '';
              if (presId.isNotEmpty) {
                await ensurePresentationLoaded(presId);
              }
              break;
            case 'showpresentation':
              final presId = data['presentation']?.toString() ?? '';
              if (presId.isNotEmpty && presId != currentPresId) {
                await ensurePresentationLoaded(presId);
              }
              break;
            case 'unlockproblem':
              await handleUnlockProblem(data);
              break;
            case 'lessonfinished':
              if (!done.isCompleted) done.complete();
              await ws.close();
              break;
          }
        } catch (_) {}
      },
      onDone: () {
        if (!done.isCompleted) done.complete();
      },
      onError: (Object err) {
        if (!done.isCompleted) done.completeError(err);
      },
    );

    ws.add(
      jsonEncode({
        'op': 'hello',
        'userid': account.uid,
        'role': 'student',
        'auth': lessonToken,
        'lessonid': lessonId,
      }),
    );

    try {
      await done.future;
    } finally {
      if (shouldCloseLlm) llm.close();
      if (shouldCloseQuizSvc) quizSvc.close();
    }
  }

  dynamic _parseRainAnswer(int problemType, String aiText) {
    final trimmed = aiText.trim();
    if (trimmed.isEmpty) return null;

    switch (problemType) {
      case 1: // 单选
      case 6: // 判断
        final m = RegExp(r'\b([A-H])\b').firstMatch(trimmed.toUpperCase());
        return m != null ? [m.group(1)!] : null;
      case 2: // 多选
      case 3: // 投票
        final letters = RegExp(
          r'\b([A-H]+)\b',
        ).allMatches(trimmed.toUpperCase()).map((m) => m.group(1)!).join('');
        final unique = letters.split('').toSet().toList()..sort();
        return unique.isEmpty ? null : unique;
      case 4: // 填空
        return [trimmed.split('\n').first.trim()];
      case 5: // 主观题
        return {
          'content': trimmed,
          'pics': [
            {'pic': '', 'thumb': ''},
          ],
          'videos': [],
        };
      default:
        return null;
    }
  }

  /// 按图片文件头识别 MIME，识别不出时保留 HTTP 头推断值。
  static String _sniffImageMime(Uint8List bytes, String fallback) {
    if (bytes.length >= 3 &&
        bytes[0] == 0xFF &&
        bytes[1] == 0xD8 &&
        bytes[2] == 0xFF) {
      return 'image/jpeg';
    }
    if (bytes.length >= 8 &&
        bytes[0] == 0x89 &&
        bytes[1] == 0x50 &&
        bytes[2] == 0x4E &&
        bytes[3] == 0x47) {
      return 'image/png';
    }
    if (bytes.length >= 12 &&
        bytes[0] == 0x52 &&
        bytes[1] == 0x49 &&
        bytes[2] == 0x46 &&
        bytes[3] == 0x46 &&
        bytes[8] == 0x57 &&
        bytes[9] == 0x45 &&
        bytes[10] == 0x42 &&
        bytes[11] == 0x50) {
      return 'image/webp';
    }
    return fallback;
  }
}
