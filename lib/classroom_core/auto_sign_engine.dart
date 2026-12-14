import 'dart:async';
import 'dart:math' as math;

import 'package:dio/dio.dart';

import '../cli/store.dart';
import 'chaoxing_client.dart';
import 'chaoxing_location.dart';
import 'easemob_msync.dart';
import 'geo_service.dart';
import 'models.dart';
import 'rain_client.dart';
import 'store.dart';
import 'webhook_notifier.dart';

/// 自动签到持久化配置
class AutoSignConfig {
  final bool enabled;
  final bool chaoxingEnabled;
  final bool rainEnabled;
  final int pollIntervalSec;
  final bool scanInactiveCourses;
  final String webhookUrl;
  final bool webhookOnSuccess;
  final bool webhookOnNeedAction;
  final GeoPoint? primaryLocation;
  final GeoPoint? secondaryLocation;
  final Map<String, GeoPoint> courseLocations;

  /// 默认关闭的高级开关：超出范围时提交偏移点三角反算坐标（老师后台可见提交记录，失败单课冷却 30 分钟）
  final bool triangulationEnabled;
  final String localFacePath;

  /// 雨课堂通道偏好：both / app / scan
  final String rainSignMode;
  final String txMapKey;
  final String amapKey;

  /// 深夜静默休眠（00:30~06:30 暂停后台轮询，手动触发与实时 IM 不受限）
  final bool nightSleep;

  const AutoSignConfig({
    this.enabled = false,
    this.chaoxingEnabled = true,
    this.rainEnabled = true,
    this.pollIntervalSec = 180,
    this.scanInactiveCourses = true,
    this.webhookUrl = '',
    this.webhookOnSuccess = true,
    this.webhookOnNeedAction = true,
    this.primaryLocation,
    this.secondaryLocation,
    this.courseLocations = const {},
    this.triangulationEnabled = false,
    this.localFacePath = '',
    this.rainSignMode = 'both',
    this.txMapKey = '',
    this.amapKey = '',
    this.nightSleep = true,
  });

  int get clampedPollInterval => pollIntervalSec.clamp(60, 600);

  String get normalizedRainMode {
    final m = rainSignMode.trim().toLowerCase();
    return const {'app', 'scan', 'both'}.contains(m) ? m : 'both';
  }

  AutoSignConfig copyWith({
    bool? enabled,
    bool? chaoxingEnabled,
    bool? rainEnabled,
    int? pollIntervalSec,
    bool? scanInactiveCourses,
    String? webhookUrl,
    bool? webhookOnSuccess,
    bool? webhookOnNeedAction,
    GeoPoint? primaryLocation,
    bool clearPrimaryLocation = false,
    GeoPoint? secondaryLocation,
    bool clearSecondaryLocation = false,
    Map<String, GeoPoint>? courseLocations,
    bool? triangulationEnabled,
    String? localFacePath,
    String? rainSignMode,
    String? txMapKey,
    String? amapKey,
    bool? nightSleep,
  }) {
    return AutoSignConfig(
      enabled: enabled ?? this.enabled,
      chaoxingEnabled: chaoxingEnabled ?? this.chaoxingEnabled,
      rainEnabled: rainEnabled ?? this.rainEnabled,
      pollIntervalSec: pollIntervalSec ?? this.pollIntervalSec,
      scanInactiveCourses: scanInactiveCourses ?? this.scanInactiveCourses,
      webhookUrl: webhookUrl ?? this.webhookUrl,
      webhookOnSuccess: webhookOnSuccess ?? this.webhookOnSuccess,
      webhookOnNeedAction: webhookOnNeedAction ?? this.webhookOnNeedAction,
      primaryLocation: clearPrimaryLocation
          ? null
          : (primaryLocation ?? this.primaryLocation),
      secondaryLocation: clearSecondaryLocation
          ? null
          : (secondaryLocation ?? this.secondaryLocation),
      courseLocations: courseLocations ?? this.courseLocations,
      triangulationEnabled: triangulationEnabled ?? this.triangulationEnabled,
      localFacePath: localFacePath ?? this.localFacePath,
      rainSignMode: rainSignMode ?? this.rainSignMode,
      txMapKey: txMapKey ?? this.txMapKey,
      amapKey: amapKey ?? this.amapKey,
      nightSleep: nightSleep ?? this.nightSleep,
    );
  }

  Map<String, dynamic> toJson() => {
    'enabled': enabled,
    'chaoxingEnabled': chaoxingEnabled,
    'rainEnabled': rainEnabled,
    'pollIntervalSec': clampedPollInterval,
    'scanInactiveCourses': scanInactiveCourses,
    'webhookUrl': webhookUrl,
    'webhookOnSuccess': webhookOnSuccess,
    'webhookOnNeedAction': webhookOnNeedAction,
    if (primaryLocation != null) 'primaryLocation': primaryLocation!.toJson(),
    if (secondaryLocation != null)
      'secondaryLocation': secondaryLocation!.toJson(),
    'courseLocations': courseLocations.map((k, v) => MapEntry(k, v.toJson())),
    'triangulationEnabled': triangulationEnabled,
    'localFacePath': localFacePath,
    'rainSignMode': normalizedRainMode,
    'txMapKey': txMapKey,
    'amapKey': amapKey,
    'nightSleep': nightSleep,
  };

  factory AutoSignConfig.fromJson(Object? raw) {
    if (raw is! Map) return const AutoSignConfig();
    final map = Map<String, dynamic>.from(raw);
    final rawCourseLocs = map['courseLocations'];
    final courseLocs = <String, GeoPoint>{};
    if (rawCourseLocs is Map) {
      for (final entry in rawCourseLocs.entries) {
        final gp = GeoPoint.fromJson(entry.value);
        if (gp != null && gp.valid) {
          courseLocs[entry.key.toString()] = gp;
        }
      }
    }
    return AutoSignConfig(
      enabled: map['enabled'] == true,
      chaoxingEnabled: map['chaoxingEnabled'] is bool
          ? map['chaoxingEnabled'] as bool
          : true,
      rainEnabled: map['rainEnabled'] is bool
          ? map['rainEnabled'] as bool
          : true,
      pollIntervalSec: (int.tryParse('${map['pollIntervalSec'] ?? 180}') ?? 180)
          .clamp(60, 600),
      scanInactiveCourses: map['scanInactiveCourses'] is bool
          ? map['scanInactiveCourses'] as bool
          : true,
      webhookUrl: (map['webhookUrl'] ?? '').toString(),
      webhookOnSuccess: map['webhookOnSuccess'] is bool
          ? map['webhookOnSuccess'] as bool
          : true,
      webhookOnNeedAction: map['webhookOnNeedAction'] is bool
          ? map['webhookOnNeedAction'] as bool
          : true,
      primaryLocation: GeoPoint.fromJson(map['primaryLocation']),
      secondaryLocation: GeoPoint.fromJson(map['secondaryLocation']),
      courseLocations: courseLocs,
      triangulationEnabled: map['triangulationEnabled'] == true,
      localFacePath: (map['localFacePath'] ?? '').toString(),
      rainSignMode: (map['rainSignMode'] ?? 'both').toString(),
      txMapKey: (map['txMapKey'] ?? '').toString(),
      amapKey: (map['amapKey'] ?? '').toString(),
      nightSleep: map['nightSleep'] is bool ? map['nightSleep'] as bool : true,
    );
  }
}

/// 单条自动签到执行事件
class AutoSignEvent {
  final String id;
  final DateTime time;

  /// cx | rain
  final String platform;
  final String accountName;
  final String accountUid;

  /// signed | already | joined | need_action | failed
  final String status;
  final String title;
  final String detail;

  /// im | poll | manual
  final String trigger;
  final String activeId;

  const AutoSignEvent({
    required this.id,
    required this.time,
    required this.platform,
    required this.accountName,
    this.accountUid = '',
    required this.status,
    required this.title,
    required this.detail,
    required this.trigger,
    required this.activeId,
  });

  Map<String, dynamic> toJson() => {
    'id': id,
    'time': time.toUtc().toIso8601String(),
    'platform': platform,
    'accountName': accountName,
    'accountUid': accountUid,
    'status': status,
    'title': title,
    'detail': detail,
    'trigger': trigger,
    'activeId': activeId,
  };

  factory AutoSignEvent.fromJson(Map<String, dynamic> json) => AutoSignEvent(
    id: (json['id'] ?? '').toString(),
    time: DateTime.tryParse((json['time'] ?? '').toString()) ?? DateTime.now(),
    platform: (json['platform'] ?? 'cx').toString(),
    accountName: (json['accountName'] ?? '').toString(),
    accountUid: (json['accountUid'] ?? '').toString(),
    status: (json['status'] ?? 'failed').toString(),
    title: (json['title'] ?? '').toString(),
    detail: (json['detail'] ?? '').toString(),
    trigger: (json['trigger'] ?? 'poll').toString(),
    activeId: (json['activeId'] ?? '').toString(),
  );
}

class _ActivityTrack {
  int attempts = 0;
  DateTime? nextTryAt;
  bool needActionNotified = false;
  DateTime? rainJoinedUntil;
  bool ended = false;
}

/// 单个账号的轮询健康状态：会话失效时接口不会报 401，只会返回空数据，需要单独跟踪
class _PollHealth {
  DateTime? lastOkAt;
  DateTime? firstFailAt;
  DateTime? lastFailAt;
  String lastError = '';
  int failures = 0;
  bool alerted = false;

  Map<String, dynamic> toJson() => {
    'ok': failures == 0,
    if (lastOkAt != null) 'lastOkAt': lastOkAt!.toUtc().toIso8601String(),
    if (lastFailAt != null) 'lastFailAt': lastFailAt!.toUtc().toIso8601String(),
    'failures': failures,
    if (lastError.isNotEmpty) 'lastError': lastError,
  };
}

typedef AutoSignAlertCallback =
    FutureOr<void> Function({
      required String title,
      required String body,
      required String level,
      required Map<String, dynamic> meta,
    });

/// 学习通二维码签到需要现场扫码时的回调：返回 true 表示已开始从直播画面识别
typedef AutoSignQrNeededCallback =
    Future<bool> Function({
      required HelperAccount account,
      required String activeId,
      required String courseId,
      required String label,
    });

/// 学习通（环信 MSYNC 事件驱动秒签 + 离线收紧兜底轮询）与雨课堂（后台轮询 + App 免扫 + 位置提交）统一自动签到引擎。
/// 100% 纯 Dart，同时驱动客户端本地守护与无头中继 24 小时挂机。
class AutoSignEngine {
  static const _configFile = 'auto-sign-config.json';
  static const _eventsFile = 'auto-sign-events.json';
  static const _signedFile = 'auto-sign-signed.json';
  static const _notifiedFile = 'auto-sign-notified.json';
  static const int maxEvents = 100;
  static const int maxAttempts = 3;
  static const List<int> retryBackoffSec = [60, 180, 600];
  static const Duration rainPollBase = Duration(seconds: 30);
  static const Duration rainJoinedCooldown = Duration(seconds: 45);
  static const Duration cxBlockCooldown = Duration(minutes: 15);
  static const int offlineFallbackPollSec = 45;

  /// 判断当前时刻是否处于深夜休眠窗口（00:30 ~ 06:30）
  static bool isNightSleepWindow(DateTime now) {
    final mins = now.hour * 60 + now.minute;
    return mins >= 30 && mins < 390;
  }

  /// 识别学习通限流 / 临时封禁特征，避免继续高频请求触发更久封禁
  static bool isChaoxingRateLimitError(Object? error) {
    if (error is DioException) {
      final status = error.response?.statusCode;
      if (status == 403 || status == 429) return true;
    }
    final text = '$error'.toLowerCase();
    return text.contains('访问频繁') ||
        text.contains('操作过于频繁') ||
        text.contains('请求频率') ||
        text.contains('系统繁忙') ||
        text.contains('被限制') ||
        text.contains('风控') ||
        text.contains('forbidden');
  }

  final HelperStore helperStore;
  final HeadlessChaoxingClient chaoxing;
  final HeadlessRainClient rain;
  final WebhookNotifier webhook;
  final GeoService geoService;
  final EasemobMsyncClient Function(
    HelperAccount account,
    void Function(List<EasemobActivityEvent> events, bool realtime) onEvents,
  )?
  msyncFactory;
  final AutoSignAlertCallback? onAlert;
  final void Function()? onStateChanged;

  /// 二维码签到时尝试从直播画面识别（中继端注入）
  final AutoSignQrNeededCallback? onQrNeeded;

  /// 账号连续轮询失败超过该时长才告警，避免网络抖动误报
  final Duration healthAlertAfter;

  AutoSignConfig _config = const AutoSignConfig();
  final List<AutoSignEvent> _events = [];
  final Map<String, int> _localSignedMs = {};

  /// 已推送过「需人工干预」的活动，落盘以免中继每次重启都重复告警
  final Map<String, int> _notifiedMs = {};
  final Map<String, _PollHealth> _health = {};
  final Map<String, _ActivityTrack> _tracks = {};
  final Map<String, DateTime> _probeCooldowns = {};
  final Map<String, DateTime> _cxBlockedUntil = {};
  final Map<String, EasemobMsyncClient> _imClients = {};
  final math.Random _rng = math.Random();

  bool _loaded = false;
  bool _running = false;
  bool _cxBusy = false;
  bool _rainBusy = false;
  DateTime? _lastCxPollAt;
  DateTime? _lastRainPollAt;
  Timer? _tickTimer;

  AutoSignEngine({
    required this.helperStore,
    required this.chaoxing,
    required this.rain,
    WebhookNotifier? webhook,
    GeoService? geoService,
    this.msyncFactory,
    this.onAlert,
    this.onStateChanged,
    this.onQrNeeded,
    this.healthAlertAfter = const Duration(minutes: 5),
  }) : webhook = webhook ?? WebhookNotifier(),
       geoService = geoService ?? GeoService();

  AutoSignConfig get config => _config;
  bool get running => _running;
  List<AutoSignEvent> get events => List.unmodifiable(_events);
  Map<String, EasemobMsyncClient> get imClients => Map.unmodifiable(_imClients);

  /// 仅统计 12 小时内且尚未签到的待人工干预数，避免重启后残留幽灵红点
  int get needActionCount {
    final cutoff = DateTime.now().subtract(const Duration(hours: 12));
    return _events.where((e) {
      if (e.status != 'need_action') return false;
      if (e.time.isBefore(cutoff)) return false;
      final key = e.platform == 'rain'
          ? '${e.accountUid}:rain:${e.activeId}'
          : '${e.accountUid}:${e.activeId}';
      return !_localSignedMs.containsKey(key);
    }).length;
  }

  /// 指定学习通账号当前是否处于风控冷却期
  DateTime? chaoxingBlockedUntil(String uid, {DateTime? now}) {
    final until = _cxBlockedUntil[uid];
    if (until == null) return null;
    if ((now ?? DateTime.now()).isAfter(until)) {
      _cxBlockedUntil.remove(uid);
      return null;
    }
    return until;
  }

  /// 是否至少有一个含 IM 凭据的学习通账号且其长连接已离线
  bool get hasOfflineImClient {
    if (_imClients.isEmpty) return true;
    return _imClients.values.any((c) => !c.connected);
  }

  /// 所有 IM 客户端是否均在线（至少有 1 个）
  bool get allImConnected =>
      _imClients.isNotEmpty && _imClients.values.every((c) => c.connected);

  /// IM 在线时按配置周期低频轮询（带 10% 抖动）；IM 离线时自动收紧到 <=45s 避免漏签
  int effectiveChaoxingPollSeconds({AutoSignConfig? cfg}) {
    final c = cfg ?? _config;
    final configured = c.clampedPollInterval;
    if (!allImConnected) {
      return math.min(configured, offlineFallbackPollSec);
    }
    return configured;
  }

  Future<void> load() async {
    if (_loaded) return;
    _config = AutoSignConfig.fromJson(
      await helperStore.store.read(_configFile),
    );
    final rawEvents = await helperStore.store.read(_eventsFile);
    _events.clear();
    if (rawEvents is List) {
      for (final item in rawEvents.whereType<Map>()) {
        _events.add(AutoSignEvent.fromJson(Map<String, dynamic>.from(item)));
      }
    }
    final rawSigned = await helperStore.store.read(_signedFile);
    _localSignedMs.clear();
    if (rawSigned is Map) {
      final cutoff = DateTime.now()
          .subtract(const Duration(days: 7))
          .millisecondsSinceEpoch;
      for (final entry in rawSigned.entries) {
        final ms = int.tryParse('${entry.value}') ?? 0;
        if (ms > cutoff) {
          _localSignedMs[entry.key.toString()] = ms;
        }
      }
    }
    final rawNotified = await helperStore.store.read(_notifiedFile);
    _notifiedMs.clear();
    if (rawNotified is Map) {
      final cutoff = DateTime.now()
          .subtract(const Duration(days: 7))
          .millisecondsSinceEpoch;
      for (final entry in rawNotified.entries) {
        final ms = int.tryParse('${entry.value}') ?? 0;
        if (ms > cutoff) _notifiedMs[entry.key.toString()] = ms;
      }
    }
    _loaded = true;
  }

  Future<void> start() async {
    await load();
    if (!_config.enabled) {
      await stop();
      return;
    }
    _running = true;
    await _syncImClients();
    _tickTimer?.cancel();
    _tickTimer = Timer.periodic(
      const Duration(seconds: 10),
      (_) => unawaited(_tick()),
    );
    onStateChanged?.call();
    unawaited(_tick(forceInitial: true));
  }

  Future<void> stop() async {
    _running = false;
    _tickTimer?.cancel();
    _tickTimer = null;
    for (final client in _imClients.values) {
      await client.stop();
    }
    _imClients.clear();
    onStateChanged?.call();
  }

  /// 更新配置并自动启停/重构 IM 连接
  Future<AutoSignConfig> updateConfig(AutoSignConfig next) async {
    await load();
    _config = next;
    await helperStore.store.write(_configFile, next.toJson());
    if (next.enabled) {
      await start();
    } else {
      await stop();
    }
    onStateChanged?.call();
    return _config;
  }

  /// 当账号列表发生变化时同步调整 IM 长连接守护池
  Future<void> notifyAccountsChanged() async {
    await load();
    if (_running && _config.enabled) {
      await _syncImClients();
      onStateChanged?.call();
    }
  }

  Future<void> clearEvents() async {
    _events.clear();
    await helperStore.store.write(_eventsFile, const <dynamic>[]);
    onStateChanged?.call();
  }

  Future<({bool ok, String detail})> testWebhook([String? overrideUrl]) async {
    await load();
    final target = (overrideUrl ?? _config.webhookUrl).trim();
    return webhook.send(
      url: target,
      title: '工大课堂自动签到 · 测试推送',
      content:
          '如果你收到了这条消息，说明 Webhook 通道（${WebhookNotifier.detectChannelLabel(target)}）配置正常。',
      level: 'info',
    );
  }

  /// 手动立即扫描触发一次
  Future<Map<String, dynamic>> triggerNow({String platform = 'all'}) async {
    await load();
    final runCx = platform == 'all' || platform == 'cx';
    final runRain = platform == 'all' || platform == 'rain';
    Map<String, dynamic>? cxSummary;
    Map<String, dynamic>? rainSummary;
    if (runCx && _config.chaoxingEnabled) {
      cxSummary = await pollChaoxingOnce(trigger: 'manual');
    }
    if (runRain && _config.rainEnabled) {
      rainSummary = await pollRainOnce(trigger: 'manual');
    }
    onStateChanged?.call();
    return {
      if (cxSummary != null) 'cx': cxSummary,
      if (rainSummary != null) 'rain': rainSummary,
    };
  }

  Future<void> _syncImClients() async {
    if (!_running || !_config.enabled || !_config.chaoxingEnabled) {
      for (final c in _imClients.values) {
        await c.stop();
      }
      _imClients.clear();
      return;
    }

    final accounts = await helperStore.accountsFor(HelperPlatform.chaoxing);
    final validImUids = <String>{};
    for (final acc in accounts) {
      final imUser = (acc.imAccount?['userName'] ?? '').trim();
      final imPwd = acc.imAccount?['password'] ?? '';
      if (imUser.isEmpty || imPwd.isEmpty) continue;
      validImUids.add(acc.uid);

      if (!_imClients.containsKey(acc.uid)) {
        late EasemobMsyncClient client;
        if (msyncFactory != null) {
          client = msyncFactory!(acc, (events, realtime) {
            unawaited(onImActivities(acc, events, realtime: realtime));
          });
        } else {
          client = EasemobMsyncClient(
            onActivities: (events, realtime) {
              unawaited(onImActivities(acc, events, realtime: realtime));
            },
          );
        }
        client.onConnectionChanged.listen((_) => onStateChanged?.call());
        _imClients[acc.uid] = client;
        unawaited(client.start(imUser, imPwd));
      }
    }

    final toRemove = _imClients.keys
        .where((uid) => !validImUids.contains(uid))
        .toList();
    for (final uid in toRemove) {
      await _imClients.remove(uid)?.stop();
    }
  }

  Future<void> _tick({bool forceInitial = false}) async {
    if (!_running || !_config.enabled) return;
    final now = DateTime.now();
    if (!forceInitial && _config.nightSleep && isNightSleepWindow(now)) {
      return;
    }

    if (_config.chaoxingEnabled) {
      final intervalSec = effectiveChaoxingPollSeconds();
      final jitteredSec = allImConnected
          ? math.max(
              30,
              (intervalSec * (0.9 + _rng.nextDouble() * 0.2)).round(),
            )
          : intervalSec;
      final due =
          forceInitial ||
          _lastCxPollAt == null ||
          now.difference(_lastCxPollAt!).inSeconds >= jitteredSec;
      if (due && !_cxBusy) {
        unawaited(pollChaoxingOnce(trigger: 'poll'));
      }
    }

    if (_config.rainEnabled) {
      final due =
          forceInitial ||
          _lastRainPollAt == null ||
          now.difference(_lastRainPollAt!) >= rainPollBase;
      if (due && !_rainBusy) {
        unawaited(pollRainOnce(trigger: 'poll'));
      }
    }
  }

  /// 处理来自环信 MSYNC（实时推送或开机漫游补漏）的学习通活动事件
  Future<int> onImActivities(
    HelperAccount account,
    List<EasemobActivityEvent> events, {
    bool realtime = true,
  }) async {
    await load();
    if (!_config.enabled || !_config.chaoxingEnabled) return 0;

    var processed = 0;
    for (final ev in events) {
      if (!ev.isSignActivity) continue;
      final ok = await _handleChaoxingCandidate(
        account,
        activeId: ev.activeId,
        courseId: ev.courseId,
        courseName: ev.courseName,
        title: ev.title,
        activeUrl: ev.url,
        trigger: realtime ? 'im' : 'poll',
      );
      if (ok) processed++;
    }
    onStateChanged?.call();
    return processed;
  }

  /// 扫描所有学习通账号的课程活动并自动执行签到
  Future<Map<String, dynamic>> pollChaoxingOnce({
    String trigger = 'poll',
  }) async {
    if (_cxBusy) return {'skipped': true, 'reason': 'busy'};
    _cxBusy = true;
    _lastCxPollAt = DateTime.now();
    var scanned = 0;
    var handled = 0;

    try {
      final accounts = await helperStore.accountsFor(HelperPlatform.chaoxing);
      for (final account in accounts) {
        final blockedUntil = chaoxingBlockedUntil(account.uid);
        if (blockedUntil != null && trigger != 'manual') {
          continue;
        }
        List<HelperCourse> courses;
        try {
          courses = await chaoxing.courses(
            account,
            includeInactive: _config.scanInactiveCourses,
            strict: true,
          );
          _cxBlockedUntil.remove(account.uid);
        } catch (e) {
          if (isChaoxingRateLimitError(e)) {
            _cxBlockedUntil[account.uid] = DateTime.now().add(cxBlockCooldown);
          }
          await _reportHealth('cx', account, error: _errorText(e));
          continue;
        }
        var failedCourses = 0;
        Object? lastCourseError;
        var hitRateLimit = false;
        for (final course in courses) {
          List<HelperActivity> acts;
          try {
            acts = await chaoxing.activities(
              account,
              courseId: course.courseId,
              classId: course.classId,
              cpi: course.cpi,
            );
          } catch (e) {
            failedCourses++;
            lastCourseError = e;
            if (isChaoxingRateLimitError(e)) {
              _cxBlockedUntil[account.uid] = DateTime.now().add(
                cxBlockCooldown,
              );
              hitRateLimit = true;
              break;
            }
            continue;
          }
          for (final act in acts) {
            if (!act.status) continue;
            if (act.type != 2 && act.type != 74 && act.type != 54) continue;
            scanned++;
            final did = await _handleChaoxingCandidate(
              account,
              activeId: act.id,
              courseId: course.courseId,
              courseName: course.name,
              title: act.name,
              activeUrl: act.url,
              knownSignType: act.signType,
              trigger: trigger,
            );
            if (did) handled++;
          }
        }
        await _reportHealth(
          'cx',
          account,
          error: hitRateLimit
              ? '触发学习通频控，已静默退避 15 分钟：${_errorText(lastCourseError)}'
              : (courses.isNotEmpty && failedCourses == courses.length
                    ? '全部课程的活动列表拉取失败：${_errorText(lastCourseError)}'
                    : null),
        );
      }
    } finally {
      _cxBusy = false;
    }
    onStateChanged?.call();
    return {'scanned': scanned, 'handled': handled};
  }

  Future<bool> _handleChaoxingCandidate(
    HelperAccount account, {
    required String activeId,
    required String courseId,
    required String courseName,
    required String title,
    String activeUrl = '',
    String? knownSignType,
    required String trigger,
  }) async {
    if (activeId.isEmpty) return false;
    final signedKey = '${account.uid}:$activeId';
    if (_localSignedMs.containsKey(signedKey)) return false;

    final track = _tracks.putIfAbsent(signedKey, _ActivityTrack.new);
    if (track.ended) return false;
    final now = DateTime.now();
    if (trigger != 'manual' &&
        track.nextTryAt != null &&
        now.isBefore(track.nextTryAt!)) {
      return false;
    }
    if (trigger != 'manual' && track.attempts >= maxAttempts) {
      return false;
    }

    final label = [
      if (courseName.isNotEmpty) courseName,
      if (title.isNotEmpty) title,
    ].join(' · ');

    final outcome = await chaoxing.signActivity(
      account,
      activeId: activeId,
      courseId: courseId,
      activeUrl: activeUrl,
      knownSignType: knownSignType,
      preferredLocation: _config.courseLocations[courseId],
      primaryLocation: _config.primaryLocation,
      secondaryLocation: _config.secondaryLocation,
      triangulationEnabled: _config.triangulationEnabled,
      isAutoTrigger: trigger != 'manual',
      probeCooldowns: _probeCooldowns,
      geoService: geoService,
      txMapKey: _config.txMapKey,
      amapKey: _config.amapKey,
      localFacePath: _config.localFacePath,
    );

    if (outcome.completed) {
      await _markLocalSigned(signedKey);
      _tracks.remove(signedKey);

      // 若本次位置校准得到带有效语义的新坐标，自动回写进课程位置记忆
      if (outcome.calibrated &&
          courseId.isNotEmpty &&
          outcome.usedLocation != null &&
          outcome.usedLocation!.valid) {
        final updatedLocs = Map<String, GeoPoint>.from(_config.courseLocations);
        updatedLocs[courseId] = outcome.usedLocation!;
        _config = _config.copyWith(courseLocations: updatedLocs);
        await helperStore.store.write(_configFile, _config.toJson());
      }

      await _recordEvent(
        platform: 'cx',
        accountName: account.name,
        accountUid: account.uid,
        status: outcome.status,
        title: label.isEmpty ? '学习通签到' : label,
        detail: outcome.detail,
        trigger: trigger,
        activeId: activeId,
      );
      return true;
    }

    if (outcome.status == 'ended') {
      track.ended = true;
      return false;
    }

    if (outcome.status == 'need_action') {
      if ((!track.needActionNotified && !_notifiedMs.containsKey(signedKey)) ||
          trigger == 'manual') {
        track.needActionNotified = true;
        await _markNotified(signedKey);
        var detail = outcome.detail;
        if (outcome.needs.contains('二维码') && onQrNeeded != null) {
          var watching = false;
          try {
            watching = await onQrNeeded!(
              account: account,
              activeId: activeId,
              courseId: courseId,
              label: label.isEmpty ? '学习通签到' : label,
            );
          } catch (_) {}
          if (watching) {
            detail = '$detail；中继正在从 PPT 直播画面识别二维码，签上后会再通知';
          }
        }
        await _recordEvent(
          platform: 'cx',
          accountName: account.name,
          accountUid: account.uid,
          status: 'need_action',
          title: label.isEmpty ? '学习通签到' : label,
          detail: detail,
          trigger: trigger,
          activeId: activeId,
        );
      }
      return false;
    }

    track.attempts++;
    final backoffIdx = math.min(track.attempts - 1, retryBackoffSec.length - 1);
    track.nextTryAt = now.add(Duration(seconds: retryBackoffSec[backoffIdx]));
    await _recordEvent(
      platform: 'cx',
      accountName: account.name,
      accountUid: account.uid,
      status: 'failed',
      title: label.isEmpty ? '学习通签到' : label,
      detail: outcome.detail,
      trigger: trigger,
      activeId: activeId,
    );
    return false;
  }

  /// 扫描所有雨课堂账号正在进行的课堂并执行签到判定
  Future<Map<String, dynamic>> pollRainOnce({String trigger = 'poll'}) async {
    if (_rainBusy) return {'skipped': true, 'reason': 'busy'};
    _rainBusy = true;
    _lastRainPollAt = DateTime.now();
    var scanned = 0;
    var handled = 0;

    try {
      final accounts = await helperStore.accountsFor(
        HelperPlatform.rainClassroom,
      );
      for (final account in accounts) {
        List<dynamic> lessons;
        try {
          lessons = await rain.onLesson(account, strict: true);
        } catch (e) {
          await _reportHealth('rain', account, error: _errorText(e));
          continue;
        }
        await _reportHealth('rain', account);
        for (final raw in lessons.whereType<Map>()) {
          final lessonId = (raw['lessonId'] ?? '').toString();
          if (lessonId.isEmpty) continue;
          scanned++;
          final classroomId = (raw['classroomId'] ?? '').toString();
          final courseName =
              (raw['courseName'] ?? raw['classroomName'] ?? '雨课堂').toString();
          final signedKey = '${account.uid}:rain:$lessonId';
          if (_localSignedMs.containsKey(signedKey)) continue;

          final track = _tracks.putIfAbsent(signedKey, _ActivityTrack.new);
          if (track.ended) continue;
          final now = DateTime.now();
          if (trigger != 'manual' &&
              track.rainJoinedUntil != null &&
              now.isBefore(track.rainJoinedUntil!)) {
            continue;
          }
          if (trigger != 'manual' &&
              track.nextTryAt != null &&
              now.isBefore(track.nextTryAt!)) {
            continue;
          }

          final fallback =
              _config.primaryLocation != null && _config.primaryLocation!.valid
              ? (
                  lat: _config.primaryLocation!.lat,
                  lng: _config.primaryLocation!.lng,
                  address: _config.primaryLocation!.address,
                )
              : null;

          final res = await rain.signinFull(
            account,
            lessonId: lessonId,
            classroomId: classroomId,
            mode: _config.normalizedRainMode,
            fallbackLocation: fallback,
          );

          if (res.completed) {
            await _markLocalSigned(signedKey);
            _tracks.remove(signedKey);
            handled++;
            await _recordEvent(
              platform: 'rain',
              accountName: account.name,
              accountUid: account.uid,
              status: res.status == 'already' ? 'already' : 'signed',
              title: courseName,
              detail: res.detail,
              trigger: trigger,
              activeId: lessonId,
            );
          } else if (res.status == 'joined') {
            final firstJoined = track.rainJoinedUntil == null;
            track.rainJoinedUntil = now.add(rainJoinedCooldown);
            if (firstJoined || trigger == 'manual') {
              await _recordEvent(
                platform: 'rain',
                accountName: account.name,
                accountUid: account.uid,
                status: 'joined',
                title: courseName,
                detail: res.detail,
                trigger: trigger,
                activeId: lessonId,
              );
            }
          } else if (res.status == 'ended') {
            track.ended = true;
          } else if (res.needsAction) {
            if ((!track.needActionNotified &&
                    !_notifiedMs.containsKey(signedKey)) ||
                trigger == 'manual') {
              track.needActionNotified = true;
              await _markNotified(signedKey);
              await _recordEvent(
                platform: 'rain',
                accountName: account.name,
                accountUid: account.uid,
                status: 'need_action',
                title: courseName,
                detail: res.detail,
                trigger: trigger,
                activeId: lessonId,
              );
            }
          } else {
            track.attempts++;
            final backoffIdx = math.min(
              track.attempts - 1,
              retryBackoffSec.length - 1,
            );
            track.nextTryAt = now.add(
              Duration(seconds: retryBackoffSec[backoffIdx]),
            );
            await _recordEvent(
              platform: 'rain',
              accountName: account.name,
              accountUid: account.uid,
              status: 'failed',
              title: courseName,
              detail: res.detail,
              trigger: trigger,
              activeId: lessonId,
            );
          }
        }
      }
    } finally {
      _rainBusy = false;
    }
    onStateChanged?.call();
    return {'scanned': scanned, 'handled': handled};
  }

  Future<void> _markLocalSigned(String key) async {
    _localSignedMs[key] = DateTime.now().millisecondsSinceEpoch;
    await helperStore.store.write(_signedFile, _localSignedMs);
  }

  /// 外部通道（直播画面扫码）签上或放弃某个学习通活动后写入事件；签上时同时推送成功通知
  Future<void> recordExternalResult({
    required HelperAccount account,
    required String activeId,
    required bool signed,
    required String label,
    required String detail,
  }) async {
    await load();
    final key = '${account.uid}:$activeId';
    if (signed) {
      await _markLocalSigned(key);
      _tracks.remove(key);
    }
    await _recordEvent(
      platform: 'cx',
      accountName: account.name,
      accountUid: account.uid,
      status: signed ? 'signed' : 'failed',
      title: label,
      detail: detail,
      trigger: 'live',
      activeId: activeId,
    );
  }

  Future<void> _markNotified(String key) async {
    _notifiedMs[key] = DateTime.now().millisecondsSinceEpoch;
    await helperStore.store.write(_notifiedFile, _notifiedMs);
  }

  static String _errorText(Object? e) {
    final text = '$e'.replaceAll(RegExp(r'\s+'), ' ').trim();
    final cleaned = text.startsWith('Bad state: ') ? text.substring(11) : text;
    return cleaned.length > 200 ? '${cleaned.substring(0, 200)}...' : cleaned;
  }

  /// 记录账号一次轮询结果；连续失败超过 [healthAlertAfter] 时告警一次，恢复后重置
  Future<void> _reportHealth(
    String platform,
    HelperAccount account, {
    String? error,
  }) async {
    final h = _health.putIfAbsent('$platform:${account.uid}', _PollHealth.new);
    final now = DateTime.now();
    if (error == null) {
      h
        ..lastOkAt = now
        ..failures = 0
        ..firstFailAt = null
        ..lastError = ''
        ..alerted = false;
      return;
    }
    h
      ..failures += 1
      ..firstFailAt ??= now
      ..lastFailAt = now
      ..lastError = error;
    if (h.alerted ||
        h.failures < 2 ||
        now.difference(h.firstFailAt!) < healthAlertAfter) {
      return;
    }
    h.alerted = true;
    final label = platform == 'rain' ? '雨课堂' : '学习通';
    await _recordEvent(
      platform: platform,
      accountName: account.name,
      accountUid: account.uid,
      status: 'need_action',
      title: '$label 账号轮询持续失败，自动签到已暂停',
      detail: '$error。请在客户端「课堂助手」重新登录该账号',
      trigger: 'poll',
      activeId: '',
    );
  }

  Map<String, dynamic> _healthPayload(String platform, DateTime? lastPollAt) {
    final prefix = '$platform:';
    return {
      if (lastPollAt != null)
        'lastPollAt': lastPollAt.toUtc().toIso8601String(),
      'accounts': {
        for (final e in _health.entries)
          if (e.key.startsWith(prefix))
            e.key.substring(prefix.length): e.value.toJson(),
      },
    };
  }

  Future<void> _recordEvent({
    required String platform,
    required String accountName,
    required String accountUid,
    required String status,
    required String title,
    required String detail,
    required String trigger,
    required String activeId,
  }) async {
    final ev = AutoSignEvent(
      id: nonce(),
      time: DateTime.now(),
      platform: platform,
      accountName: accountName,
      accountUid: accountUid,
      status: status,
      title: title,
      detail: detail,
      trigger: trigger,
      activeId: activeId,
    );
    _events.insert(0, ev);
    if (_events.length > maxEvents) {
      _events.removeRange(maxEvents, _events.length);
    }
    await helperStore.store.write(
      _eventsFile,
      _events.map((e) => e.toJson()).toList(),
    );

    final isSuccess = status == 'signed';
    final isNeedAction = status == 'need_action';
    if (isSuccess || isNeedAction) {
      final platLabel = platform == 'rain' ? '雨课堂' : '学习通';
      final alertTitle = isNeedAction
          ? '[$platLabel] 需人工干预：$title'
          : '[$platLabel] 自动签到成功：$title';
      final alertBody = '账号：$accountName · $detail';
      final level = isNeedAction ? 'warn' : 'info';

      if (onAlert != null) {
        try {
          await onAlert!(
            title: alertTitle,
            body: alertBody,
            level: level,
            meta: {
              'platform': platform,
              'status': status,
              'activeId': activeId,
              'accountUid': accountUid,
            },
          );
        } catch (_) {}
      }

      final sendHook =
          _config.webhookUrl.trim().isNotEmpty &&
          ((isSuccess && _config.webhookOnSuccess) ||
              (isNeedAction && _config.webhookOnNeedAction));
      if (sendHook) {
        unawaited(
          webhook.send(
            url: _config.webhookUrl,
            title: alertTitle,
            content: alertBody,
            level: level,
          ),
        );
      }
    }
    onStateChanged?.call();
  }

  Map<String, dynamic> statusPayload() => {
    'running': _running,
    'enabled': _config.enabled,
    'allImConnected': allImConnected,
    'effectiveChaoxingPollSec': effectiveChaoxingPollSeconds(),
    'needActionCount': needActionCount,
    'cxBlockedUntil': {
      for (final e in _cxBlockedUntil.entries)
        if (e.value.isAfter(DateTime.now()))
          e.key: e.value.toUtc().toIso8601String(),
    },
    'imClients': _imClients.map(
      (uid, client) => MapEntry(uid, client.statusPayload()),
    ),
    'health': {
      'cx': _healthPayload('cx', _lastCxPollAt),
      'rain': _healthPayload('rain', _lastRainPollAt),
    },
    'config': _config.toJson(),
    'events': _events.map((e) => e.toJson()).toList(),
  };
}
