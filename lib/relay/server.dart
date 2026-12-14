import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:dio/dio.dart';
import 'package:path/path.dart' as p;

import '../agent/agent_config.dart';
import '../agent/agent_scheduler.dart';
import '../agent/classroom_agent.dart';
import '../classroom_core/auto_sign_engine.dart';
import '../classroom_core/chaoxing_client.dart';
import '../classroom_core/models.dart';
import '../classroom_core/qr_sign_dispatcher.dart';
import '../classroom_core/rain_client.dart';
import '../classroom_core/store.dart';
import '../classroom_core/webhook_notifier.dart';
import '../cli/store.dart';
import '../models/academic_course.dart';
import '../models/course.dart';
import '../services/ai_quiz_service.dart';
import '../services/asr.dart';
import '../services/classroom_answer.dart';
import '../services/hfut_api.dart';
import '../services/process_tools.dart';
import '../services/qr_decode.dart';
import 'jobs.dart';
import 'live_qr_watch.dart';
import 'media.dart';
import 'notifications.dart';
import 'school_account.dart';
import '../services/campus_time.dart';

class RelayServer {
  static const int maxDevices = 32;
  static const Duration inviteTtl = Duration(minutes: 15);

  final String accessKey;

  /// 交给受邀设备的公网网关密钥（Nginx 侧校验，中继本身不强制）
  final String gatewayKey;
  final bool manageExternalApiLifecycle;
  final HfutApi api;
  final AgentStore store;
  final Uri origin;
  final String _ownerHash;
  final Future<String> Function(String) _baseReadSecret;

  /// 系统密钥库写不进去时的加密文件存储
  final RelaySealedSecrets sealedSecrets;

  /// 读密钥：先看中继加密存储（客户端写入的），再看 systemd 凭据 / 系统密钥库
  Future<String> readSecret(String key) async {
    final sealed = await sealedSecrets.read(key);
    return sealed.isNotEmpty ? sealed : _baseReadSecret(key);
  }

  /// 写密钥：优先系统密钥库；不可用（无头 Linux 无 Secret Service）时改存加密文件
  Future<void> writeSecret(String key, String value) async {
    try {
      await store.setSecret(key, value);
      await sealedSecrets.write(key, '');
    } catch (_) {
      await sealedSecrets.write(key, value);
    }
  }

  /// 读取客户端保存的随堂题 AI 配置；旧版只有 dashscope_key 时也能继续工作。
  Future<AiQuizConfig> _loadAiQuizConfig() async {
    final ownKey = (await readSecret('ai_quiz_api_key')).trim();
    final fallbackKey = ownKey.isNotEmpty
        ? ownKey
        : (await readSecret('dashscope_key')).trim();
    return AiQuizConfig.fromJson(
      await store.read('ai_quiz_config.json', shared: true),
      apiKey: fallbackKey,
    );
  }

  final Map<String, String>? _agentEnvironment;
  final RelayMedia media;
  final _devices = <String>{};
  // 配对码邀请：首次使用前只在内存中有效，过期自动作废
  final _invites = <String, DateTime>{};
  final List<DateTime> _inviteLog = [];
  final List<DateTime> _ownerFailures = [];

  /// 中继端学校账号（加密保存，可由已配对设备修改，过期自动续登）
  final RelaySchoolAccount school;
  final _schoolChallenges = <String, _SchoolChallenge>{};
  final List<DateTime> _schoolLoginLog = [];
  Future<bool>? _relogging;
  DateTime _lastReloginFailure = DateTime.fromMillisecondsSinceEpoch(0);
  Timer? _schoolKeepAlive;

  /// 学校登录用的独立 HfutApi（登录过程会清空 Cookie，不能用正在服务的实例）；测试可注入
  final HfutApi Function()? schoolLoginApi;
  HfutApi _newLoginApi() => schoolLoginApi?.call() ?? HfutApi(api.settings);
  final _pairs = <String, _Pair>{};
  final _grants = <String, _Grant>{};
  final _qrPreviews = <String, (List<int>, DateTime)>{};
  final _qrLoginSessions = <String, _QrLoginSession>{};
  final _courses = <String, Course>{};
  final _catalog = <String, AcademicCourse>{};
  final _recordings = <String, Course>{};
  final _proxy = Dio(
    BaseOptions(
      connectTimeout: const Duration(seconds: 6),
      receiveTimeout: const Duration(seconds: 20),
      followRedirects: false,
    ),
  );
  late final HelperStore helperStore = HelperStore(store);
  late final HeadlessChaoxingClient chaoxing;
  late final HeadlessRainClient rain;
  late final QrSignDispatcher qrDispatcher;
  late final AutoSignEngine autoSign;
  late final LiveQrWatcher liveQr;
  late final AgentConfigStore agentConfigStore = AgentConfigStore(
    store,
    readSecret: readSecret,
    environment: _agentEnvironment,
  );
  late final ClassroomAgent agent;
  late final AgentTaskScheduler scheduler;
  late final RelayNotificationHub notifications = RelayNotificationHub(store);
  late final RelayJobs jobs = RelayJobs(
    store,
    _runJob,
    onFinished: _onJobFinished,
  );
  HttpServer? _http;
  Future<void>? _refreshing;
  Future<void> _deviceWrites = Future.value();
  DateTime _freshUntil = DateTime.fromMillisecondsSinceEpoch(0);
  DateTime _pairWindow = DateTime.now();
  DateTime _lastSystemAuthAlert = DateTime.fromMillisecondsSinceEpoch(0);
  int _pairRequests = 0;
  Timer? _previewSweep;
  Timer? _lessonCheckTimer;
  bool _checkingLessons = false;
  final Set<String> _knownLessonIds = {};

  RelayServer({
    required this.api,
    required this.store,
    required this.origin,
    required String ownerKey,
    required Set<String> mediaHosts,
    String accessKey = '',
    String gatewayKey = '',
    this.schoolLoginApi,
    this.manageExternalApiLifecycle = true,
    Future<String> Function(String)? readSecret,
    HeadlessChaoxingClient? chaoxing,
    HeadlessRainClient? rain,
    QrSignDispatcher? qrDispatcher,
    WebhookNotifier? webhookNotifier,
    ClassroomAgent? agent,
    Dio? agentDio,
    AgentScheduledTranscribeCallback? onScheduledTranscribe,
    Map<String, String>? agentEnvironment,
  }) : accessKey = accessKey.trim(),
       gatewayKey = gatewayKey.trim(),
       school = RelaySchoolAccount(store, ownerKey),
       _ownerHash = digest(ownerKey),
       _baseReadSecret = readSecret ?? store.secret,
       sealedSecrets = RelaySealedSecrets(store, ownerKey),
       _agentEnvironment = agentEnvironment,
       media = RelayMedia(api, mediaHosts, Directory(store.path('relay-hls'))) {
    this.chaoxing = chaoxing ?? HeadlessChaoxingClient(helperStore);
    this.rain = rain ?? HeadlessRainClient(helperStore);
    this.qrDispatcher =
        qrDispatcher ??
        QrSignDispatcher(helperStore, chaoxing: this.chaoxing, rain: this.rain);
    liveQr = LiveQrWatcher(
      frames: (url, cancel) => media.liveFrames(url, cancel),
      decode: decodeQrFrame,
      chaoxingActiveId: (text) {
        final c = this.qrDispatcher.classifyQr(text);
        return c.kind == QrSignKind.chaoxing ? c.activeId : null;
      },
    );
    autoSign = AutoSignEngine(
      helperStore: helperStore,
      chaoxing: this.chaoxing,
      rain: this.rain,
      webhook: webhookNotifier,
      onQrNeeded: _watchLiveQr,
      onAlert:
          ({required title, required body, required level, required meta}) {
            _publishNotification(
              category: RelayPushCategory.autoSign,
              title: title,
              body: body,
              meta: meta,
            );
          },
    );
    this.agent =
        agent ??
        ClassroomAgent(
          configStore: agentConfigStore,
          helperStore: helperStore,
          dio: agentDio,
          onPushAlert: (category, title, body, meta) async {
            final safeCategory = RelayPushCategory.isValid(category)
                ? category
                : RelayPushCategory.system;
            await notifications.publish(
              category: safeCategory,
              title: title,
              body: body,
              meta: meta,
            );
          },
        );
    scheduler = AgentTaskScheduler(
      configStore: agentConfigStore,
      agent: this.agent,
      onTranscribeTask: onScheduledTranscribe ?? _executeScheduledTranscribe,
      onPushAlert: (category, title, body, meta) async {
        final safeCategory = RelayPushCategory.isValid(category)
            ? category
            : RelayPushCategory.system;
        await notifications.publish(
          category: safeCategory,
          title: title,
          body: body,
          meta: meta,
        );
      },
    );
  }

  Future<int> start({int port = 8765}) async {
    await store.initialize();
    final registry = jsonMap(await store.read('relay-devices.json'));
    if (registry['ownerHash'] == _ownerHash && registry['devices'] is List) {
      _devices.addAll(
        (registry['devices'] as List).whereType<String>().take(32),
      );
    }
    await notifications.load();
    await school.load();
    await jobs.load();
    await autoSign.start();
    await scheduler.start();
    final server = _http = await HttpServer.bind(
      InternetAddress.loopbackIPv4,
      port,
    );
    server.idleTimeout = const Duration(seconds: 30);
    server.listen((request) => unawaited(_handle(request)));
    _previewSweep = Timer.periodic(const Duration(seconds: 5), (_) {
      final now = DateTime.now();
      _qrPreviews.removeWhere((_, preview) => !preview.$2.isAfter(now));
      _qrLoginSessions.removeWhere((_, session) => !session.until.isAfter(now));
      _schoolChallenges.removeWhere((_, c) {
        if (c.until.isAfter(now)) return false;
        c.api.close();
        return true;
      });
    });
    // 定期读取课表保持学校会话；过期时用保存的账号自动续登
    _schoolKeepAlive = Timer.periodic(const Duration(minutes: 20), (_) {
      if (!school.hasPassword) return;
      _freshUntil = DateTime.fromMillisecondsSinceEpoch(0);
      unawaited(_refresh().catchError((Object _) {}));
    });
    _lessonCheckTimer = Timer.periodic(
      const Duration(seconds: 30),
      (_) => unawaited(_checkRainLessons()),
    );
    return server.port;
  }

  bool get running => _http != null;
  int get listeningPort => _http?.port ?? 0;
  int get pairedDeviceCount => _devices.length;

  /// 签发一次性邀请 Token：在 [ttl] 内首次使用时转为正式设备凭据，否则作废。
  /// 用于配对码，避免未被领取的配对码留下长期有效的凭据。
  String issueInviteToken({Duration ttl = inviteTtl}) {
    final now = DateTime.now();
    _invites.removeWhere((_, until) => !until.isAfter(now));
    if (_devices.length + _invites.length >= maxDevices) {
      throw const _Fault(409, '已达配对设备上限，请先在已配对设备上退出不用的设备');
    }
    final token = nonce() + nonce();
    _invites[digest(token)] = now.add(ttl);
    return token;
  }

  /// 为本机或受信任操作直接签发一个设备 Token 并持久化
  Future<String> issueLocalDeviceToken() async {
    final token = nonce() + nonce();
    final key = digest(token);
    if (_devices.length >= 32) _devices.remove(_devices.first);
    _devices.add(key);
    await _saveDevices();
    return token;
  }

  Future<void> close() async {
    await _http?.close(force: true);
    _http = null;
    liveQr.cancelAll();
    await autoSign.stop();
    await scheduler.stop();
    await jobs.close();
    await media.close();
    _previewSweep?.cancel();
    _lessonCheckTimer?.cancel();
    _schoolKeepAlive?.cancel();
    for (final c in _schoolChallenges.values) {
      c.api.close();
    }
    _schoolChallenges.clear();
    _qrPreviews.clear();
    _qrLoginSessions.clear();
    _proxy.close(force: true);
    if (manageExternalApiLifecycle) {
      api.close();
    }
  }

  bool _constantEquals(String a, String b) {
    if (a.length != b.length) return false;
    var difference = 0;
    for (var i = 0; i < a.length; i++) {
      difference |= a.codeUnitAt(i) ^ b.codeUnitAt(i);
    }
    return difference == 0;
  }

  String? _device(HttpRequest request) {
    final authorization = request.headers.value(
      HttpHeaders.authorizationHeader,
    );
    final token = authorization?.startsWith('Bearer ') == true
        ? authorization!.substring(7)
        : request.headers.value('Token');
    if (token == null || token.length > 128) return null;
    final key = digest(token);
    if (_devices.contains(key)) return key;
    final until = _invites.remove(key);
    if (until == null || !until.isAfter(DateTime.now())) return null;
    _devices.add(key);
    unawaited(_saveDevices().catchError((Object _) {}));
    return key;
  }

  /// 中继主机本机（`hfut_relay pair-code`）用管理密钥申请邀请，无需已配对设备
  Future<void> _adminInvite(HttpRequest request, HttpResponse response) async {
    final now = DateTime.now();
    _ownerFailures.removeWhere(
      (t) => now.difference(t) > const Duration(minutes: 10),
    );
    if (_ownerFailures.length >= 5) {
      throw const _Fault(429, '管理密钥错误次数过多，请 10 分钟后再试');
    }
    final provided = request.headers.value('X-Relay-Owner-Key') ?? '';
    if (provided.length > 256 ||
        !_constantEquals(digest(provided), _ownerHash)) {
      _ownerFailures.add(now);
      throw const _Fault(403, '中继管理密钥错误');
    }
    return _invite(response);
  }

  Future<void> _invite(HttpResponse response) async {
    final now = DateTime.now();
    _inviteLog.removeWhere(
      (t) => now.difference(t) > const Duration(minutes: 10),
    );
    if (_inviteLog.length >= 10) throw const _Fault(429, '生成配对码过于频繁，请稍后再试');
    final token = issueInviteToken();
    _inviteLog.add(now);
    await _send(response, {
      'token': token,
      'expiresAt': _invites[digest(token)]!.toUtc().toIso8601String(),
      if (origin.scheme == 'https') 'relayUrl': origin.origin,
      if (gatewayKey.isNotEmpty) 'gatewayKey': gatewayKey,
    });
  }

  Future<Map<String, dynamic>> _body(
    HttpRequest request, {
    int maxBytes = 24000,
  }) async {
    final buffer = <int>[];
    await for (final chunk in request.timeout(const Duration(seconds: 5))) {
      buffer.addAll(chunk);
      if (buffer.length > maxBytes) throw const _Fault(413, '请求内容过长');
    }
    if (buffer.isEmpty) return {};
    final value = jsonDecode(utf8.decode(buffer));
    if (value is! Map) throw const _Fault(400, '需要 JSON 对象');
    return jsonMap(value);
  }

  Future<void> _send(
    HttpResponse response,
    Object? data, {
    int status = 200,
  }) async {
    response.statusCode = status;
    response.headers.contentType = ContentType.json;
    response.write(
      jsonEncode(
        status < 400
            ? {'success': true, 'data': data}
            : {'success': false, 'code': status, 'message': data},
      ),
    );
    await response.close();
  }

  Future<void> _handle(HttpRequest request) async {
    final response = request.response;
    response.headers.set(HttpHeaders.cacheControlHeader, 'no-store');
    response.headers.set('Referrer-Policy', 'no-referrer');
    response.headers.set('X-Content-Type-Options', 'nosniff');
    final path = request.uri.path;
    final parts = request.uri.pathSegments;
    final readable = request.method == 'GET' || request.method == 'HEAD';
    try {
      final isPairPage = parts.length == 2 && parts.first == 'pair';
      if (accessKey.isNotEmpty && !isPairPage) {
        final provided = request.headers.value('X-Relay-Access-Key') ?? '';
        if (!_constantEquals(provided, accessKey)) {
          throw const _Fault(403, '中继入口访问密钥无效');
        }
      }
      if (path == '/healthz' && request.method == 'GET') {
        return await _send(response, {'relay': true, 'version': 1});
      }
      if (path == '/v1/pair' && request.method == 'POST') {
        return await _newPair(request, response);
      }
      if (parts.length == 2 &&
          parts.first == 'pair' &&
          request.method == 'GET') {
        return await _pairPage(response, parts[1]);
      }
      if (parts.length == 3 &&
          parts.first == 'v1' &&
          parts[1] == 'pair' &&
          request.method == 'POST') {
        return await _claim(response, parts[2], await _body(request));
      }
      if (parts.length == 2 &&
          parts.first == 'pair' &&
          request.method == 'POST') {
        if (request.headers.contentType?.mimeType !=
            'application/x-www-form-urlencoded') {
          throw const _Fault(400, '配对表单格式无效');
        }
        final body = <int>[];
        await for (final chunk in request.timeout(const Duration(seconds: 5))) {
          body.addAll(chunk);
          if (body.length > 2048) throw const _Fault(413, '配对表单过长');
        }
        return await _approve(
          response,
          parts[1],
          Uri.splitQueryString(utf8.decode(body)),
        );
      }
      if (parts.length == 3 && readable && parts.first == 'media') {
        return await _serveMedia(request, parts[1], parts[2]);
      }
      if (path == '/v1/admin/invite' && request.method == 'POST') {
        return await _adminInvite(request, response);
      }
      final owner = _device(request);
      if (owner == null) throw const _Fault(401, '请先通过中继二维码配对');
      if (path == '/v1/invite' && request.method == 'POST') {
        return await _invite(response);
      }
      if (path == '/v1/school' && request.method == 'GET') {
        return await _send(
          response,
          school.publicStatus(loggedIn: api.authenticated),
        );
      }
      if (path == '/v1/school/login' && request.method == 'POST') {
        return await _schoolLogin(response, await _body(request));
      }
      if (path == '/v1/school/password' && request.method == 'DELETE') {
        school.forgetPassword();
        await school.save();
        return await _send(
          response,
          school.publicStatus(loggedIn: api.authenticated),
        );
      }
      if (path == '/v1/device' && request.method == 'DELETE') {
        _devices.remove(owner);
        await _saveDevices();
        return await _send(response, {'revoked': true});
      }
      if (path == '/v1/jobs' && request.method == 'GET') {
        return await _send(response, {'list': jobs.list(owner)});
      }
      if (path == '/v1/jobs' && request.method == 'POST') {
        return await _send(
          response,
          await _enqueue(owner, await _body(request)),
          status: 202,
        );
      }
      if (parts.length >= 3 && parts[0] == 'v1' && parts[1] == 'jobs') {
        final id = parts[2];
        final job = jobs.get(id, owner);
        if (job == null) throw const _Fault(404, '任务不存在');
        if (parts.length == 3 && request.method == 'GET') {
          return await _send(response, job);
        }
        if (parts.length == 3 && request.method == 'DELETE') {
          await jobs.cancel(id, owner);
          return await _send(response, jobs.get(id, owner));
        }
        if (parts.length == 4 && readable) {
          return await _artifact(request, job, parts[3]);
        }
      }
      if (parts.length >= 3 && parts[0] == 'v1' && parts[1] == 'helper') {
        return await _send(response, await _helper(request, parts));
      }
      if (parts.length >= 2 &&
          parts[0] == 'v1' &&
          parts[1] == 'notifications') {
        return await _send(
          response,
          await _notifications(request, parts, owner),
        );
      }
      if (parts.length == 3 && parts[0] == 'v1' && parts[1] == 'autosign') {
        return await _send(response, await _autosign(request, parts[2]));
      }
      if (parts.length == 4 &&
          parts[0] == 'v1' &&
          parts[1] == 'agent' &&
          parts[2] == 'run' &&
          parts[3] == 'stream' &&
          request.method == 'POST') {
        return await _agentRunStream(request, response);
      }
      if (parts.length >= 3 && parts[0] == 'v1' && parts[1] == 'agent') {
        return await _send(response, await _agent(request, parts));
      }
      if (request.method == 'POST' && path.startsWith('/api/')) {
        final body = await _body(request);
        return await _send(response, await _classroom(path, body, owner));
      }
      throw const _Fault(404, '此中继接口不存在');
    } on _Fault catch (e) {
      await _error(response, e.status, e.message);
    } on FormatException {
      await _error(response, 400, '请求格式错误');
    } on TimeoutException {
      await _error(response, 408, '请求超时');
    } on ApiException catch (e) {
      if (e.needsLogin) {
        // 下次请求重新走 _loadCourses，触发自动续登
        await api.logout();
        _freshUntil = DateTime.fromMillisecondsSinceEpoch(0);
      }
      await _error(
        response,
        503,
        e.needsLogin
            ? '中继端学校会话已过期，请在客户端「快速配置」里重新登录学校账号'
            : '校园课堂服务暂不可用，请检查中继端校园账号与网络',
      );
    } catch (e) {
      // 记录类型和简短说明（不含请求体），便于排查 503
      final text = '$e'.replaceAll(RegExp(r'\s+'), ' ');
      stderr.writeln(
        'relay ${request.method} $path failed: ${e.runtimeType}: '
        '${text.length > 200 ? text.substring(0, 200) : text}',
      );
      await _error(response, 503, '中继暂时无法完成此请求');
    }
  }

  Future<void> _error(HttpResponse response, int code, String message) async {
    try {
      await _send(response, message, status: code);
    } catch (_) {
      // The client can disconnect after response headers were sent.
    }
  }

  Future<void> _saveDevices() {
    final snapshot = {'ownerHash': _ownerHash, 'devices': _devices.toList()};
    final write = _deviceWrites.then(
      (_) => store.write('relay-devices.json', snapshot),
    );
    _deviceWrites = write.catchError((Object _) {});
    return write;
  }

  Future<void> _newPair(HttpRequest request, HttpResponse response) async {
    final now = DateTime.now();
    if (now.difference(_pairWindow) >= const Duration(minutes: 1)) {
      _pairWindow = now;
      _pairRequests = 0;
    }
    if (++_pairRequests > 20) throw const _Fault(429, '配对请求过多');
    _pairs.removeWhere((_, pair) => !pair.until.isAfter(now));
    if (_pairs.length >= 64) throw const _Fault(429, '配对请求过多');
    final id = nonce(), verifier = nonce() + nonce();
    _pairs[id] = _Pair(digest(verifier), now.add(const Duration(minutes: 3)));
    var effectiveOrigin = origin;
    final clientOriginRaw =
        request.headers.value('X-Relay-Client-Origin')?.trim() ?? '';
    if (clientOriginRaw.isNotEmpty) {
      final parsed = Uri.tryParse(clientOriginRaw);
      final isLoopback =
          parsed != null &&
          parsed.scheme == 'http' &&
          (parsed.host == '127.0.0.1' ||
              parsed.host == 'localhost' ||
              parsed.host == '::1') &&
          parsed.hasPort &&
          parsed.userInfo.isEmpty &&
          !parsed.hasQuery &&
          !parsed.hasFragment;
      if (isLoopback || (parsed != null && parsed.origin == origin.origin)) {
        effectiveOrigin = parsed;
      }
    }
    await _send(response, {
      'id': id,
      'verifier': verifier,
      'approvalUrl': effectiveOrigin.resolve('/pair/$id').toString(),
      'expiresIn': 180,
    });
  }

  _Pair _pair(String id) {
    final pair = _pairs[id];
    if (pair == null || !pair.until.isAfter(DateTime.now())) {
      throw const _Fault(404, '配对已经过期，请返回客户端重新生成二维码');
    }
    return pair;
  }

  Future<void> _pairPage(HttpResponse response, String id) async {
    _pair(id);
    response.headers.contentType = ContentType.html;
    response.headers.set(
      'Content-Security-Policy',
      "default-src 'none'; form-action 'self'; frame-ancestors 'none'",
    );
    response.write('''<!doctype html><html lang="zh-CN"><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>工大课堂直播姬设备配对</title><main>
<h1>批准中继设备</h1><p>核对客户端显示的配对编号 <strong>${id.substring(0, 6)}</strong>。</p>
<form method="post"><label>中继管理密钥 <input name="key" type="password" required maxlength="256"></label>
<button type="submit">批准</button></form></main></html>''');
    await response.close();
  }

  Future<void> _approve(
    HttpResponse response,
    String id,
    Map<String, String> values,
  ) async {
    final pair = _pair(id);
    if (++pair.attempts > 5) throw const _Fault(429, '配对尝试次数过多');
    if (!_constantEquals(digest(values['key'] ?? ''), _ownerHash)) {
      throw const _Fault(403, '中继管理密钥错误');
    }
    pair.approved = true;
    response.headers.contentType = ContentType.text;
    response.write('已批准。请返回工大课堂直播姬。');
    await response.close();
  }

  Future<void> _claim(
    HttpResponse response,
    String id,
    Map<String, dynamic> body,
  ) async {
    final pair = _pair(id);
    if (!_constantEquals(digest('${body['verifier'] ?? ''}'), pair.verifier)) {
      throw const _Fault(403, '配对凭证错误');
    }
    if (!pair.approved) return await _send(response, {'pending': true});
    if (_devices.length >= 32) throw const _Fault(409, '已达配对设备上限');
    _pairs.remove(id);
    final token = nonce() + nonce();
    final hash = digest(token);
    _devices.add(hash);
    try {
      await _saveDevices();
    } catch (_) {
      _devices.remove(hash);
      rethrow;
    }
    await _send(response, {'token': token});
  }

  Future<void> _refresh() async {
    if (_freshUntil.isAfter(DateTime.now())) return;
    return _refreshing ??= _loadCourses().whenComplete(
      () => _refreshing = null,
    );
  }

  Future<void> _loadCourses() async {
    if (!api.authenticated) {
      var token = school.sessionToken;
      if (token.isEmpty) token = await readSecret('session_token');
      var restored = false;
      if (token.isNotEmpty) {
        try {
          await api.restoreToken(token);
          restored = true;
        } on ApiException catch (e) {
          if (!e.needsLogin) rethrow;
        }
      }
      if (!restored && !await _autoRelogin()) {
        throw ApiException(
          token.isEmpty ? '中继端尚未登录学校账号' : '中继端学校会话已过期',
          needsLogin: true,
        );
      }
    }
    try {
      await _storeCourses();
    } on ApiException catch (e) {
      if (!e.needsLogin) rethrow;
      await api.logout();
      if (await _autoRelogin()) {
        await _storeCourses();
        return;
      }
      _notifySystemAuthExpired(
        school.lastError.isNotEmpty ? school.lastError : e.message,
      );
      rethrow;
    }
  }

  Future<void> _storeCourses() async {
    final courses = await api.courses();
    _courses.clear();
    _courses.addEntries(courses.map((c) => MapEntry(c.id, c)));
    _freshUntil = DateTime.now().add(const Duration(seconds: 45));
  }

  /// 用保存的账号密码自动续登（不带验证码）。密码错误等情况会停用自动续登，避免学校账号被锁。
  Future<bool> _autoRelogin() {
    return _relogging ??= () async {
      try {
        if (!school.hasPassword || school.autoReloginBlocked) return false;
        if (DateTime.now().difference(_lastReloginFailure) <
            const Duration(minutes: 10)) {
          return false;
        }
        final login = _newLoginApi();
        try {
          final challenge = await login.prepareLogin();
          if (challenge.needsSms) {
            throw const ApiException('学校要求短信认证，无法自动续登');
          }
          await login.login(school.username, school.password);
          await _adoptSchoolSession(login.sessionToken);
          return true;
        } on ApiException catch (e) {
          _lastReloginFailure = DateTime.now();
          if (e.needsCaptcha) {
            school.lastError = '自动续登需要验证码，请在客户端「快速配置」重新登录学校账号';
          } else {
            school.autoReloginBlocked = true;
            school.lastError = '自动续登失败：${e.message}';
          }
          await school.save();
          _publishNotification(
            category: RelayPushCategory.system,
            title: '中继学校账号需要处理',
            body: school.lastError,
            meta: const {'needsLogin': true},
          );
          return false;
        } catch (_) {
          // 网络故障不停用自动续登，稍后重试
          _lastReloginFailure = DateTime.now();
          return false;
        } finally {
          login.close();
        }
      } finally {
        _relogging = null;
      }
    }();
  }

  Future<void> _adoptSchoolSession(String token) async {
    await api.restoreToken(token);
    school
      ..sessionToken = token
      ..lastLoginAt = DateTime.now()
      ..lastError = '';
    await school.save();
    _freshUntil = DateTime.fromMillisecondsSinceEpoch(0);
  }

  /// 已配对设备提交学校账号：先不带验证码尝试，需要时返回验证码图片
  Future<void> _schoolLogin(
    HttpResponse response,
    Map<String, dynamic> body,
  ) async {
    final now = DateTime.now();
    _schoolLoginLog.removeWhere(
      (t) => now.difference(t) > const Duration(minutes: 10),
    );
    if (_schoolLoginLog.length >= 10) {
      throw const _Fault(429, '登录尝试过于频繁，请 10 分钟后再试，以免学校账号被锁定');
    }
    _schoolLoginLog.add(now);
    final username = '${body['username'] ?? ''}'.trim();
    final password = '${body['password'] ?? ''}';
    final captcha = '${body['captcha'] ?? ''}'.trim();
    final challengeId = '${body['challengeId'] ?? ''}';
    final remember = body['remember'] != false;
    if (username.isEmpty ||
        password.isEmpty ||
        username.length > 64 ||
        password.length > 128) {
      throw const _Fault(400, '请填写学号和密码');
    }
    HfutApi login;
    if (challengeId.isNotEmpty) {
      final pending = _schoolChallenges.remove(challengeId);
      if (pending == null || !pending.until.isAfter(now)) {
        pending?.api.close();
        throw const _Fault(410, '验证码已过期，请重新提交');
      }
      login = pending.api;
    } else {
      login = _newLoginApi();
      final challenge = await login.prepareLogin();
      if (challenge.needsSms) {
        login.close();
        throw const _Fault(400, '该账号需要短信认证，请先在学校网页完成认证');
      }
    }
    var keep = false;
    try {
      try {
        await login.login(username, password, captcha: captcha);
      } on ApiException catch (e) {
        if (!e.needsCaptcha) throw _Fault(400, e.message);
        final challenge = await login.prepareLogin();
        final image = challenge.image ?? await login.captchaImage();
        final id = nonce();
        _schoolChallenges[id] = _SchoolChallenge(
          login,
          DateTime.now().add(const Duration(minutes: 5)),
        );
        keep = true;
        return await _send(response, {
          'needsCaptcha': true,
          'challengeId': id,
          'image': base64Encode(image),
          if (captcha.isNotEmpty) 'message': e.message,
        });
      }
      school.setCredentials(username, password, remember: remember);
      await _adoptSchoolSession(login.sessionToken);
      _lastReloginFailure = DateTime.fromMillisecondsSinceEpoch(0);
      _publishNotification(
        category: RelayPushCategory.system,
        title: '中继学校账号已更新',
        body: remember ? '已保存账号，会话过期时自动续登' : '已登录，未保存密码',
      );
      await _send(response, school.publicStatus(loggedIn: true));
    } finally {
      if (!keep) login.close();
    }
  }

  Map<String, dynamic> _publicCourse(Course c) => {
    for (final key in [
      'id',
      'name',
      'courseName',
      'teacherName',
      'classroomName',
      'organizationName',
      'startTime',
      'endTime',
      'status',
      'statusName',
      'resourceId',
      'scheduleId',
      'isAllowDownload',
      '_resourceId',
      '_recordingResource',
    ])
      if (c.raw.containsKey(key)) key: c.raw[key],
  };

  Map<String, dynamic> _page(List<dynamic> rows, Map<String, dynamic> body) {
    final page = number(body['pageNo'], 1).clamp(1, 500);
    final limit = number(body['pageSize'], 120).clamp(1, 120);
    return {
      'count': rows.length,
      'list': rows.skip((page - 1) * limit).take(limit).toList(),
    };
  }

  Future<Map<String, dynamic>> _classroom(
    String path,
    Map<String, dynamic> body,
    String owner,
  ) async {
    switch (path) {
      case '/api/login':
      case '/api/login/info':
        return {'userName': 'Linux 中继'};
      case '/api/c/live/list':
        await _refresh();
        return _page(_courses.values.map(_publicCourse).toList(), body);
      case '/api/c/live/course/list':
        await _refresh();
        final catalog = await api.academicCourses();
        _catalog.addEntries(catalog.map((c) => MapEntry(c.id, c)));
        return _page(
          catalog
              .map(
                (c) => {
                  'id': c.id,
                  'name': c.name,
                  'teacherName': c.teacher,
                  'termName': c.term,
                  'organizationName': c.organization,
                  'isAllowDownload': c.raw['isAllowDownload'],
                },
              )
              .toList(),
          body,
        );
      case '/api/c/resource/list':
        final academic = _catalog[body['originId']];
        if (academic == null) throw const _Fault(404, '未找到教务课，请先同步课程');
        final recordings = await api.academicRecordings(academic);
        _recordings.addEntries(recordings.map((c) => MapEntry(c.id, c)));
        return _page(
          recordings
              .map((c) => {..._publicCourse(c), 'id': c.raw['_resourceId']})
              .toList(),
          body,
        );
      case '/api/c/live/detail':
      case '/api/c/resource/detail':
        final id = body['id'];
        if (id is! String || id.length > 200) {
          throw const _Fault(400, '课次 ID 无效');
        }
        final lookup = path.endsWith('resource/detail') ? 'recording:$id' : id;
        final detail = await _detail(
          lookup,
          body['code'] is String ? body['code'] : null,
        );
        return {
          ..._publicCourse(detail.course),
          'itemList': [
            for (final source in detail.streams)
              if (media.sourceUrl(source) != null)
                {
                  'id': source.id,
                  'name': source.name,
                  'stream': source.quality,
                  'playUrl': _grant(owner, lookup, source, true),
                },
          ],
          'fileList': [
            for (final source in detail.recordings)
              if (media.sourceUrl(source)?.startsWith('http') == true)
                {
                  'id': source.id,
                  'name': source.name,
                  'playUrl': _grant(owner, lookup, source, false),
                },
          ],
          'resource': {},
        };
      default:
        throw const _Fault(404, '此校园平台操作未开放');
    }
  }

  Future<CourseDetail> _detail(String id, String? code) async {
    await _refresh();
    final course = _courses[id] ?? _recordings[id];
    if (course == null) throw const _Fault(404, '课次不在该账号可访问的列表');
    final detail = await api.detail(course, accessCode: code);
    return detail;
  }

  String _grant(String owner, String course, MediaSource source, bool live) {
    final now = DateTime.now();
    _grants.removeWhere((_, value) => !value.until.isAfter(now));
    if (_grants.length >= 512) throw const _Fault(429, '播放会话过多');
    final id = nonce();
    _grants[id] = _Grant(
      owner,
      digest('$course\n${source.id}\n${source.url}').substring(0, 32),
      source,
      now.add(live ? const Duration(hours: 4) : const Duration(hours: 8)),
      live,
    );
    return '/media/$id/${live ? 'index.m3u8' : 'replay.mp4'}';
  }

  Future<void> _serveMedia(HttpRequest request, String id, String file) async {
    final grant = _grants[id];
    if (grant == null ||
        !_devices.contains(grant.owner) ||
        !grant.until.isAfter(DateTime.now())) {
      throw const _Fault(401, '播放授权已失效，请重新打开课堂');
    }
    if (grant.live) {
      final asset = await media.asset(grant.stream, grant.source, file);
      if (asset == null) throw const _Fault(503, '等待校园直播信号');
      return await serveRelayFile(
        request,
        asset,
        file.endsWith('.m3u8')
            ? ContentType('application', 'vnd.apple.mpegurl')
            : ContentType('video', 'mp2t'),
      );
    }
    if (file == 'audio.mp3') {
      return await _serveAudioStream(request, grant);
    }
    if (file != 'replay.mp4') throw const _Fault(404, '录像文件不存在');
    final url = media.sourceUrl(grant.source);
    if (url == null || !url.startsWith('http')) {
      throw const _Fault(404, '录像地址不可用');
    }
    final upstream = await _proxy.request<ResponseBody>(
      url,
      options: Options(
        method: request.method,
        responseType: ResponseType.stream,
        headers: {
          ...api.mediaHeaders(url),
          if (request.headers.value(HttpHeaders.rangeHeader) case final range?)
            'Range': range,
        },
        validateStatus: (code) => code == 200 || code == 206 || code == 416,
      ),
    );
    final response = request.response;
    response.statusCode = upstream.statusCode!;
    for (final header in [
      'accept-ranges',
      'content-range',
      'content-length',
      'content-type',
    ]) {
      final value = upstream.headers.value(header);
      if (value != null) response.headers.set(header, value);
    }
    final bytes = upstream.data?.stream;
    if (bytes != null && request.method != 'HEAD') {
      await response.addStream(bytes);
    }
    await response.close();
  }

  Future<void> _serveAudioStream(HttpRequest request, _Grant grant) async {
    final url = media.sourceUrl(grant.source);
    if (url == null || !url.startsWith('http')) {
      throw const _Fault(404, '录像地址不可用');
    }
    final rawTarget = int.tryParse(
      request.uri.queryParameters['targetMb'] ?? '',
    );
    final targetMb = rawTarget != null
        ? rawTarget.clamp(1, 2000)
        : api.settings.audioTargetMb;

    final cancel = Cancellation();
    final upstreamHeaders = api.mediaHeaders(url);
    final Map<String, dynamic> info;
    try {
      info = await ProcessTools(
        api.settings,
      ).probe(url, cancel, headers: upstreamHeaders);
    } on ApiToolException catch (e) {
      throw _Fault(502, e.message);
    }
    if (info['hasAudio'] != true) {
      throw const _Fault(422, '这个画面没有音轨，请选择老师／PGM等有声音的通道。');
    }

    final duration = (info['duration'] as num? ?? 0).toDouble();
    final bitrate = ProcessTools.targetBitrate(duration, targetMb);
    final estimatedBytes = duration > 0
        ? (duration * bitrate * 1000 / 8).round()
        : 0;

    final response = request.response;
    void writeHeaders() {
      response.statusCode = HttpStatus.ok;
      response.bufferOutput = false;
      response.headers.contentType = ContentType('audio', 'mpeg');
      response.headers.set(HttpHeaders.cacheControlHeader, 'no-store');
      response.headers.set('X-Accel-Buffering', 'no');
      if (duration > 0) {
        response.headers.set('X-Audio-Duration', duration.toStringAsFixed(2));
      }
      if (estimatedBytes > 0) {
        response.headers.set('X-Estimated-Bytes', '$estimatedBytes');
      }
    }

    if (request.method == 'HEAD') {
      writeHeaders();
      await response.close();
      return;
    }

    final executable = await ProcessTools.executable(
      api.settings.ffmpegPath,
      'ffmpeg',
    );
    final args = [
      '-hide_banner',
      '-nostdin',
      '-loglevel',
      'error',
      '-protocol_whitelist',
      'http,https,tcp,tls,crypto',
      if (upstreamHeaders.isNotEmpty) ...[
        '-headers',
        upstreamHeaders.entries.map((e) => '${e.key}: ${e.value}\r\n').join(),
      ],
      '-rw_timeout',
      '15000000',
      '-i',
      url,
      '-vn',
      '-map',
      '0:a:0',
      '-ac',
      '1',
      '-ar',
      '44100',
      '-c:a',
      'libmp3lame',
      '-b:a',
      '${bitrate}k',
      '-f',
      'mp3',
      'pipe:1',
    ];

    final Process process;
    try {
      process = await Process.start(executable, args);
    } on ProcessException {
      throw const _Fault(500, '中继服务端缺少 ffmpeg，无法抽取纯音频流');
    }

    writeHeaders();
    final stderrDrain = process.stderr.drain<void>();
    var finished = false;
    unawaited(
      response.done.catchError((_) {}).whenComplete(() {
        if (!finished) process.kill();
      }),
    );

    try {
      await response.addStream(process.stdout);
      final code = await process.exitCode;
      await stderrDrain;
      finished = true;
      if (code == 0) {
        await response.close();
      } else {
        try {
          final sock = await response.detachSocket(writeHeaders: false);
          sock.destroy();
        } catch (_) {
          await response.close();
        }
      }
    } catch (_) {
      finished = true;
      process.kill();
      try {
        await response.close();
      } catch (_) {}
    } finally {
      finished = true;
      process.kill();
    }
  }

  Future<Map<String, dynamic>> _helper(
    HttpRequest request,
    List<String> parts,
  ) async {
    final method = request.method;
    if (parts.length == 3 && parts[2] == 'accounts' && method == 'GET') {
      final accounts = await helperStore.loadAccounts();
      final activeCx = await helperStore.activeAccount(HelperPlatform.chaoxing);
      final activeRc = await helperStore.activeAccount(
        HelperPlatform.rainClassroom,
      );
      return {
        'accounts': accounts.map(_publicAccount).toList(),
        'active': {'chaoxing': activeCx?.uid, 'rainClassroom': activeRc?.uid},
      };
    }
    if (parts.length == 4 &&
        parts[2] == 'accounts' &&
        parts[3] == 'import' &&
        method == 'POST') {
      return _importHelperAccounts(await _body(request, maxBytes: 512 * 1024));
    }
    if (parts.length == 4 && parts[2] == 'accounts' && method == 'DELETE') {
      final uid = Uri.decodeComponent(parts[3]);
      if (uid.isEmpty || uid.length > 128) {
        throw const _Fault(400, '账号 UID 无效');
      }
      final platformParam = request.uri.queryParameters['platform'];
      HelperPlatform? platform;
      if (platformParam != null && platformParam.isNotEmpty) {
        platform = _parseHelperPlatform(platformParam);
      }
      await helperStore.removeAccount(uid, platform: platform);
      unawaited(autoSign.notifyAccountsChanged());
      return {'deleted': true, 'uid': uid};
    }
    if (parts.length == 4 &&
        parts[2] == 'qr-login' &&
        parts[3] == 'start' &&
        method == 'POST') {
      final body = await _body(request);
      final platform = _parseHelperPlatform(body['platform']?.toString());
      final loginId = nonce();
      final expiresAt = DateTime.now().add(const Duration(seconds: 180));
      if (platform == HelperPlatform.chaoxing) {
        final session = await chaoxing.startQrLogin();
        _qrLoginSessions[loginId] = _QrLoginSession(
          platform,
          session.sessionId,
          expiresAt,
        );
        return {
          'loginId': loginId,
          'platform': platform.name,
          'qrBase64': base64Encode(session.pngBytes),
          'expiresIn': 180,
        };
      }
      final server = RainServer.fromString(body['server']?.toString());
      final session = await rain.startQrLogin(server: server);
      _qrLoginSessions[loginId] = _QrLoginSession(
        platform,
        session.sessionId,
        expiresAt,
      );
      String? qrBase64;
      String? qrImageUrl;
      final img = session.qrImage.trim();
      if (img.startsWith('data:image/') && img.contains('base64,')) {
        qrBase64 = img.split('base64,').last;
      } else if (img.startsWith('http://') || img.startsWith('https://')) {
        qrImageUrl = img;
        try {
          final resp = await _proxy.get<List<int>>(
            img,
            options: Options(responseType: ResponseType.bytes),
          );
          if (resp.data != null && resp.data!.isNotEmpty) {
            qrBase64 = base64Encode(resp.data!);
          }
        } catch (_) {
          // 下载二维码图片失败时保留原始 URL 透传给客户端展示
        }
      } else if (img.isNotEmpty) {
        qrBase64 = img;
      }
      return {
        'loginId': loginId,
        'platform': platform.name,
        'server': server.name,
        if (qrBase64 != null) 'qrBase64': qrBase64,
        if (qrImageUrl != null) 'qrImageUrl': qrImageUrl,
        if (session.qrContent.isNotEmpty) 'qrContent': session.qrContent,
        'expiresIn': 180,
      };
    }
    if (parts.length == 4 && parts[2] == 'qr-login' && method == 'GET') {
      final loginId = parts[3];
      final entry = _qrLoginSessions[loginId];
      if (entry == null || !entry.until.isAfter(DateTime.now())) {
        _qrLoginSessions.remove(loginId);
        return {'status': 'expired', 'message': '登录二维码已过期'};
      }
      if (entry.platform == HelperPlatform.chaoxing) {
        final res = await chaoxing.pollQrLogin(entry.sessionId);
        final status = switch (res.status) {
          CxQrAuthStatus.pending || CxQrAuthStatus.scanned => 'pending',
          CxQrAuthStatus.confirmed => 'succeeded',
          CxQrAuthStatus.expired => 'expired',
          CxQrAuthStatus.failed => 'failed',
        };
        if (status != 'pending') _qrLoginSessions.remove(loginId);
        if (status == 'succeeded') {
          unawaited(autoSign.notifyAccountsChanged());
        }
        return {
          'status': status,
          'message': res.message,
          if (res.status == CxQrAuthStatus.scanned) 'scanned': true,
          if (res.account != null) 'account': _publicAccount(res.account!),
        };
      }
      final res = await rain.pollQrLogin(entry.sessionId);
      final status = switch (res.status) {
        RcQrAuthStatus.pending => 'pending',
        RcQrAuthStatus.confirmed => 'succeeded',
        RcQrAuthStatus.expired => 'expired',
        RcQrAuthStatus.failed => 'failed',
      };
      if (status != 'pending') _qrLoginSessions.remove(loginId);
      if (status == 'succeeded') {
        unawaited(autoSign.notifyAccountsChanged());
      }
      return {
        'status': status,
        'message': res.message,
        if (res.account != null) 'account': _publicAccount(res.account!),
      };
    }
    if (parts.length == 3 && parts[2] == 'courses' && method == 'GET') {
      final courses = <Map<String, dynamic>>[];
      final errors = <Map<String, dynamic>>[];
      final cx = await helperStore.activeAccount(HelperPlatform.chaoxing);
      if (cx != null) {
        try {
          final list = await chaoxing.courses(cx);
          courses.addAll(list.map((c) => c.toJson()));
        } catch (e) {
          errors.add({'platform': 'chaoxing', 'message': '$e'});
        }
      }
      final rc = await helperStore.activeAccount(HelperPlatform.rainClassroom);
      if (rc != null) {
        try {
          final list = await rain.courses(rc);
          courses.addAll(list.map((c) => c.toJson()));
        } catch (e) {
          errors.add({'platform': 'rainClassroom', 'message': '$e'});
        }
      }
      return {'courses': courses, if (errors.isNotEmpty) 'errors': errors};
    }
    if (parts.length == 4 &&
        parts[2] == 'sign' &&
        parts[3] == 'qr' &&
        method == 'POST') {
      final body = await _body(request);
      final qrText = body['qrText'];
      if (qrText is! String || qrText.trim().isEmpty || qrText.length > 2048) {
        throw const _Fault(400, '请提供有效的签到二维码内容');
      }
      try {
        final result = await qrDispatcher.signFromText(
          qrText,
          allAccounts: body['allAccounts'] == true,
        );
        return result.toJson();
      } on ArgumentError catch (e) {
        throw _Fault(400, e.message?.toString() ?? '不支持的签到二维码');
      }
    }
    throw const _Fault(404, '此课程助手接口不存在');
  }

  /// 一键配置：导入客户端已登录的课程助手账号与双槽（web / app）Cookie，
  /// 使中继端全天候自动签到引擎无需重新扫码即可接管。
  Future<Map<String, dynamic>> _importHelperAccounts(
    Map<String, dynamic> body,
  ) async {
    final rows = body['accounts'];
    if (rows is! List || rows.isEmpty || rows.length > 20) {
      throw const _Fault(400, '需要提供 1~20 个待同步账号');
    }
    final imported = <Map<String, dynamic>>[];
    for (final row in rows) {
      if (row is! Map) throw const _Fault(400, '账号格式错误');
      final rawAccount = row['account'];
      if (rawAccount is! Map) throw const _Fault(400, '账号格式错误');
      final HelperAccount account;
      try {
        account = HelperAccount.fromJson(Map<String, dynamic>.from(rawAccount));
      } catch (_) {
        throw const _Fault(400, '账号格式错误');
      }
      if (account.uid.isEmpty || account.uid.length > 128) {
        throw const _Fault(400, '账号 UID 无效');
      }
      final uri = Uri.tryParse('${row['uri'] ?? ''}');
      final host = uri?.host.toLowerCase() ?? '';
      final allowedHost = account.platform == HelperPlatform.chaoxing
          ? host == 'chaoxing.com' || host.endsWith('.chaoxing.com')
          : host == 'yuketang.cn' || host.endsWith('.yuketang.cn');
      if (uri == null || uri.scheme != 'https' || !allowedHost) {
        throw const _Fault(400, 'Cookie 目标域名与课程平台不匹配');
      }
      await helperStore.saveAccount(account, setActive: row['active'] == true);
      final cookies = row['cookies'];
      var cookieCount = 0;
      if (cookies is Map) {
        for (final slot in CookieSlot.values) {
          final list = _parseImportedCookies(cookies[slot.name]);
          if (list.isEmpty) continue;
          if (slot == CookieSlot.app &&
              account.platform != HelperPlatform.rainClassroom) {
            continue;
          }
          await helperStore.saveCookies(
            account.uid,
            uri,
            list,
            platform: account.platform,
            server: account.server,
            slot: slot,
          );
          cookieCount += list.length;
        }
      }
      imported.add({..._publicAccount(account), 'cookies': cookieCount});
    }
    unawaited(autoSign.notifyAccountsChanged());
    return {'imported': imported.length, 'accounts': imported};
  }

  List<Cookie> _parseImportedCookies(Object? raw) {
    if (raw is! List) return const [];
    if (raw.length > 200) throw const _Fault(400, 'Cookie 数量过多');
    final result = <Cookie>[];
    for (final item in raw.whereType<Map>()) {
      final name = '${item['name'] ?? ''}'.trim();
      final value = '${item['value'] ?? ''}';
      if (name.isEmpty || name.length > 256 || value.length > 8192) continue;
      try {
        final cookie = Cookie(name, value)
          ..path = '${item['path'] ?? '/'}'
          ..secure = item['secure'] == true
          ..httpOnly = item['httpOnly'] == true;
        final domain = '${item['domain'] ?? ''}'.trim();
        if (domain.isNotEmpty) cookie.domain = domain;
        final expires = DateTime.tryParse('${item['expires'] ?? ''}');
        if (expires != null) cookie.expires = expires;
        result.add(cookie);
      } catch (_) {
        // 跳过名称或值不符合 RFC 6265 的 Cookie
      }
    }
    return result;
  }

  HelperPlatform _parseHelperPlatform(String? value) {
    final normalized = (value ?? '').trim().toLowerCase();
    return switch (normalized) {
      'chaoxing' => HelperPlatform.chaoxing,
      'rainclassroom' ||
      'rain_classroom' ||
      'rain' ||
      'yuketang' => HelperPlatform.rainClassroom,
      _ => throw const _Fault(400, '不支持的课程平台，仅支持 chaoxing 或 rainClassroom'),
    };
  }

  Map<String, dynamic> _publicAccount(HelperAccount account) => {
    'uid': account.uid,
    'name': account.name,
    'phone': _maskPhone(account.phone),
    'school': account.school,
    'avatar': account.avatar,
    'platform': account.platform.name,
    if (account.server != null) 'server': account.server!.name,
    'status': account.status,
  };

  String _maskPhone(String phone) {
    final trimmed = phone.trim();
    if (trimmed.length < 7) return trimmed;
    return '${trimmed.substring(0, 3)}****${trimmed.substring(trimmed.length - 4)}';
  }

  int _intParam(Object? value, int fallback, int min, int max, String label) {
    if (value == null) return fallback;
    if (value is! int || value < min || value > max) {
      throw _Fault(400, '$label 必须在 $min..$max 之间');
    }
    return value;
  }

  Future<Map<String, dynamic>> _enqueue(
    String owner,
    Map<String, dynamic> input,
  ) async {
    final kind = input['kind'];
    final requestId = input['requestId'];
    const supportedKinds = [
      'video',
      'audio',
      'transcript',
      'scan',
      'answer',
      'auto_scan',
      'auto_answer',
    ];
    if (!supportedKinds.contains(kind) ||
        requestId is! String ||
        !RegExp(r'^[A-Za-z0-9_-]{8,100}$').hasMatch(requestId)) {
      throw const _Fault(400, '任务类型或 requestId 无效');
    }
    final notBefore = input['notBefore'];
    // 不带时区的预约时间按北京时间理解，与中继主机时区无关
    final due = notBefore is String ? parseInstant(notBefore) : null;
    if (notBefore != null &&
        (due == null ||
            due.difference(DateTime.now()) > const Duration(days: 7))) {
      throw const _Fault(400, '预约时间应在未来七天内');
    }
    if ((kind == 'answer' || kind == 'transcript' || kind == 'auto_answer') &&
        input['confirmBilling'] != true) {
      throw const _Fault(400, '请确认可能产生的模型费用');
    }

    if (kind == 'auto_answer') {
      final platform = _parseHelperPlatform(input['platform']?.toString());
      final delaySec = _intParam(input['delaySec'], 15, 0, 120, 'delaySec');
      final durationSec = _intParam(
        input['durationSec'],
        5400,
        30,
        14400,
        'durationSec',
      );
      final autoSubmit = input['autoSubmit'] == true;
      if (platform == HelperPlatform.rainClassroom) {
        final lessonId = input['lessonId'];
        if (lessonId is! String ||
            lessonId.trim().isEmpty ||
            lessonId.length > 200) {
          throw const _Fault(400, '雨课堂挂机答题需要提供有效的 lessonId');
        }
        return jobs.add(owner, {
          'kind': kind,
          'platform': platform.name,
          'lessonId': lessonId.trim(),
          'delaySec': delaySec,
          'durationSec': durationSec,
          'autoSubmit': autoSubmit,
          'requestId': requestId,
          'notBefore': due?.toUtc().toIso8601String(),
        });
      }
      final courseId = input['courseId'];
      final classId = input['classId'];
      final cpi = input['cpi'] is String ? (input['cpi'] as String).trim() : '';
      if (courseId is! String ||
          courseId.trim().isEmpty ||
          courseId.length > 200 ||
          classId is! String ||
          classId.trim().isEmpty ||
          classId.length > 200 ||
          cpi.length > 200) {
        throw const _Fault(400, '学习通挂机答题需要提供有效的 courseId 与 classId');
      }
      return jobs.add(owner, {
        'kind': kind,
        'platform': platform.name,
        'courseId': courseId.trim(),
        'classId': classId.trim(),
        'cpi': cpi,
        'delaySec': delaySec,
        'durationSec': durationSec,
        'autoSubmit': autoSubmit,
        'requestId': requestId,
        'notBefore': due?.toUtc().toIso8601String(),
      });
    }

    final course = input['courseId'], source = input['sourceId'];
    if (course is! String ||
        course.length > 200 ||
        source is! String ||
        source.length > 500) {
      throw const _Fault(400, '课次或通道参数无效');
    }
    final question = input['question'];
    if (question != null && (question is! String || question.length > 12000)) {
      throw const _Fault(400, '题目格式错误或过长');
    }
    int? intervalSec;
    int? durationSec;
    bool? autoSign;
    bool? allAccounts;
    if (kind == 'auto_scan') {
      intervalSec = _intParam(input['intervalSec'], 15, 5, 300, 'intervalSec');
      durationSec = _intParam(
        input['durationSec'],
        3600,
        30,
        14400,
        'durationSec',
      );
      autoSign = input['autoSign'] != false;
      allAccounts = input['allAccounts'] == true;
    }

    final detail = await _detail(course, null);
    final isLive = kind == 'scan' || kind == 'answer' || kind == 'auto_scan';
    final selected = (isLive ? detail.streams : detail.recordings)
        .where((entry) => entry.id == source)
        .firstOrNull;
    if (selected == null ||
        media.sourceUrl(selected) == null ||
        (isLive ? !selected.isPpt : !detail.course.allowDownload)) {
      throw const _Fault(404, '没有可用于此任务的授权通道');
    }
    return jobs.add(owner, {
      'kind': kind,
      'courseId': course,
      'sourceId': source,
      'requestId': requestId,
      'notBefore': due?.toUtc().toIso8601String(),
      'input': question,
      if (kind == 'auto_scan') ...{
        'intervalSec': intervalSec,
        'durationSec': durationSec,
        'autoSign': autoSign,
        'allAccounts': allAccounts,
      },
      if (_recordings[course] case final recording?)
        'recordingRef': jsonEncode(_publicCourse(recording)),
    });
  }

  Directory _jobDirectory(String id) =>
      Directory(store.path('relay-output/$id'));

  Future<Map<String, dynamic>> _runJob(
    Map<String, dynamic> job,
    Cancellation cancel,
  ) async {
    final id = job['id'] as String, kind = job['kind'] as String;
    if (kind == 'auto_answer') {
      return _runAutoAnswerJob(job, cancel);
    }
    final course = job['courseId'] as String;
    if (job['recordingRef'] case final String ref) {
      final recording = Course(jsonMap(jsonDecode(ref)));
      if (recording.id == course &&
          recording.raw['_recordingResource'] == true) {
        _recordings.putIfAbsent(course, () => recording);
      }
    }
    final detail = await _detail(course, null);
    final live = kind == 'scan' || kind == 'answer' || kind == 'auto_scan';
    final source = (live ? detail.streams : detail.recordings)
        .where((source) => source.id == job['sourceId'])
        .firstOrNull;
    final url = source == null ? null : media.sourceUrl(source);
    if (source == null ||
        url == null ||
        (live
            ? !source.isPpt
            : !detail.course.allowDownload || !url.startsWith('http'))) {
      throw StateError('指定通道不可用');
    }
    final directory = _jobDirectory(id);
    await directory.create(recursive: true);
    cancel.check();
    if (kind == 'auto_scan') {
      return _runAutoScanJob(job, url, directory, cancel);
    }
    if (live) {
      final frame = File(p.join(directory.path, 'ppt.png'));
      try {
        final question = (job['input'] as String?)?.trim() ?? '';
        if (kind == 'scan') {
          final elapsed = Stopwatch()..start();
          while (elapsed.elapsed < const Duration(seconds: 25)) {
            await media.frame(url, frame, cancel);
            final png = await frame.readAsBytes();
            final hit = await Isolate.run(() => decodePptCode(png));
            if (hit != null) {
              final now = DateTime.now();
              _qrPreviews.removeWhere((_, preview) => !preview.$2.isAfter(now));
              final expiresAt = now.add(const Duration(seconds: 15));
              _qrPreviews[id] = (hit.preview, expiresAt);
              _publishNotification(
                category: RelayPushCategory.qrSign,
                title: 'PPT 扫描命中二维码',
                body: '已截取课堂动态签到码，可在客户端查看或继续签到',
                owner: job['owner'] as String?,
                meta: {'jobId': id, 'courseId': course},
              );
              return {
                'found': true,
                'files': ['ppt.png'],
              };
            }
            await frame.delete();
            await cancel.delay(const Duration(seconds: 2));
          }
          throw StateError('没有识别到二维码');
        }
        if (question.isEmpty) await media.frame(url, frame, cancel);
        final agent = ClassroomAnswer();
        final cancellation = CancelToken();
        cancel.onCancel(cancellation.cancel);
        try {
          final text = await agent.generate(
            apiKey: await readSecret('dashscope_key'),
            input: question,
            png: question.isEmpty ? await frame.readAsBytes() : null,
            cancelToken: cancellation,
          );
          _publishNotification(
            category: RelayPushCategory.autoAnswer,
            title: 'AI 答题草稿已生成',
            body: _truncateText(text, 120),
            owner: job['owner'] as String?,
            meta: {'jobId': id, 'courseId': course},
          );
          return {'draft': text};
        } finally {
          agent.close();
        }
      } finally {
        if (await frame.exists()) await frame.delete();
      }
    }
    final filename = kind == 'video' ? 'classroom.mp4' : 'classroom.mp3';
    final destination = p.join(directory.path, filename);
    await ProcessTools(api.settings).convert(
      source: url,
      destination: destination,
      audio: kind != 'video',
      cancel: cancel,
      headers: api.mediaHeaders(url),
    );
    if (kind != 'transcript') {
      return {
        'files': [filename],
      };
    }
    final asr = CloudAsr(api.settings);
    try {
      final transcript = await asr.transcribe(
        destination,
        await readSecret('dashscope_key'),
        cancel,
      );
      await File(
        p.join(directory.path, 'transcript.txt'),
      ).writeAsString(transcript.timestamped);
      await File(
        p.join(directory.path, 'transcript.srt'),
      ).writeAsString(transcript.srt);
      return {
        'files': [filename, 'transcript.txt', 'transcript.srt'],
      };
    } finally {
      asr.client.close(force: true);
    }
  }

  Future<Map<String, dynamic>> _runAutoScanJob(
    Map<String, dynamic> job,
    String url,
    Directory directory,
    Cancellation cancel,
  ) async {
    final intervalSec = (job['intervalSec'] as int? ?? 15).clamp(5, 300);
    final durationSec = (job['durationSec'] as int? ?? 3600).clamp(30, 14400);
    final autoSign = job['autoSign'] != false;
    final allAccounts = job['allAccounts'] == true;
    final hits = <Map<String, dynamic>>[];
    var scans = 0;

    Map<String, dynamic> snapshot() => {
      'hits': List<Map<String, dynamic>>.from(hits),
      'scans': scans,
      'hitCount': hits.length,
      'autoSign': autoSign,
      'allAccounts': allAccounts,
    };

    job['result'] = snapshot();
    final frame = File(p.join(directory.path, 'ppt_scan.png'));
    final elapsed = Stopwatch()..start();
    final limit = Duration(seconds: durationSec);

    try {
      while (!cancel.cancelled && elapsed.elapsed < limit) {
        scans++;
        try {
          await media.frame(url, frame, cancel);
          final png = await frame.readAsBytes();
          final dispatch = await qrDispatcher.signFromPng(
            png,
            allAccounts: allAccounts,
            autoSign: autoSign,
          );
          if (dispatch.found) {
            hits.add({
              'time': DateTime.now().toUtc().toIso8601String(),
              if (dispatch.classification != null)
                'classification': dispatch.classification!.toJson(),
              if (dispatch.signResult != null)
                'signResult': dispatch.signResult!.toJson(),
            });
            final signResult = dispatch.signResult;
            final title = signResult != null
                ? (signResult.allSuccess ? 'PPT 自动签到成功' : 'PPT 自动签到完成')
                : 'PPT 扫码签到命中';
            final body = signResult != null
                ? '命中 ${signResult.platform.name} 签到，成功 ${signResult.successCount}/${signResult.results.length} 个账号'
                : '检测到课堂签到二维码，请在客户端查看';
            _publishNotification(
              category: RelayPushCategory.qrSign,
              title: title,
              body: body,
              owner: job['owner'] as String?,
              meta: {
                'jobId': job['id'],
                'courseId': job['courseId'],
                'autoSign': autoSign,
                if (signResult != null) ...{
                  'platform': signResult.platform.name,
                  'successCount': signResult.successCount,
                  'totalCount': signResult.results.length,
                },
              },
            );
            if (signResult != null && !signResult.allSuccess) {
              unawaited(
                _triggerAnomalyAgent(
                  source: 'auto_scan_sign',
                  error:
                      'PPT 自动签到存在失败账号（成功 ${signResult.successCount}/${signResult.results.length}）',
                  details: {
                    'jobId': job['id'],
                    'courseId': job['courseId'],
                    'platform': signResult.platform.name,
                    'successCount': signResult.successCount,
                    'totalCount': signResult.results.length,
                  },
                ),
              );
            }
          }
        } catch (e) {
          if (cancel.cancelled) rethrow;
        } finally {
          if (await frame.exists()) await frame.delete();
        }
        job['result'] = snapshot();
        if (elapsed.elapsed >= limit) break;
        await cancel.delay(Duration(seconds: intervalSec));
      }
      return snapshot();
    } finally {
      if (await frame.exists()) await frame.delete();
    }
  }

  Future<Map<String, dynamic>> _runAutoAnswerJob(
    Map<String, dynamic> job,
    Cancellation cancel,
  ) async {
    final platform = HelperPlatform.fromString(job['platform']?.toString());
    final delaySec = (job['delaySec'] as int? ?? 15).clamp(0, 120);
    final durationSec = (job['durationSec'] as int? ?? 5400).clamp(30, 14400);
    final autoSubmit = job['autoSubmit'] == true;
    final apiKey = await readSecret('dashscope_key');
    final aiQuizConfig = await _loadAiQuizConfig();
    final localAi = aiQuizConfig.baseUrl.contains('localhost') ||
        aiQuizConfig.baseUrl.contains('127.0.0.1');
    if (apiKey.trim().isEmpty &&
        aiQuizConfig.apiKey.trim().isEmpty &&
        !localAi) {
      throw StateError('中继端未配置 dashscope_key');
    }

    final events = <Map<String, dynamic>>[];
    Map<String, dynamic> snapshot() => {
      'platform': platform.name,
      'events': List<Map<String, dynamic>>.from(events),
      'eventCount': events.length,
      'autoSubmit': autoSubmit,
    };

    job['result'] = snapshot();

    if (platform == HelperPlatform.rainClassroom) {
      final account = await helperStore.activeAccount(
        HelperPlatform.rainClassroom,
      );
      if (account == null) {
        throw StateError('中继端未登录雨课堂账号');
      }
      final lessonId = (job['lessonId'] ?? '').toString();
      final stop = Completer<void>();
      cancel.onCancel(() {
        if (!stop.isCompleted) stop.complete();
      });
      final timer = Timer(Duration(seconds: durationSec), () {
        if (!stop.isCompleted) stop.complete();
      });
      try {
        await rain.watchLessonAndAnswer(
          account: account,
          lessonId: lessonId,
          apiKey: apiKey,
          autoSubmit: autoSubmit,
          delay: Duration(seconds: delaySec),
          cancelSignal: stop.future,
          aiQuizConfig: aiQuizConfig,
          onEvent: (event) {
            events.add(event.toJson());
            job['result'] = snapshot();
            _notifyAutoAnswerEvent(job, platform, event);
          },
        );
      } finally {
        timer.cancel();
      }
      cancel.check();
      return snapshot();
    }

    final account = await helperStore.activeAccount(HelperPlatform.chaoxing);
    if (account == null) {
      throw StateError('中继端未登录学习通账号');
    }
    final courseId = (job['courseId'] ?? '').toString();
    final classId = (job['classId'] ?? '').toString();
    final cpi = (job['cpi'] ?? '').toString();
    final seenProblems = <String>{};
    final elapsed = Stopwatch()..start();
    final limit = Duration(seconds: durationSec);

    while (!cancel.cancelled && elapsed.elapsed < limit) {
      final batch = await chaoxing.autoAnswerCourseQuizzes(
        account,
        courseId: courseId,
        classId: classId,
        cpi: cpi,
        apiKey: apiKey,
        autoSubmit: autoSubmit,
      );
      for (final event in batch) {
        if (seenProblems.add(event.problemId)) {
          events.add(event.toJson());
          _notifyAutoAnswerEvent(job, platform, event);
        }
      }
      job['result'] = snapshot();
      if (elapsed.elapsed >= limit) break;
      await cancel.delay(const Duration(seconds: 15));
    }
    cancel.check();
    return snapshot();
  }

  Future<void> _artifact(
    HttpRequest request,
    Map<String, dynamic> job,
    String name,
  ) async {
    final result = jsonMap(job['result']);
    if (job['state'] != 'succeeded' ||
        !(result['files'] as List? ?? []).contains(name) ||
        ![
          'classroom.mp4',
          'classroom.mp3',
          'transcript.txt',
          'transcript.srt',
          'ppt.png',
        ].contains(name)) {
      throw const _Fault(404, '任务产物不存在');
    }
    if (name == 'ppt.png') {
      final preview = _qrPreviews[job['id']];
      if (preview == null || !preview.$2.isAfter(DateTime.now())) {
        throw const _Fault(410, '动态码截图已过期');
      }
      request.response.headers.contentType = ContentType('image', 'png');
      request.response.contentLength = preview.$1.length;
      if (request.method == 'GET') request.response.add(preview.$1);
      return await request.response.close();
    }
    final file = File(p.join(_jobDirectory(job['id'] as String).path, name));
    if (!await file.exists()) throw const _Fault(404, '任务产物已清理');
    final type = switch (name) {
      'classroom.mp4' => ContentType('video', 'mp4'),
      'classroom.mp3' => ContentType('audio', 'mpeg'),
      _ => ContentType.text,
    };
    await serveRelayFile(request, file, type);
  }

  Future<Map<String, dynamic>> _notifications(
    HttpRequest request,
    List<String> parts,
    String owner,
  ) async {
    final method = request.method;
    if (parts.length == 2 && method == 'GET') {
      final params = request.uri.queryParameters;
      final since = (int.tryParse(params['since'] ?? '') ?? 0).clamp(
        0,
        1 << 30,
      );
      final limit = (int.tryParse(params['limit'] ?? '') ?? 50).clamp(1, 200);
      Set<String>? categories;
      if (params.containsKey('categories')) {
        final raw = params['categories'] ?? '';
        categories = raw
            .split(',')
            .map((e) => e.trim())
            .where((e) => e.isNotEmpty)
            .toSet();
      }
      return notifications.list(
        owner: owner,
        since: since,
        categories: categories,
        limit: limit,
      );
    }
    if (parts.length == 3 && parts[2] == 'prefs') {
      if (method == 'GET') {
        return notifications.prefsFor(owner).toJson();
      }
      if (method == 'PUT') {
        final body = await _body(request);
        final current = notifications.prefsFor(owner);
        final enabled = body.containsKey('enabled')
            ? (body['enabled'] is bool
                  ? body['enabled'] as bool
                  : throw const _Fault(400, 'enabled 必须为布尔值'))
            : current.enabled;
        final categories = body.containsKey('categories')
            ? (body['categories'] is List
                  ? (body['categories'] as List).whereType<String>().toList()
                  : throw const _Fault(400, 'categories 必须为字符串数组'))
            : current.categories;
        final saved = await notifications.savePrefs(
          owner,
          RelayNotificationPrefs(enabled: enabled, categories: categories),
        );
        return saved.toJson();
      }
    }
    if (parts.length == 3 && parts[2] == 'test' && method == 'POST') {
      final body = await _body(request);
      final rawCategory = body['category']?.toString().trim();
      final category =
          rawCategory != null && RelayPushCategory.isValid(rawCategory)
          ? rawCategory
          : RelayPushCategory.system;
      final title = (body['title']?.toString().trim().isNotEmpty ?? false)
          ? body['title'].toString().trim()
          : '中继推送测试';
      final content = (body['body']?.toString().trim().isNotEmpty ?? false)
          ? body['body'].toString().trim()
          : '这是一条来自 Linux 内网中继的测试推送，说明推送链路工作正常。';
      final item = await notifications.publish(
        category: category,
        title: title,
        body: content,
        owner: owner,
        meta: const {'test': true},
      );
      return item.toPublicJson();
    }
    throw const _Fault(404, '此推送接口不存在');
  }

  void _publishNotification({
    required String category,
    required String title,
    required String body,
    String? owner,
    Map<String, dynamic> meta = const {},
  }) {
    unawaited(
      notifications
          .publish(
            category: category,
            title: title,
            body: body,
            owner: owner,
            meta: meta,
          )
          .catchError(
            (_) => RelayNotification(
              seq: 0,
              category: category,
              title: title,
              body: body,
              at: DateTime.now().toUtc(),
            ),
          ),
    );
  }

  void _notifyAutoAnswerEvent(
    Map<String, dynamic> job,
    HelperPlatform platform,
    AutoAnswerEvent event,
  ) {
    final title = event.submitted ? 'AI 答题已自动提交' : 'AI 答题草稿已生成';
    final summary = _truncateText(
      event.answer.isNotEmpty ? event.answer : event.message,
      100,
    );
    _publishNotification(
      category: RelayPushCategory.autoAnswer,
      title: title,
      body: '${_truncateText(event.question, 40)} -> $summary',
      owner: job['owner'] as String?,
      meta: {
        'jobId': job['id'],
        'platform': platform.name,
        'problemId': event.problemId,
        'submitted': event.submitted,
      },
    );
  }

  void _onJobFinished(Map<String, dynamic> job) {
    final kind = job['kind']?.toString() ?? '';
    final succeeded = job['state'] == 'succeeded';
    if (!succeeded &&
        (kind == 'auto_answer' ||
            kind == 'video' ||
            kind == 'audio' ||
            kind == 'transcript')) {
      unawaited(
        _triggerAnomalyAgent(
          source: 'relay_job_$kind',
          error: job['error']?.toString() ?? '$kind 任务执行失败',
          details: {
            'jobId': job['id'],
            'kind': kind,
            'courseId': job['courseId'],
          },
        ),
      );
    }
    if (kind == 'transcript' && succeeded) {
      unawaited(_triggerLessonEndedAgent(job));
    }
    if (kind != 'video' && kind != 'audio' && kind != 'transcript') return;
    final label = switch (kind) {
      'video' => '视频下载',
      'audio' => '音频提取',
      'transcript' => '课堂转写',
      _ => '后台任务',
    };
    _publishNotification(
      category: RelayPushCategory.jobStatus,
      title: succeeded ? '$label任务完成' : '$label任务失败',
      body: succeeded
          ? '课程 ${job['courseId'] ?? ''} 的$label已完成，可在客户端查看或下载产物。'
          : (job['error']?.toString() ?? '$label执行失败，请检查中继状态。'),
      owner: job['owner'] as String?,
      meta: {
        'jobId': job['id'],
        'kind': kind,
        'state': job['state'],
        'courseId': job['courseId'],
      },
    );
  }

  void _notifySystemAuthExpired(String message) {
    final now = DateTime.now();
    if (now.difference(_lastSystemAuthAlert) < const Duration(minutes: 5)) {
      return;
    }
    _lastSystemAuthAlert = now;
    _publishNotification(
      category: RelayPushCategory.system,
      title: '中继端校园账号已失效',
      body: message.isNotEmpty ? message : '请重新登录中继端校园账号以恢复课程与录制访问。',
      meta: const {'needsLogin': true},
    );
    unawaited(
      _triggerAnomalyAgent(
        source: 'school_auth',
        error: message.isNotEmpty ? message : '中继端校园账号已失效，需要重新登录',
        details: const {'needsLogin': true},
      ),
    );
  }

  Future<void> _checkRainLessons() async {
    if (_checkingLessons) return;
    _checkingLessons = true;
    try {
      final rc = await helperStore.activeAccount(HelperPlatform.rainClassroom);
      if (rc == null) {
        _knownLessonIds.clear();
        return;
      }
      final list = await rain.onLesson(rc);
      final currentIds = <String>{};
      for (final raw in list.whereType<Map>()) {
        final item = jsonMap(raw);
        final lessonId = (item['lessonId'] ?? item['id'] ?? '')
            .toString()
            .trim();
        if (lessonId.isEmpty) continue;
        currentIds.add(lessonId);
        if (_knownLessonIds.add(lessonId)) {
          final courseName =
              (item['classroomName'] ??
                      item['courseName'] ??
                      item['name'] ??
                      '雨课堂课程')
                  .toString()
                  .trim();
          final titleName = courseName.isEmpty ? '雨课堂课程' : courseName;
          _publishNotification(
            category: RelayPushCategory.lessonStart,
            title: '雨课堂开课提醒：$titleName',
            body: '检测到正在进行的雨课堂课程，可立即开启挂机扫码或 AI 答题。',
            meta: {
              'lessonId': lessonId,
              'courseName': titleName,
              'platform': HelperPlatform.rainClassroom.name,
            },
          );
        }
      }
      _knownLessonIds
        ..clear()
        ..addAll(currentIds);
    } catch (_) {
      // 定时巡检异常静默忽略，避免影响主服务运行
    } finally {
      _checkingLessons = false;
    }
  }

  static const int _agentRunMaxBytes = 6 * 1024 * 1024;

  Future<
    ({
      String prompt,
      String? sessionId,
      List<AgentAttachment> attachments,
      List<Map<String, dynamic>> history,
    })
  >
  _parseAgentRunInput(HttpRequest request) async {
    final body = await _body(request, maxBytes: _agentRunMaxBytes);
    final prompt = (body['prompt'] ?? '').toString().trim();
    if (prompt.isEmpty) {
      throw const _Fault(400, 'prompt 不能为空');
    }
    final rawSessionId = body['sessionId']?.toString().trim() ?? '';
    final sessionId = rawSessionId.isEmpty ? null : rawSessionId;
    final rawAttachments = body['attachments'];
    final attachments = rawAttachments is List
        ? rawAttachments
              .whereType<Map>()
              .map((e) => AgentAttachment.fromJson(jsonMap(e)))
              .toList()
        : const <AgentAttachment>[];
    final rawHistory = body['history'];
    final history = rawHistory is List
        ? rawHistory.whereType<Map>().map(jsonMap).toList()
        : const <Map<String, dynamic>>[];
    return (
      prompt: prompt,
      sessionId: sessionId,
      attachments: attachments,
      history: history,
    );
  }

  Future<void> _agentRunStream(
    HttpRequest request,
    HttpResponse response,
  ) async {
    final input = await _parseAgentRunInput(request);
    response.statusCode = HttpStatus.ok;
    response.headers.set(
      HttpHeaders.contentTypeHeader,
      'text/event-stream; charset=utf-8',
    );
    response.headers.set(HttpHeaders.cacheControlHeader, 'no-cache');
    response.headers.set(HttpHeaders.connectionHeader, 'keep-alive');
    response.headers.set('X-Accel-Buffering', 'no');
    try {
      await for (final event in agent.runPromptStream(
        input.prompt,
        sessionId: input.sessionId,
        attachments: input.attachments,
        history: input.history,
      )) {
        response.write('data: ${jsonEncode(event.toJson())}\n\n');
        await response.flush();
      }
    } catch (e) {
      try {
        response.write(
          'data: ${jsonEncode(AgentStreamEvent.error('$e').toJson())}\n\n',
        );
        await response.flush();
      } catch (_) {}
    } finally {
      try {
        await response.close();
      } catch (_) {}
    }
  }

  Future<AgentTranscribeResult> _executeScheduledTranscribe(
    AgentScheduledTask task,
  ) async {
    try {
      if (_courses.isEmpty && _recordings.isEmpty) {
        await _refresh();
      }
      final sid = (task.sessionId ?? '').trim();
      final filter = task.courseFilter.trim().toLowerCase();
      final byId = <String, Course>{};
      for (final c in _recordings.values) {
        byId[c.id] = c;
      }
      for (final c in _courses.values) {
        byId.putIfAbsent(c.id, () => c);
      }

      final candidates = byId.values.toList()
        ..sort((a, b) {
          final bt = b.start ?? DateTime.fromMillisecondsSinceEpoch(0);
          final at = a.start ?? DateTime.fromMillisecondsSinceEpoch(0);
          return bt.compareTo(at);
        });

      Course? matched;
      if (sid.isNotEmpty) {
        matched = candidates
            .where((c) => c.id == sid || c.id == 'recording:$sid')
            .firstOrNull;
      } else if (filter.isEmpty) {
        matched = candidates.where((c) => c.allowDownload).firstOrNull;
      } else {
        matched = candidates.where((c) {
          if (!c.allowDownload) return false;
          final hay = '${c.subject} ${c.name} ${c.teacher} ${c.id}'
              .toLowerCase();
          return hay.contains(filter);
        }).firstOrNull;
      }

      final targetId = matched?.id ?? sid;
      if (targetId.isEmpty) {
        return const AgentTranscribeResult(
          ok: false,
          sessionId: '',
          error: '未匹配到可下载录像的课程',
        );
      }

      final detail = await _detail(targetId, null);
      if (!detail.course.allowDownload) {
        return AgentTranscribeResult(
          ok: false,
          sessionId: detail.course.id,
          courseName: detail.course.subject,
          error: '该课程录像不允许下载',
        );
      }

      final downloadable = detail.recordings
          .where((s) => media.sourceUrl(s)?.startsWith('http') == true)
          .toList();
      if (downloadable.isEmpty) {
        return AgentTranscribeResult(
          ok: false,
          sessionId: detail.course.id,
          courseName: detail.course.subject,
          error: '未找到可用的 HTTP 录像通道',
        );
      }

      final ch = task.channel.trim();
      final source = (ch.isNotEmpty && ch != 'auto')
          ? (downloadable
                    .where((s) => s.id == ch || s.name.contains(ch))
                    .firstOrNull ??
                downloadable.first)
          : downloadable.first;
      final url = media.sourceUrl(source)!;

      final dir = _jobDirectory(
        'sched_${task.id}_${DateTime.now().millisecondsSinceEpoch}',
      );
      await dir.create(recursive: true);
      final cancel = Cancellation();
      final audioPath = p.join(dir.path, 'classroom.mp3');
      await ProcessTools(api.settings).convert(
        source: url,
        destination: audioPath,
        audio: true,
        cancel: cancel,
        headers: api.mediaHeaders(url),
      );

      final asr = CloudAsr(api.settings);
      try {
        final transcript = await asr.transcribe(
          audioPath,
          await readSecret('dashscope_key'),
          cancel,
        );
        final txtPath = p.join(dir.path, 'transcript.txt');
        final srtPath = p.join(dir.path, 'transcript.srt');
        await File(txtPath).writeAsString(transcript.timestamped);
        await File(srtPath).writeAsString(transcript.srt);
        return AgentTranscribeResult(
          ok: true,
          sessionId: detail.course.id,
          courseName: detail.course.subject,
          transcriptPath: txtPath,
          transcriptText: transcript.timestamped,
        );
      } finally {
        asr.client.close(force: true);
      }
    } catch (e) {
      return AgentTranscribeResult(
        ok: false,
        sessionId: task.sessionId ?? '',
        error: '$e',
      );
    }
  }

  Future<Map<String, dynamic>> _agent(
    HttpRequest request,
    List<String> parts,
  ) async {
    final method = request.method;
    if (parts.length == 3 && parts[2] == 'config' && method == 'GET') {
      final config = await agent.configStore.loadConfig();
      final hasApiKey = (await agent.configStore.readApiKey())
          .trim()
          .isNotEmpty;
      final hasDashscopeKey = (await readSecret(
        'dashscope_key',
      )).trim().isNotEmpty;
      return {
        'config': config.toJson(),
        'hasApiKey': hasApiKey,
        'hasDashscopeKey': hasDashscopeKey,
      };
    }
    if (parts.length == 3 && parts[2] == 'config' && method == 'PUT') {
      final body = await _body(request);
      final current = await agent.configStore.loadConfig();
      final rawConfig = body['config'] is Map ? jsonMap(body['config']) : body;
      final merged = <String, dynamic>{...current.toJson(), ...rawConfig};
      final next = AgentConfig.fromJson(merged);
      await agent.configStore.saveConfig(next);
      final rawKey = body['apiKey']?.toString().trim() ?? '';
      if (rawKey.isNotEmpty) {
        await writeSecret(AgentConfigStore.apiKeySecretName, rawKey);
      }
      final hasApiKey = (await agent.configStore.readApiKey())
          .trim()
          .isNotEmpty;
      final hasDashscopeKey = (await readSecret(
        'dashscope_key',
      )).trim().isNotEmpty;
      return {
        'config': next.toJson(),
        'hasApiKey': hasApiKey,
        'hasDashscopeKey': hasDashscopeKey,
      };
    }
    if (parts.length == 3 && parts[2] == 'run' && method == 'POST') {
      final input = await _parseAgentRunInput(request);
      final record = await agent.runPrompt(
        input.prompt,
        sessionId: input.sessionId,
        attachments: input.attachments,
        history: input.history,
      );
      return record.toJson();
    }
    if (parts.length == 3 && parts[2] == 'sessions' && method == 'GET') {
      final rawLimit = int.tryParse(request.uri.queryParameters['limit'] ?? '');
      final limit = (rawLimit ?? AgentConfigStore.maxSessions).clamp(
        1,
        AgentConfigStore.maxSessions,
      );
      final sessions = await agent.configStore.loadSessions(limit: limit);
      return {'items': sessions.map((s) => s.toJson()).toList()};
    }
    if (parts.length == 4 && parts[2] == 'sessions' && method == 'GET') {
      final session = await agent.configStore.getSession(parts[3]);
      if (session == null) throw const _Fault(404, '会话不存在');
      return session.toJson();
    }
    if (parts.length == 4 && parts[2] == 'sessions' && method == 'DELETE') {
      await agent.configStore.deleteSession(parts[3]);
      return {'deleted': true, 'id': parts[3]};
    }
    if (parts.length == 3 && parts[2] == 'templates' && method == 'GET') {
      final templates = await agent.loadTemplates();
      return {'items': templates.map((t) => t.toJson()).toList()};
    }
    if (parts.length == 3 && parts[2] == 'templates' && method == 'POST') {
      final body = await _body(request);
      final name = (body['name'] ?? '').toString().trim();
      final content = (body['content'] ?? '').toString().trim();
      if (name.isEmpty || content.isEmpty) {
        throw const _Fault(400, '模板名称与内容不能为空');
      }
      final rawId = (body['id'] ?? '').toString().trim();
      final tpl = PromptTemplate(
        id: rawId.isEmpty
            ? 'tpl_${DateTime.now().microsecondsSinceEpoch}'
            : rawId,
        name: name,
        category: (body['category'] ?? '自定义').toString(),
        description: (body['description'] ?? '').toString(),
        content: content,
        isBuiltin: false,
        updatedAt: DateTime.now(),
      );
      await agent.saveTemplate(tpl);
      return tpl.toJson();
    }
    if (parts.length == 4 && parts[2] == 'templates' && method == 'DELETE') {
      await agent.deleteTemplate(parts[3]);
      return {'deleted': true, 'id': parts[3]};
    }
    if (parts.length == 3 && parts[2] == 'schedules' && method == 'GET') {
      final schedules = await agent.configStore.loadSchedules();
      return {'items': schedules.map((s) => s.toJson()).toList()};
    }
    if (parts.length == 3 && parts[2] == 'schedules' && method == 'POST') {
      final body = await _body(request);
      final rawId = (body['id'] ?? '').toString().trim();
      final task = AgentScheduledTask.fromJson({
        ...body,
        'id': rawId.isEmpty
            ? 'sched_${DateTime.now().microsecondsSinceEpoch}'
            : rawId,
      });
      if (task.name.trim().isEmpty) {
        throw const _Fault(400, '定时任务名称不能为空');
      }
      if (task.cronExpr.trim().isNotEmpty &&
          !scheduler.validateCron(task.cronExpr)) {
        throw const _Fault(400, 'Cron 表达式格式无效');
      }
      await agent.configStore.saveSchedule(task);
      await scheduler.reload();
      return task.toJson();
    }
    if (parts.length == 4 && parts[2] == 'schedules' && method == 'PUT') {
      final id = parts[3];
      final existing = (await agent.configStore.loadSchedules())
          .where((t) => t.id == id)
          .firstOrNull;
      if (existing == null) throw const _Fault(404, '定时任务不存在');
      final body = await _body(request);
      final updated = AgentScheduledTask.fromJson({
        ...existing.toJson(),
        ...body,
        'id': id,
      });
      if (updated.name.trim().isEmpty) {
        throw const _Fault(400, '定时任务名称不能为空');
      }
      if (updated.cronExpr.trim().isNotEmpty &&
          !scheduler.validateCron(updated.cronExpr)) {
        throw const _Fault(400, 'Cron 表达式格式无效');
      }
      await agent.configStore.saveSchedule(updated);
      await scheduler.reload();
      return updated.toJson();
    }
    if (parts.length == 4 && parts[2] == 'schedules' && method == 'DELETE') {
      await agent.configStore.deleteSchedule(parts[3]);
      await scheduler.reload();
      return {'deleted': true, 'id': parts[3]};
    }
    if (parts.length == 5 &&
        parts[2] == 'schedules' &&
        parts[4] == 'toggle' &&
        method == 'POST') {
      final id = parts[3];
      final existing = (await agent.configStore.loadSchedules())
          .where((t) => t.id == id)
          .firstOrNull;
      if (existing == null) throw const _Fault(404, '定时任务不存在');
      final body = await _body(request);
      final nextEnabled = body['enabled'] is bool
          ? body['enabled'] as bool
          : !existing.enabled;
      final updated = existing.copyWith(enabled: nextEnabled);
      await agent.configStore.saveSchedule(updated);
      await scheduler.reload();
      return updated.toJson();
    }
    if (parts.length == 5 &&
        parts[2] == 'schedules' &&
        parts[4] == 'run' &&
        method == 'POST') {
      try {
        final updated = await scheduler.runNow(parts[3]);
        return updated.toJson();
      } on ArgumentError catch (e) {
        throw _Fault(404, '${e.message ?? '定时任务不存在'}');
      }
    }
    if (parts.length == 3 && parts[2] == 'runs' && method == 'GET') {
      final rawLimit = int.tryParse(request.uri.queryParameters['limit'] ?? '');
      final limit = (rawLimit ?? 30).clamp(1, AgentConfigStore.maxRunHistory);
      final runs = await agent.configStore.loadRuns(limit: limit);
      return {'items': runs.map((r) => r.toJson()).toList()};
    }
    if (parts.length == 3 && parts[2] == 'events' && method == 'POST') {
      final body = await _body(request);
      final type = (body['type'] ?? '').toString().trim();
      switch (type) {
        case 'quiz':
        case 'homework':
          final record = await agent.handleQuizOrHomeworkCallback(
            platform: (body['platform'] ?? 'rain_classroom').toString(),
            title: (body['title'] ?? (type == 'homework' ? '课堂作业' : '随堂练习'))
                .toString(),
            content: (body['content'] ?? '').toString(),
            courseId: body['courseId']?.toString(),
            classId: body['classId']?.toString(),
            cpi: body['cpi']?.toString(),
            lessonId: body['lessonId']?.toString(),
          );
          return record.toJson();
        case 'lesson_ended':
          final sessionId = (body['sessionId'] ?? '').toString().trim();
          if (sessionId.isEmpty) {
            throw const _Fault(400, 'lesson_ended 事件需要提供 sessionId');
          }
          final record = await agent.handleLessonEndedCallback(
            sessionId: sessionId,
            courseName: body['courseName']?.toString(),
            transcriptExcerpt: body['transcriptExcerpt']?.toString(),
          );
          return record.toJson();
        case 'anomaly':
          final source = (body['source'] ?? 'relay').toString().trim();
          final error = (body['error'] ?? '').toString().trim();
          if (error.isEmpty) {
            throw const _Fault(400, 'anomaly 事件需要提供 error');
          }
          final details = body['details'] is Map
              ? jsonMap(body['details'])
              : const <String, dynamic>{};
          final record = await agent.handleAnomalyCallback(
            source: source.isEmpty ? 'relay' : source,
            error: error,
            details: details,
          );
          return record.toJson();
        case 'sign':
          final qrText = (body['qrText'] ?? '').toString().trim();
          if (qrText.isEmpty) {
            throw const _Fault(400, 'sign 事件需要提供 qrText');
          }
          final record = await agent.handleSignCallback(
            qrText: qrText,
            courseName: body['courseName']?.toString(),
            allAccounts: body['allAccounts'] == true,
          );
          return record.toJson();
        default:
          throw const _Fault(400, '不支持的 Agent 事件类型');
      }
    }
    throw const _Fault(404, '此 Agent 接口不存在');
  }

  Future<void> _triggerLessonEndedAgent(Map<String, dynamic> job) async {
    try {
      final config = await agent.configStore.loadConfig();
      if (!config.enabled || !config.autoAnalyzeOnEnd) return;
      final courseId = (job['courseId'] ?? '').toString();
      final jobId = (job['id'] ?? '').toString();
      final course = _courses[courseId] ?? _recordings[courseId];
      final courseName = course?.subject;
      String? excerpt;
      if (jobId.isNotEmpty) {
        final file = File(p.join(_jobDirectory(jobId).path, 'transcript.txt'));
        if (await file.exists()) {
          final text = (await file.readAsString()).trim();
          if (text.isNotEmpty) {
            excerpt = text.length > 4000 ? text.substring(0, 4000) : text;
          }
        }
      }
      await agent.handleLessonEndedCallback(
        sessionId: courseId,
        courseName: courseName,
        transcriptExcerpt: excerpt,
      );
    } catch (_) {
      // 异步闭环异常内部捕获，不影响主业务流程
    }
  }

  Future<void> _triggerAnomalyAgent({
    required String source,
    required String error,
    Map<String, dynamic> details = const {},
  }) async {
    try {
      final config = await agent.configStore.loadConfig();
      if (!config.enabled || !config.pushAnomalies) return;
      await agent.handleAnomalyCallback(
        source: source,
        error: error,
        details: details,
      );
    } catch (_) {
      // 异步闭环异常内部捕获，不影响主业务流程
    }
  }

  String _truncateText(String text, int maxLen) {
    final cleaned = text.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (cleaned.length <= maxLen) return cleaned;
    return '${cleaned.substring(0, maxLen)}...';
  }

  /// 学习通二维码签到：若此刻有正在直播且带 PPT 画面的课次，就在后台盯着画面识别二维码并签到
  Future<bool> _watchLiveQr({
    required HelperAccount account,
    required String activeId,
    required String courseId,
    required String label,
  }) async {
    if (liveQr.isWatching(activeId)) return true;
    final LiveQrStream? stream;
    try {
      stream = await currentPptStream(label.split(' · ').first);
    } catch (e) {
      stderr.writeln('relay: live QR stream lookup failed: $e');
      return false;
    }
    if (stream == null) return false;
    unawaited(() async {
      try {
        final outcome = await liveQr.watch(
          activeId: activeId,
          stream: stream!,
          sign: (text) => chaoxing.signInByQrUrl(text, accounts: [account]),
        );
        if (outcome == null || outcome.status == 'cancelled') return;
        await autoSign.recordExternalResult(
          account: account,
          activeId: activeId,
          signed: outcome.signed,
          label: label,
          detail: outcome.detail,
        );
        if (!outcome.signed) {
          _publishNotification(
            category: RelayPushCategory.autoSign,
            title: '[学习通] 直播画面扫码未签上：$label',
            body: '${outcome.detail}。请尽快现场扫码',
            meta: {
              'platform': 'cx',
              'status': outcome.status,
              'activeId': activeId,
              'frames': outcome.frames,
              'hits': outcome.hits,
            },
          );
        }
      } catch (e) {
        stderr.writeln('relay: live QR watch failed: $e');
      }
    }());
    return true;
  }

  /// 正在上课（或开课前后 10 分钟内）且带 PPT 直播通道的课次；按课程名相似度优先
  Future<LiveQrStream?> currentPptStream(String courseName) async {
    await _refresh();
    final now = campusNow();
    bool ongoing(Course c) {
      if (c.status == 2) return true;
      final start = c.start, end = c.end;
      return start != null &&
          end != null &&
          !now.isBefore(start.subtract(const Duration(minutes: 10))) &&
          now.isBefore(end.add(const Duration(minutes: 10)));
    }

    int similarity(Course c) {
      final a = c.subject, b = courseName;
      var n = 0;
      while (n < a.length && n < b.length && a[n] == b[n]) {
        n++;
      }
      return n;
    }

    final candidates = _courses.values.where(ongoing).toList()
      ..sort((a, b) => similarity(b).compareTo(similarity(a)));
    for (final course in candidates) {
      final detail = await _detail(course.id, null);
      for (final source in detail.streams.where((s) => s.isPpt)) {
        final url = media.sourceUrl(source);
        if (url != null) return (url: url, course: course.subject);
      }
    }
    return null;
  }

  Future<Map<String, dynamic>> _autosign(
    HttpRequest request,
    String action,
  ) async {
    await autoSign.load();
    final method = request.method;
    switch (action) {
      case 'status' when method == 'GET':
        return autoSign.statusPayload();
      case 'config' when method == 'GET':
        return autoSign.config.toJson();
      case 'config' when method == 'PUT':
        final body = await _body(request);
        await autoSign.updateConfig(AutoSignConfig.fromJson(body));
        return autoSign.statusPayload();
      case 'trigger' when method == 'POST':
        final body = await _body(request);
        final platform = (body['platform'] ?? 'all').toString();
        final summary = await autoSign.triggerNow(platform: platform);
        return {'summary': summary, 'status': autoSign.statusPayload()};
      case 'test-webhook' when method == 'POST':
        final body = await _body(request);
        final url = body['url']?.toString();
        final res = await autoSign.testWebhook(url);
        return {'ok': res.ok, 'detail': res.detail};
      case 'clear-events' when method == 'POST':
        await autoSign.clearEvents();
        return autoSign.statusPayload();
      default:
        throw const _Fault(404, '此自动签到接口不存在');
    }
  }
}

class _Fault implements Exception {
  final int status;
  final String message;
  const _Fault(this.status, this.message);
}

class _Pair {
  final String verifier;
  final DateTime until;
  bool approved = false;
  int attempts = 0;
  _Pair(this.verifier, this.until);
}

class _Grant {
  final String owner;
  final String stream;
  final MediaSource source;
  final DateTime until;
  final bool live;
  _Grant(this.owner, this.stream, this.source, this.until, this.live);
}

class _QrLoginSession {
  final HelperPlatform platform;
  final String sessionId;
  final DateTime until;
  _QrLoginSession(this.platform, this.sessionId, this.until);
}

class _SchoolChallenge {
  final HfutApi api;
  final DateTime until;
  _SchoolChallenge(this.api, this.until);
}
