import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/widgets.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'models/course.dart';
import 'models/appearance.dart';
import 'models/academic_course.dart';
import 'models/job.dart';
import 'models/settings.dart';
import 'models/live_playback.dart';
import 'agent/agent_config.dart';
import 'agent/agent_scheduler.dart';
import 'agent/classroom_agent.dart';
import 'classroom_core/auto_sign_engine.dart';
import 'classroom_core/chaoxing_client.dart';
import 'classroom_core/models.dart';
import 'classroom_core/rain_client.dart';
import 'classroom_core/store.dart';
import 'cli/store.dart';
import 'course_helper/platform.dart';
import 'course_helper/push/notification.dart';
import 'course_helper/session/account.dart';
import 'course_helper/session/cookie.dart';
import 'course_helper/utils/storage.dart';
import 'relay/tunnel_manager.dart';
import 'services/ai_quiz_service.dart';
import 'services/desktop_host_service.dart';
import 'services/hfut_api.dart';
import 'services/jw_service.dart';
import 'services/live_schedule.dart';
import 'services/mobile_services.dart';
import 'services/platform_support.dart';
import 'services/job_queue.dart';
import 'services/playback.dart';
import 'services/qr_notifier.dart';
import 'services/relay_push.dart';
import 'services/storage.dart';
import 'services/course_visibility.dart';
import 'course_helper/services/auto_sign_controller.dart';
import 'services/campus_time.dart';

class AppController extends ChangeNotifier {
  final AppStorage storage;
  AppSettings settings;
  final appearanceChanges = ValueNotifier<AppearanceSettings>(
    const AppearanceSettings(),
  );
  AppearanceSettings get appearance => appearanceChanges.value;
  set appearance(AppearanceSettings value) => appearanceChanges.value = value;
  final HfutApi api;
  late final PlaybackController playback;
  late final JobQueue jobs;
  late final PptScanner pptScanner;
  late final AutoSignController autoSign;
  late final LiveSchedule liveSchedule;
  late final RelayPushService relayPush = RelayPushService(
    api: api,
    storage: storage,
  );
  late final DesktopRelayHostService desktopHost = DesktopRelayHostService(
    storage: storage,
    mainApi: api,
    onHostStateChanged: _onDesktopHostStateChanged,
  );
  late final EasyTierTunnelManager clientP2pTunnel = EasyTierTunnelManager(
    stateDir: storage.root.path,
    instanceTag: 'easytier-client',
    onStatusChanged: (_) => _notify(),
  );
  TunnelRuntimeStatus get clientP2pStatus => clientP2pTunnel.status;
  AgentTaskScheduler? agentScheduler;
  late final AgentStore _localAgentStore = AgentStore(storage.root.path);
  late final HelperStore _localHelperStore = HelperStore(_localAgentStore);
  late final AutoSignEngine localAutoSign;
  late final JwService jw;
  AiQuizConfig aiQuizConfig = const AiQuizConfig();
  bool get autoSignViaRelay =>
      settings.usingRelay && connected && !settings.autoSignLocal;
  bool _scheduledScan = false;
  DateTime? _lastCodeNotice;
  int _playRequest = 0;
  late CourseVisibility courseVisibility;
  bool showHiddenCourses = false;
  bool demo;
  List<Course> courses = [];
  List<AcademicCourse> catalog = [];
  bool connected = false;
  bool busy = false;
  bool ready = false;
  bool restoringSession = false;
  bool automaticLogin = true;
  bool _closed = false;
  Future<void>? _shutdown;
  Future<void>? _restoring;
  int _generation = 0;
  String username = '';
  String message = '';
  String error = '';
  int page = 0;
  DateTime calendarDate = campusNow();
  String query = '';
  String subject = '';
  String libraryQuery = '';
  String librarySubject = '';
  String organization = '';
  int? status;
  LoginChallenge? challenge;
  final Map<String, CourseDetail> _details = {};
  final Map<String, Future<CourseDetail>> _pendingDetails = {};
  AppController(this.storage, this.settings, {this.demo = false, HfutApi? api})
    : api = api ?? HfutApi(settings) {
    playback = PlaybackController(
      this.api,
      liveStrategy: settings.liveStrategy,
      liveTransport: settings.effectiveLiveTransport,
    );
    jobs = JobQueue(storage, this.api, settings);
    courseVisibility = CourseVisibility(storage, demo: demo);
    pptScanner = PptScanner(playback)..addListener(_onPptScan);
    autoSign = AutoSignController(pptScanner, () => settings);
    liveSchedule = LiveSchedule(storage, onStart: _startScheduledLive)
      ..addListener(_onScheduleChanged);
    localAutoSign = AutoSignEngine(
      helperStore: _localHelperStore,
      chaoxing: HeadlessChaoxingClient(_localHelperStore),
      rain: HeadlessRainClient(_localHelperStore),
      onAlert: _onLocalAutoSignAlert,
      onStateChanged: _notify,
    );
    jw = JwService(
      cacheFile: File(
        '${storage.root.path}${Platform.pathSeparator}jw_cache.json',
      ),
    );
    playback.addListener(_onPlaybackChanged);
    jobs.addListener(_onJobsChanged);
    desktopHost.addListener(_notify);
  }
  void _onPlaybackChanged() {
    if (page == 1) _notify();
  }

  void _onScheduleChanged() {
    if (_scheduledScan && liveSchedule.active == null) {
      _scheduledScan = false;
      pptScanner.setBackground(false);
    }
    _notify();
  }

  void _onPptScan() {
    if (!pptScanner.background || pptScanner.code == null) return;
    final now = DateTime.now();
    if (_lastCodeNotice case final last?
        when now.difference(last) < const Duration(seconds: 30)) {
      return;
    }
    _lastCodeNotice = now;
    message = '后台识别到 PPT 二维码，可在课堂助手查看';
    _notify();
  }

  void _onJobsChanged() {
    if (page == 3 ||
        (jobs.persistenceError.isNotEmpty && jobs.persistenceError != error)) {
      _notify();
    }
  }

  void _notify() {
    if (!_closed) {
      if (jobs.persistenceError.isNotEmpty) error = jobs.persistenceError;
      notifyListeners();
    }
  }

  Future<void> initialize() async {
    appearance = AppearanceSettings.fromJson(
      await storage.readJson('appearance.json'),
    );
    await courseVisibility.load();
    await jobs.load();
    await liveSchedule.load();
    await relayPush.initialize();
    await _initAgentScheduler();
    if (_closed) return;
    if (demo) {
      courses = demoCourses();
      ready = true;
      message = '演示模式 · 不连接学校服务';
      _notify();
      return;
    }
    await _initLocalAutoSign();
    await agentScheduler?.start();
    await jw.loadCache();
    jw.loadSavedPassword(await storage.secret('jw_password'));
    jw.startKeepAlive();
    final savedQuizKey = await storage.secret('ai_quiz_api_key');
    final fallbackKey = savedQuizKey.isNotEmpty
        ? savedQuizKey
        : await storage.secret('dashscope_key');
    aiQuizConfig = AiQuizConfig.fromJson(
      await storage.readJson('ai_quiz_config.json'),
      apiKey: fallbackKey,
    );
    api.setRelayAccessKey(await storage.secret('relay_access_key'));
    username = await storage.secret('username');
    automaticLogin = await storage.secret('auto_login') != 'disabled';
    final cache = await storage.readJson('courses.json');
    courses = jsonList(cache).map(Course.fromJson).toList();
    catalog = jsonList(
      await storage.readJson('catalog.json'),
    ).map(AcademicCourse.new).toList();
    if (_closed) return;
    ready = true;
    _notify();
    if (AppPlatform.desktop && settings.hostAutoStart) {
      unawaited(_tryAutoStartDesktopHost());
    }
    if (settings.relayMode == RelayConnectionMode.relayP2p) {
      await _ensureClientP2pStarted();
    }
    await restoreSession();
    if (connected && !_closed) await refresh();
    unawaited(liveSchedule.check());
  }

  Future<void> restoreSession() {
    final pending = _restoring;
    if (pending != null) return pending;
    final operation = _restoreSession();
    _restoring = operation;
    return operation.whenComplete(() {
      if (identical(_restoring, operation)) _restoring = null;
    });
  }

  Future<void> _restoreSession() async {
    if (_closed || demo || connected) return;
    final generation = _generation;
    restoringSession = true;
    message = '正在恢复登录';
    _notify();
    try {
      if (settings.usingRelay) {
        final token = await storage.secret('relay_token');
        if (token.isEmpty) {
          message = settings.relayMode == RelayConnectionMode.relayP2p
              ? '请配对 P2P 打洞中继。'
              : '请扫码连接中继主机。';
          return;
        }
        try {
          await api.restoreToken(token);
          if (_closed || generation != _generation) return;
          connected = true;
          final isP2p = settings.relayMode == RelayConnectionMode.relayP2p;
          username = isP2p ? 'P2P 打洞中继' : 'Linux 中继';
          message = isP2p ? '已连接 P2P 打洞中继' : '已连接中继主机';
          relayPush.updateConnection(settings.usingRelay && connected);
          if (autoSignViaRelay && localAutoSign.running) {
            unawaited(localAutoSign.stop());
          }
        } on ApiException catch (error) {
          if (!error.needsLogin) rethrow;
          if (_closed || generation != _generation) return;
          await storage.setSecret('relay_token', '');
          message = '中继配对已失效，请重新扫码。';
        }
        return;
      }
      automaticLogin = await storage.secret('auto_login') != 'disabled';
      if (!automaticLogin) {
        message = '已退出登录，请连接账号。';
        return;
      }
      final token = await storage.secret('session_token');
      if (_closed || generation != _generation) return;
      if (token.isNotEmpty) {
        try {
          await api.restoreToken(token);
          if (_closed || generation != _generation) return;
          connected = true;
          message = '已自动恢复登录';
          return;
        } on ApiException catch (e) {
          if (!e.needsLogin) rethrow;
          // Some sessions need the business login endpoint to renew cookies/token.
          try {
            await api.loginWithToken(token);
            if (_closed || generation != _generation) return;
            await storage.setSecret('session_token', api.sessionToken);
            connected = true;
            message = '已自动续接登录';
            return;
          } on ApiException catch (renewal) {
            if (!renewal.needsLogin) rethrow;
            if (_closed || generation != _generation) return;
            await storage.setSecret('session_token', '');
          }
        }
      }
      username = await storage.secret('username');
      final password = await storage.secret('password');
      if (_closed || generation != _generation) return;
      if (username.isEmpty || password.isEmpty) {
        message = token.isEmpty ? '登录后同步课程；有效会话会在下次启动自动恢复。' : '登录已过期，请重新连接账号。';
        return;
      }
      final next = await api.prepareLogin();
      if (_closed || generation != _generation) return;
      challenge = next;
      if (next.needsSms) {
        message = '学校要求短信认证，请连接账号完成认证。';
        return;
      }
      try {
        await api.login(username, password);
      } on ApiException catch (e) {
        if (_closed || generation != _generation) return;
        if (e.needsCaptcha) {
          message = '服务器要求填写验证码，请连接账号补填，账号密码已保留。';
        } else {
          message = '自动登录未完成，请连接账号重试。';
          error = e.message;
        }
        return;
      }
      if (_closed || generation != _generation) return;
      await storage.setSecret('session_token', api.sessionToken);
      connected = true;
      challenge = null;
      message = '已使用保存的账号自动登录';
    } catch (e) {
      if (_closed || generation != _generation) return;
      // A campus/VPN outage must never delete an otherwise valid credential.
      error = '$e';
      message = '暂时无法恢复登录，已保留会话和课程；网络恢复后点击刷新重试。';
    } finally {
      restoringSession = false;
      _notify();
    }
  }

  List<Course> get visibleCourses => courses
      .where((c) => showHiddenCourses || !courseVisibility.isHidden(c))
      .toList();
  int get hiddenCourseCount => courses.where(courseVisibility.isHidden).length;

  void setShowHiddenCourses(bool value) {
    showHiddenCourses = value;
    _visibilityChanged();
  }

  void _visibilityChanged() {
    if (subject.isNotEmpty && !subjects.contains(subject)) subject = '';
    if (librarySubject.isNotEmpty && !subjects.contains(librarySubject)) {
      librarySubject = '';
    }
    if (organization.isNotEmpty && !organizations.contains(organization)) {
      organization = '';
    }
    _notify();
  }

  Future<void> hideCourse(Course course, {bool singleLesson = false}) async {
    await courseVisibility.hide(course, singleLesson: singleLesson);
    _visibilityChanged();
  }

  Future<void> restoreCourse(Course course) async {
    await courseVisibility.restoreCourse(course);
    _visibilityChanged();
  }

  Future<void> restoreHiddenRule(String id) async {
    await courseVisibility.restoreRule(id);
    _visibilityChanged();
  }

  Future<void> restoreAllCourses() async {
    await courseVisibility.restoreAll();
    _visibilityChanged();
  }

  List<Course> get filteredCourses => visibleCourses
      .where(
        (c) =>
            (query.isEmpty ||
                '${c.name} ${c.teacher} ${c.classroom} ${c.organization}'
                    .toLowerCase()
                    .contains(query.toLowerCase())) &&
            (subject.isEmpty || c.subject == subject) &&
            (organization.isEmpty || c.organization == organization) &&
            (status == null || c.status == status),
      )
      .toList();
  List<String> get subjects =>
      visibleCourses.map((c) => c.subject).toSet().toList()..sort();
  List<String> get organizations =>
      visibleCourses
          .map((c) => c.organization)
          .where((s) => s.isNotEmpty)
          .toSet()
          .toList()
        ..sort();
  void navigate(int value) {
    if (value < 0 || value > 7) return;
    page = value;
    _notify();
  }

  Future<void> saveJwCredentials(
    String user,
    String password, {
    bool? useWebVpn,
  }) async {
    jw.setCredentials(user, password, webVpn: useWebVpn);
    if (password.isNotEmpty) {
      await storage.setSecret('jw_password', password);
    }
  }

  Future<void> saveAiQuizConfig(AiQuizConfig config) async {
    aiQuizConfig = config;
    await storage.writeJson('ai_quiz_config.json', config.toJson());
    await storage.setSecret('ai_quiz_api_key', config.apiKey.trim());
    _notify();
  }

  Future<void> _initAgentScheduler() async {
    final store = AgentStore(storage.root.path);
    await store.initialize();
    final configStore = AgentConfigStore(
      store,
      readSecret: storage.secret,
    );
    final agent = ClassroomAgent(
      configStore: configStore,
      onPushAlert: (category, title, body, meta) async {
        message = '$title：$body';
        _notify();
      },
    );
    agentScheduler = AgentTaskScheduler(
      configStore: configStore,
      agent: agent,
      onTranscribeTask: _handleScheduledTranscribe,
      onPushAlert: (category, title, body, meta) async {
        message = '$title：$body';
        _notify();
      },
    );
  }

  Future<AgentTranscribeResult> _handleScheduledTranscribe(
    AgentScheduledTask task,
  ) async {
    final targetId = (task.sessionId ?? '').trim();
    final filter = task.courseFilter.trim().toLowerCase();
    Course? matched;
    if (targetId.isNotEmpty) {
      matched = courses.where((c) => c.id == targetId).firstOrNull;
    }
    if (matched == null && filter.isNotEmpty) {
      final candidates = courses
          .where(
            (c) =>
                c.subject.toLowerCase().contains(filter) ||
                c.name.toLowerCase().contains(filter),
          )
          .toList()
        ..sort(
          (a, b) =>
              (b.start ?? DateTime(1970)).compareTo(a.start ?? DateTime(1970)),
        );
      matched = candidates.firstOrNull;
    }
    if (matched == null) {
      return AgentTranscribeResult(
        ok: false,
        sessionId: targetId,
        error: '未匹配到课程（关键词：${task.courseFilter}）',
      );
    }
    try {
      final info = await detail(matched);
      final sources = info.recordings.where((s) => !s.live).toList();
      if (sources.isEmpty) {
        message = '定时转写提示：《${matched.subject}》暂无已发布的回放录像';
        _notify();
        return AgentTranscribeResult(
          ok: false,
          sessionId: matched.id,
          courseName: matched.subject,
          error: '该课次暂无已发布的回放录像',
        );
      }
      var chosen = sources.first;
      if (task.channel == 'ppt') {
        chosen =
            sources
                .where(
                  (s) => s.name.contains('PPT') || s.name.contains('屏幕'),
                )
                .firstOrNull ??
            sources.first;
      } else if (task.channel == 'teacher') {
        chosen =
            sources
                .where(
                  (s) => s.name.contains('教师') || s.name.contains('主讲'),
                )
                .firstOrNull ??
            sources.first;
      }
      final job = jobs.enqueue(
        title: matched.name,
        course: matched.subject,
        source: chosen,
        kind: JobKind.transcript,
      );
      message = '已触发定时转写：《${matched.subject}》（${chosen.name}）';
      _notify();
      return AgentTranscribeResult(
        ok: true,
        sessionId: matched.id,
        courseName: matched.subject,
        transcriptText: '已提交本机转写队列（任务 ${job.id}，通道 ${chosen.name}）',
      );
    } catch (e) {
      return AgentTranscribeResult(
        ok: false,
        sessionId: matched.id,
        courseName: matched.subject,
        error: '$e',
      );
    }
  }

  // Dragging a slider updates the actual scene without writing a file per frame.
  void previewAppearance(AppearanceSettings value) {
    appearance = value;
  }

  Future<void> setAppearance(AppearanceSettings value) async {
    final previous = appearance;
    appearance = value;
    _notify();
    try {
      await storage.writeJson('appearance.json', value.toJson());
    } catch (_) {
      if (identical(appearance, value)) {
        appearance = previous;
        _notify();
      }
      rethrow;
    }
  }

  Future<void> setAutomaticLogin(bool value) async {
    await storage.setSecret('auto_login', value ? 'enabled' : 'disabled');
    automaticLogin = value;
    _notify();
  }

  void filterLibrary({String? query, String? subject}) {
    if (query != null) libraryQuery = query;
    if (subject != null) librarySubject = subject;
    _notify();
  }

  void clearFilters() {
    query = '';
    subject = '';
    organization = '';
    status = null;
    _notify();
  }

  void dismissError() {
    error = '';
    _notify();
  }

  void leaveDemo() {
    if (!demo) return;
    demo = false;
    courseVisibility = CourseVisibility(storage);
    showHiddenCourses = false;
    courses = [];
    catalog = [];
    subject = '';
    organization = '';
    query = '';
    libraryQuery = '';
    librarySubject = '';
    status = null;
    message = '请连接学校账号';
    _notify();
  }

  void selectDate(DateTime date) {
    calendarDate = date;
    _notify();
  }

  void filter({
    String? query,
    String? subject,
    String? organization,
    int? status,
    bool clearStatus = false,
  }) {
    if (query != null) this.query = query;
    if (subject != null) this.subject = subject;
    if (organization != null) this.organization = organization;
    if (status != null || clearStatus) this.status = status;
    _notify();
  }

  Future<void> prepareLogin() async {
    if (demo) return;
    await courseVisibility.load();
    challenge = await api.prepareLogin();
    connected = false;
    _notify();
  }

  Future<void> authenticate(
    String account,
    String password,
    String captcha,
    bool remember, {
    bool automaticLogin = true,
  }) async {
    if (busy) return;
    busy = true;
    error = '';
    _notify();
    try {
      await api.login(
        account,
        password,
        captcha: captcha,
        onStage: (stage) {
          message = stage;
          _notify();
        },
      );
      connected = true;
      username = account;
      challenge = null;
      await storage.setSecret('username', account);
      await storage.setSecret('password', remember ? password : '');
      await storage.setSecret('session_token', api.sessionToken);
      await setAutomaticLogin(automaticLogin);
      courses = [];
      _details.clear();
      message = '登录成功';
    } catch (e) {
      error = e.toString();
      rethrow;
    } finally {
      busy = false;
      _notify();
    }
    await refresh();
  }

  Future<void> tokenLogin(String token) async {
    await api.loginWithToken(token);
    connected = true;
    await storage.setSecret('session_token', api.sessionToken);
    await setAutomaticLogin(true);
    await refresh();
    _notify();
  }

  Future<void> _onDesktopHostStateChanged(bool active) async {
    if (_closed) return;
    if (active) {
      await agentScheduler?.stop();
    } else if (!demo) {
      await agentScheduler?.start();
    }
    _notify();
  }

  Future<void> _tryAutoStartDesktopHost() async {
    try {
      await desktopHost.startHost(settings);
    } catch (_) {
      // 状态与错误已记录在 desktopHost 内供设置页查看
    }
  }

  Future<bool> _ensureClientP2pStarted() async {
    if (_closed || demo) return false;
    final networkName = settings.p2pNetworkName.trim();
    final networkSecret = (await storage.secret('p2p_network_secret')).trim();
    final peerUrl = settings.p2pPeerUrl.trim();
    if (networkName.isEmpty || networkSecret.isEmpty || peerUrl.isEmpty) {
      return false;
    }
    try {
      await clientP2pTunnel.start(
        EasyTierConfig(
          role: EasyTierRole.client,
          instanceName: 'hfut-client',
          networkName: networkName,
          networkSecret: networkSecret,
          peerUrls: [peerUrl],
          hostname: 'hfut-client-${Platform.operatingSystem}',
          targetVirtualIp: settings.p2pTargetVirtualIp.trim(),
          targetPort: settings.p2pTargetPort,
          localForwardPort: settings.p2pLocalPort,
          rpcPortalPort: 15889,
          noTun: true,
        ),
        coreBinaryPath: settings.easytierCorePath,
        cliBinaryPath: settings.easytierCliPath,
      );
      if (!await clientP2pTunnel.waitUntilLocalPortReady(
        settings.p2pLocalPort,
      )) {
        return false;
      }
      // 本地端口先于 P2P 路由就绪；等中继 /healthz 经隧道返回后再恢复登录
      return await waitForRelayHealth(settings.p2pLocalPort);
    } catch (_) {
      return false;
    }
  }

  /// 轮询经 EasyTier 本地转发端口访问的中继 `/healthz`，直到成功或超时
  static Future<bool> waitForRelayHealth(
    int port, {
    Duration timeout = const Duration(seconds: 30),
  }) async {
    final deadline = DateTime.now().add(timeout);
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 3);
    try {
      while (DateTime.now().isBefore(deadline)) {
        try {
          final request = await client
              .getUrl(Uri.parse('http://127.0.0.1:$port/healthz'))
              .timeout(const Duration(seconds: 4));
          final response = await request.close().timeout(
            const Duration(seconds: 4),
          );
          await response.drain<void>();
          if (response.statusCode == 200) return true;
        } catch (_) {
          // 路由尚未建立或连接被重置，稍后重试
        }
        await Future<void>.delayed(const Duration(milliseconds: 500));
      }
      return false;
    } finally {
      client.close(force: true);
    }
  }

  Future<void> restartClientP2p() => _ensureClientP2pStarted();

  Future<void> refreshClientP2pStatus() async {
    await clientP2pTunnel.refreshPeers();
    _notify();
  }

  Future<void> connectRelay(
    String token,
    String origin, {
    bool refreshAfter = true,
  }) async {
    final generation = _generation;
    if (!settings.usingRelay ||
        settings.effectiveRelayBase != origin ||
        _closed) {
      return;
    }
    await api.restoreToken(token);
    if (_closed || generation != _generation) return;
    await storage.setSecret('relay_token', token);
    connected = true;
    username = settings.relayMode == RelayConnectionMode.relayP2p
        ? 'P2P 打洞中继'
        : 'Linux 中继';
    message = settings.relayMode == RelayConnectionMode.relayP2p
        ? 'P2P 打洞中继配对成功'
        : 'Linux 中继配对成功';
    relayPush.updateConnection(settings.usingRelay && connected);
    if (autoSignViaRelay && localAutoSign.running) {
      unawaited(localAutoSign.stop());
    }
    _notify();
    if (refreshAfter) await refresh();
  }

  Future<void> refresh() async {
    if (_closed) return;
    await courseVisibility.load();
    if (demo) {
      courses = demoCourses();
      message = '演示课程已刷新';
      _notify();
      return;
    }
    if (busy) return;
    if (!connected) await restoreSession();
    if (!connected || _closed) return;
    final generation = _generation;
    busy = true;
    error = '';
    message = '正在读取课程';
    _notify();
    try {
      final data = await api.courses(
        onProgress: (count, total) {
          message = '课程加载 $count / $total';
          _notify();
        },
      );
      if (generation != _generation) return;
      final recordings = <Course>[];
      try {
        catalog = await api.academicCourses();
        for (var offset = 0; offset < catalog.length; offset += 3) {
          if (generation != _generation) return;
          final batch = catalog.skip(offset).take(3).toList();
          message = '正在同步教务课录像 ${offset + 1} / ${catalog.length}';
          _notify();
          final values = await Future.wait(batch.map(api.academicRecordings));
          for (final value in values) {
            recordings.addAll(value);
          }
        }
        await storage.writeJson(
          'catalog.json',
          catalog.map((c) => c.toJson()).toList(),
        );
      } catch (e) {
        error = '直播已读取，教务课录像同步失败：$e';
      }
      if (generation != _generation) return;
      courses = mergeCourseRecords(data, recordings);
      if (subject.isNotEmpty && !subjects.contains(subject)) subject = '';
      if (librarySubject.isNotEmpty && !subjects.contains(librarySubject)) {
        librarySubject = '';
      }
      _details.clear();
      await storage.writeJson(
        'courses.json',
        courses.map((c) => c.toJson()).toList(),
      );
      message = '已同步 ${courses.length} 条课程记录';
    } catch (e) {
      if (generation == _generation) {
        error = e.toString();
        message = '同步失败，保留已加载课程';
        if (e is ApiException && e.needsLogin) connected = false;
      }
    } finally {
      busy = false;
      _notify();
    }
  }

  Future<CourseDetail> detail(
    Course course, {
    String? accessCode,
    bool refresh = false,
  }) async {
    if (demo) {
      return CourseDetail(
        course: course,
        streams: const [],
        recordings: const [],
        raw: course.raw,
      );
    }
    if (!connected) throw const ApiException('请先登录学校账号。', needsLogin: true);
    if (!refresh && accessCode == null && _details.containsKey(course.id)) {
      return _details[course.id]!;
    }
    if (accessCode == null && _pendingDetails.containsKey(course.id)) {
      return _pendingDetails[course.id]!;
    }
    final generation = _generation;
    final pending = api.detail(course, accessCode: accessCode);
    _pendingDetails[course.id] = pending;
    try {
      final value = await pending;
      if (generation == _generation) _details[course.id] = value;
      return value;
    } finally {
      _pendingDetails.remove(course.id);
    }
  }

  Future<void> play(Course course, List<MediaSource> sources) async {
    _playRequest++;
    if (_scheduledScan) {
      _scheduledScan = false;
      pptScanner.setBackground(false);
    }
    navigate(1);
    await playback.play(course, sources);
  }

  Future<bool> _startScheduledLive(ScheduledLive entry) async {
    if (_closed ||
        demo ||
        !connected ||
        (Platform.isAndroid && !WidgetsBinding.instance.framesEnabled)) {
      return false;
    }
    final request = _playRequest;
    bool busy() =>
        playback.tiles.any((tile) => playback.course?.id != entry.course.id);
    if (busy() || playback.replay.peers.isNotEmpty) return false;
    if (!playback.tiles.any((tile) => tile.source.live)) {
      final course =
          courses.where((c) => c.id == entry.course.id).firstOrNull ??
          entry.course;
      if (course.status == 3) return false;
      final detail = await this.detail(course, refresh: true);
      if (_closed ||
          !connected ||
          !liveSchedule.contains(entry) ||
          _playRequest != request ||
          busy() ||
          playback.replay.peers.isNotEmpty) {
        return false;
      }
      final available = detail.streams;
      if (available.isEmpty) return false;
      final selected = available
          .where((s) => entry.sourceIds.contains(s.id))
          .toList();
      final useDefaults = selected.isEmpty;
      final ppt = available.where((s) => s.isPpt).firstOrNull;
      final teacher = available
          .where(
            (s) =>
                !s.isPpt &&
                RegExp(
                  r'教师|老师|teacher|pgm',
                  caseSensitive: false,
                ).hasMatch(s.name),
          )
          .firstOrNull;
      if (entry.scan && ppt != null && !selected.contains(ppt)) {
        selected.insert(0, ppt);
      }
      if (useDefaults) {
        if (ppt != null && !selected.contains(ppt)) selected.add(ppt);
        if (teacher != null) selected.add(teacher);
        if (selected.isEmpty) selected.add(available.first);
      }
      await play(course, selected);
    }
    if (_closed ||
        !connected ||
        !liveSchedule.contains(entry) ||
        playback.course?.id != entry.course.id ||
        !playback.tiles.any((tile) => tile.source.live)) {
      return false;
    }
    if (entry.scan && !pptScanner.background) {
      _scheduledScan = true;
      pptScanner.setBackground(true);
    }
    return true;
  }

  void setBackgroundScan(bool value) {
    _scheduledScan = false;
    pptScanner.setBackground(value);
  }

  Future<void> saveSettings(
    AppSettings updated, {
    String? asrKey,
    String? relayAccessKey,
    String? p2pSecret,
    String? hostOwnerKey,
    String? hostAccessKey,
    String? hostP2pSecret,
    String? hostFrpToken,
  }) async {
    final changedServer =
        settings.effectiveLiveBase != updated.effectiveLiveBase ||
        settings.effectiveCasBase != updated.effectiveCasBase ||
        settings.effectiveService != updated.effectiveService;
    final p2pParamsChanged =
        settings.relayMode != updated.relayMode ||
        settings.p2pPeerUrl != updated.p2pPeerUrl ||
        settings.p2pNetworkName != updated.p2pNetworkName ||
        settings.p2pTargetVirtualIp != updated.p2pTargetVirtualIp ||
        settings.p2pTargetPort != updated.p2pTargetPort ||
        settings.p2pLocalPort != updated.p2pLocalPort ||
        settings.easytierCorePath != updated.easytierCorePath ||
        (p2pSecret != null);
    if (changedServer) await logout();
    settings = updated;
    api.settings = updated;
    jobs.settings = updated;
    await storage.saveSettings(updated);
    if (asrKey != null) await storage.setSecret('dashscope_key', asrKey);
    if (relayAccessKey != null) {
      final clean = relayAccessKey.trim();
      await storage.setSecret('relay_access_key', clean);
      api.setRelayAccessKey(clean);
    }
    if (p2pSecret != null) {
      await storage.setSecret('p2p_network_secret', p2pSecret.trim());
    }
    if (hostOwnerKey != null) {
      await storage.setSecret(
        DesktopRelayHostService.ownerKeySecret,
        hostOwnerKey.trim(),
      );
    }
    if (hostAccessKey != null) {
      await storage.setSecret(
        DesktopRelayHostService.accessKeySecret,
        hostAccessKey.trim(),
      );
    }
    if (hostP2pSecret != null) {
      await storage.setSecret(
        DesktopRelayHostService.p2pSecretKey,
        hostP2pSecret.trim(),
      );
    }
    if (hostFrpToken != null) {
      await storage.setSecret(
        DesktopRelayHostService.frpTokenSecret,
        hostFrpToken.trim(),
      );
    }
    if (updated.relayMode != RelayConnectionMode.relayP2p) {
      await clientP2pTunnel.stop();
    } else if (p2pParamsChanged || !clientP2pTunnel.status.running) {
      await _ensureClientP2pStarted();
    }
    relayPush.updateConnection(updated.usingRelay && connected);
    if (autoSignViaRelay && localAutoSign.running) {
      unawaited(localAutoSign.stop());
    } else if (!autoSignViaRelay &&
        localAutoSign.config.enabled &&
        !localAutoSign.running) {
      unawaited(localAutoSign.start());
    }
    message = changedServer ? '服务地址已更新，请重新登录' : '设置已保存';
    _notify();
    await playback.updateLivePolicy(
      updated.liveStrategy,
      updated.effectiveLiveTransport,
    );
  }

  Future<void> setLivePolicy(
    LivePlaybackStrategy strategy,
    LiveTransport transport,
  ) => saveSettings(
    AppSettings.fromJson({
      ...settings.toJson(),
      'liveStrategy': strategy.name,
      'liveTransport': transport.name,
    }),
  );

  Future<void> logout() async {
    _generation++;
    _playRequest++;
    connected = false;
    setBackgroundScan(false);
    await liveSchedule.clear();
    if (settings.usingRelay) {
      if (api.authenticated) {
        try {
          await api.relayRequest('/v1/device', method: 'DELETE');
        } catch (_) {
          // The local credential can still be cleared while the relay is offline.
        }
      }
      await storage.setSecret('relay_token', '');
    } else {
      await setAutomaticLogin(false);
      await storage.setSecret('session_token', '');
    }
    await playback.clear();
    await api.logout();
    connected = false;
    relayPush.updateConnection(false);
    courses = [];
    catalog = [];
    subject = '';
    organization = '';
    query = '';
    status = null;
    _details.clear();
    challenge = null;
    await storage.writeJson('courses.json', []);
    await storage.writeJson('catalog.json', []);
    message = '已退出登录';
    _notify();
  }

  Future<(String, String)> legacyCredentials() async {
    if (!Platform.isWindows) return ('', '');
    final result = await Process.run('powershell', [
      '-NoProfile',
      '-NonInteractive',
      '-Command',
      r"[Console]::OutputEncoding=[System.Text.Encoding]::UTF8; $v=Get-ItemProperty -LiteralPath 'HKCU:\Software\HFUTLiveTool' -ErrorAction Stop; @{username=$v.Username;password=$v.Password}|ConvertTo-Json -Compress",
    ]);
    if (result.exitCode != 0) throw const ApiException('未找到原版保存的账号。');
    // Imported only after the user clicks the migration action; never logged.
    final value = jsonMap(jsonDecode('${result.stdout}'));
    return ('${value['username'] ?? ''}', '${value['password'] ?? ''}');
  }

  Future<void> shutdown() => _shutdown ??= _stop();
  @override
  void dispose() {
    unawaited(agentScheduler?.stop());
    unawaited(clientP2pTunnel.stop());
    desktopHost.removeListener(_notify);
    desktopHost.dispose();
    relayPush.dispose();
    jw.dispose();
    appearanceChanges.dispose();
    super.dispose();
  }

  Future<void> _stop() async {
    _closed = true;
    _generation++;
    await agentScheduler?.stop();
    await clientP2pTunnel.stop();
    await localAutoSign.stop();
    await desktopHost.stopHost();
    jw.stopKeepAlive();
    autoSign.close();
    pptScanner.removeListener(_onPptScan);
    pptScanner.close();
    liveSchedule.close();
    playback.removeListener(_onPlaybackChanged);
    jobs.removeListener(_onJobsChanged);
    api.close();
    await Future.wait([jobs.shutdown(), playback.shutdown()]);
  }

  static List<Course> demoCourses() {
    final start = campusToday();
    return List.generate(24, (i) {
      final day = start.add(Duration(days: i ~/ 3 - 4));
      final hour = [8, 10, 14][i % 3];
      final time = day.add(Duration(hours: hour));
      final subject = ['程序设计基础', '高等数学', '大学物理', '信号与系统'][i % 4];
      return Course({
        'id': 'demo-$i',
        'name': '$subject-教师-翠一教${101 + i % 4}',
        'classroomName': '翠一教${101 + i % 4}',
        'organizationName': '计算机与信息学院',
        'status': day.isBefore(start)
            ? 3
            : day.isAfter(start)
            ? 1
            : 2,
        'startTime': time.toIso8601String(),
        'endTime': time.add(const Duration(minutes: 100)).toIso8601String(),
      });
    });
  }

  static List<Course> mergeCourseRecords(
    List<Course> live,
    List<Course> recordings,
  ) {
    final result = {for (final course in live) course.id: course};
    String key(Course c) =>
        '${c.raw['scheduleId'] ?? ''}:${c.start?.year}:${c.start?.month}:${c.start?.day}';
    final schedules = {
      for (final c in live.where(
        (c) =>
            c.status == 3 &&
            c.start != null &&
            '${c.raw['scheduleId'] ?? ''}'.isNotEmpty,
      ))
        key(c): c,
    };
    for (final recording in recordings) {
      final old = schedules[key(recording)];
      if (old != null) {
        result[old.id] = Course({
          ...old.raw,
          ...recording.raw,
          'id': old.id,
          'name': old.name,
          'startTime': old.raw['startTime'],
          'endTime': old.raw['endTime'] ?? recording.raw['endTime'],
        });
      } else {
        result[recording.id] = recording;
      }
    }
    return result.values.toList()..sort(
      (a, b) =>
          (a.start ?? DateTime(1970)).compareTo(b.start ?? DateTime(1970)),
    );
  }

  Future<void> _initLocalAutoSign() async {
    try {
      await _localAgentStore.initialize();
      await localAutoSign.load();
      await syncClientAccountsToLocalHelperStore();
      if (localAutoSign.config.enabled && !autoSignViaRelay) {
        await localAutoSign.start();
      }
    } catch (_) {}
  }

  Future<void> _onLocalAutoSignAlert({
    required String title,
    required String body,
    required String level,
    required Map<String, dynamic> meta,
  }) async {
    if (Platform.isAndroid) {
      await MobileServices.showAlertNotification(title: title, body: body);
      await MobileServices.updateBackgroundStatus(
        title: '工大课堂直播姬 · 自动签到在线',
        text: title,
      );
      return;
    }
    await NotificationService().show(
      title: title,
      body: body,
      androidDetails: const AndroidNotificationDetails(
        'classroom_alerts',
        '自动签到提醒',
        importance: Importance.high,
        priority: Priority.high,
      ),
    );
  }

  /// 收集桌面/手机 `course_helper` 已登录账号及其双槽 Cookie 快照
  Future<List<ClientHelperAccountSnapshot>> collectClientHelperAccounts() async {
    final result = <ClientHelperAccountSnapshot>[];
    for (final pType in [PlatformType.chaoxing, PlatformType.rainClassroom]) {
      final accounts = AccountManager.getAccountsForPlatform(pType);
      final activeUid = AccountManager.getSessionIdForPlatform(pType);
      final hPlat = pType == PlatformType.chaoxing
          ? HelperPlatform.chaoxing
          : HelperPlatform.rainClassroom;

      for (final user in accounts) {
        RainServer? rainServer;
        if (pType == PlatformType.rainClassroom) {
          final serverStr = user.deviceInfo?['server']?.toString();
          rainServer = serverStr != null && serverStr.isNotEmpty
              ? RainServer.fromString(serverStr)
              : RainServer.fromString(PlatformManager().currentServer.name);
        }
        final targetUri = hPlat == HelperPlatform.chaoxing
            ? Uri.parse('https://mooc1-1.chaoxing.com/')
            : Uri.parse((rainServer ?? RainServer.yuketang).baseUrl);

        var webCookies = const <Cookie>[];
        var appCookies = const <Cookie>[];
        final webJar = CookieManager.getCookieJarForUser(user.uid);
        if (webJar != null) {
          webCookies = await webJar.loadForRequest(targetUri);
        }
        if (hPlat == HelperPlatform.rainClassroom) {
          final appJar = CookieManager.getAppCookieJarForUser(user.uid);
          if (appJar != null) {
            appCookies = await appJar.loadForRequest(targetUri);
          }
        }
        result.add(
          ClientHelperAccountSnapshot(
            account: HelperAccount(
              uid: user.uid,
              name: user.name,
              phone: user.phone,
              school: user.school,
              avatar: user.avatar,
              platform: hPlat,
              server: rainServer,
              status: user.status,
              deviceInfo: user.deviceInfo,
              imAccount: user.imAccount,
            ),
            active: user.uid == activeUid,
            uri: targetUri,
            webCookies: webCookies,
            appCookies: appCookies,
          ),
        );
      }
    }
    return result;
  }

  /// 将桌面/手机 `course_helper` 已登录账号与双槽 Cookie 同步到本机纯 Dart `HelperStore`
  Future<void> syncClientAccountsToLocalHelperStore() async {
    try {
      await _localAgentStore.initialize();
      for (final snap in await collectClientHelperAccounts()) {
        final account = snap.account;
        await _localHelperStore.saveAccount(account, setActive: snap.active);
        for (final (slot, cookies) in [
          (CookieSlot.web, snap.webCookies),
          (CookieSlot.app, snap.appCookies),
        ]) {
          if (cookies.isEmpty) continue;
          await _localHelperStore.saveCookies(
            account.uid,
            snap.uri,
            cookies,
            platform: account.platform,
            server: account.server,
            slot: slot,
          );
        }
      }
      await localAutoSign.notifyAccountsChanged();
    } catch (_) {}
  }

  /// 已配对并连接中继（不论自动签到由哪一端执行）
  bool get relayReady => settings.usingRelay && connected;

  /// 一键配置：把本机已登录账号与双槽 Cookie 推送到中继端课程助手存储，返回同步账号数
  Future<int> syncClientAccountsToRelay() async {
    if (!relayReady) throw StateError('尚未连接中继。');
    final snapshots = await collectClientHelperAccounts();
    if (snapshots.isEmpty) return 0;
    final result = await api.relayRequest(
      '/v1/helper/accounts/import',
      method: 'POST',
      data: {
        'accounts': [
          for (final snap in snapshots.take(20)) snap.toImportJson(),
        ],
      },
    );
    return int.tryParse('${result['imported'] ?? 0}') ?? 0;
  }

  /// 切换全天候自动签到的执行端；两端互斥，切换后立即停止另一端的引擎
  Future<void> setAutoSignLocal(bool local) async {
    if (settings.autoSignLocal != local) {
      settings.autoSignLocal = local;
      await storage.saveSettings(settings);
    }
    if (autoSignViaRelay) {
      if (localAutoSign.running) await localAutoSign.stop();
    } else if (local && relayReady) {
      final status = await api.autoSignStatus();
      final remote = AutoSignConfig.fromJson(status['config']);
      if (remote.enabled) {
        await api.updateAutoSignConfig(
          remote.copyWith(enabled: false).toJson(),
        );
      }
    }
    _notify();
  }

  Future<Map<String, dynamic>> fetchAutoSignStatus() async {
    if (autoSignViaRelay) {
      return api.autoSignStatus();
    }
    if (demo) {
      return localAutoSign.statusPayload();
    }
    await localAutoSign.load();
    return localAutoSign.statusPayload();
  }

  Future<Map<String, dynamic>> saveAutoSignConfig(AutoSignConfig cfg) async {
    try {
      final prefs = StorageManager.prefs;
      if (cfg.primaryLocation != null && cfg.primaryLocation!.valid) {
        await prefs.setString(
          'cx_primary_location_json',
          jsonEncode(cfg.primaryLocation!.toJson()),
        );
      } else {
        await prefs.remove('cx_primary_location_json');
      }
      if (cfg.localFacePath.trim().isNotEmpty) {
        await prefs.setString('cx_local_face_path', cfg.localFacePath.trim());
      } else {
        await prefs.remove('cx_local_face_path');
      }
      await prefs.setString('geo_tx_key', cfg.txMapKey.trim());
      await prefs.setString('geo_amap_key', cfg.amapKey.trim());
    } catch (_) {}

    if (autoSignViaRelay) {
      if (localAutoSign.running) await localAutoSign.stop();
      return api.updateAutoSignConfig(cfg.toJson());
    }

    await syncClientAccountsToLocalHelperStore();
    await localAutoSign.updateConfig(cfg);
    return localAutoSign.statusPayload();
  }

  Future<Map<String, dynamic>> triggerAutoSignNow({
    String platform = 'all',
  }) async {
    if (autoSignViaRelay) {
      return api.triggerAutoSign(platform: platform);
    }
    await syncClientAccountsToLocalHelperStore();
    final summary = await localAutoSign.triggerNow(platform: platform);
    return {'summary': summary, 'status': localAutoSign.statusPayload()};
  }

  Future<({bool ok, String detail})> testAutoSignWebhook([String? url]) async {
    if (autoSignViaRelay) {
      final res = await api.testAutoSignWebhook(url);
      return (ok: res['ok'] == true, detail: '${res['detail'] ?? ''}');
    }
    return localAutoSign.testWebhook(url);
  }

  Future<Map<String, dynamic>> clearAutoSignEvents() async {
    if (autoSignViaRelay) {
      return api.clearAutoSignEvents();
    }
    await localAutoSign.clearEvents();
    return localAutoSign.statusPayload();
  }
}

/// 客户端课程助手账号与双槽 Cookie 快照（用于同步到本机或中继端 HelperStore）
class ClientHelperAccountSnapshot {
  final HelperAccount account;
  final bool active;
  final Uri uri;
  final List<Cookie> webCookies;
  final List<Cookie> appCookies;

  const ClientHelperAccountSnapshot({
    required this.account,
    required this.active,
    required this.uri,
    this.webCookies = const [],
    this.appCookies = const [],
  });

  static Map<String, dynamic> cookieJson(Cookie c) => {
    'name': c.name,
    'value': c.value,
    if (c.domain != null) 'domain': c.domain,
    'path': c.path ?? '/',
    'secure': c.secure,
    'httpOnly': c.httpOnly,
    if (c.expires != null) 'expires': c.expires!.toUtc().toIso8601String(),
  };

  Map<String, dynamic> toImportJson() => {
    'account': account.toJson(),
    'active': active,
    'uri': uri.toString(),
    'cookies': {
      'web': webCookies.map(cookieJson).toList(),
      'app': appCookies.map(cookieJson).toList(),
    },
  };
}
