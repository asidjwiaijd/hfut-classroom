import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cookie_jar/cookie_jar.dart';
import 'package:dio/dio.dart';
import 'package:dio_cookie_manager/dio_cookie_manager.dart';
import 'package:encrypt/encrypt.dart' as aes;
import 'package:flutter/foundation.dart';
import 'package:html/parser.dart' as html_parser;

import '../models/jw_models.dart';
import 'campus_time.dart';
import 'webvpn_codec.dart';

/// 合肥工业大学教务系统（eams5-student + 多源教务通知 + 会话探活）客户端。
/// 完整移植 HFUTone `src/jwapi.py` / `src/jwnews.py` / `src/jwschedule.py`。
class JwService extends ChangeNotifier {
  static const String casOrigin = 'https://cas.hfut.edu.cn';
  static const String jxglstuBase = 'http://jxglstu.hfut.edu.cn/eams5-student';
  static const String webVpnCasService =
      'https://webvpn.hfut.edu.cn/login?cas_login=true';

  static const List<(String, String)> jwcCategories = [
    ('tzgg/jxbzl', '教学布置'),
    ('tzgg/cxcyl', '创新创业'),
    ('tzgg/qt', '其他通知'),
    ('wdxz', '文档下载'),
  ];

  static const List<(String, String)> xcjwbCategories = [
    ('714', '通知公告'),
    ('1177', '教学安排'),
    ('1178', '考试信息'),
    ('1179', '学籍管理'),
    ('1183', '创新创业'),
    ('1184', '学科竞赛'),
    ('573', '新闻公告'),
    ('1180', '校历'),
  ];

  final Dio _dio;
  final CookieJar _cookies;
  final File? _cacheFile;

  String username = '';
  String _password = '';
  bool useWebVpn = false;
  String studentId = '';
  String bizTypeId = '2';
  int layoutId = 0;
  String layoutName = '';
  int semesterId = JwScheduleUtils.guessCurrentSemesterId();
  String week1Monday = '';

  /// 首页「当前学期」状态：浏览其他学期时不能覆盖。
  int currentSemesterId = JwScheduleUtils.guessCurrentSemesterId();
  String currentWeek1Monday = '';
  List<JwSemester> semesters = JwScheduleUtils.recentSemesters();
  List<JwLayoutUnit> layout = List.of(defaultHfutLayout);
  List<JwCourse> courses = [];
  List<JwCourse> currentCourses = [];
  List<JwExam> exams = [];
  JwProgram program = const JwProgram();
  JwProfile profile = const JwProfile();

  bool busy = false;
  String statusMessage = '';
  String lastError = '';
  DateTime? updatedAt;
  bool? lastProbeOk;
  DateTime? lastProbeAt;
  bool needsCaptcha = false;
  Uint8List? captchaImage;
  Map<String, String> _pendingCasHidden = {};
  String _pendingCasKey = '';
  String _pendingCasLoginUrl = '';
  bool _casFormPosted = false;
  Timer? _keepAliveTimer;

  JwService({Dio? dio, CookieJar? cookies, File? cacheFile})
    : _cookies = cookies ?? CookieJar(),
      _cacheFile = cacheFile,
      _dio =
          dio ??
          Dio(
            BaseOptions(
              connectTimeout: const Duration(seconds: 12),
              receiveTimeout: const Duration(seconds: 22),
              followRedirects: false,
              validateStatus: (s) => s != null && s < 500,
              headers: const {
                'User-Agent':
                    'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
                    '(KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36',
              },
            ),
          ) {
    if (dio == null) {
      _dio.interceptors.add(CookieManager(_cookies));
    }
  }

  String get _baseUrl =>
      useWebVpn ? WebVpnCodec.toWebVpn(jxglstuBase) : jxglstuBase;

  int get currentWeek => JwScheduleUtils.computeWeekIndex(currentWeek1Monday);
  int get displayWeek => JwScheduleUtils.computeWeekIndex(week1Monday);

  List<JwExam> get upcomingExams {
    final list = exams.where((e) {
      final d = e.daysLeft();
      return d != null && d >= 0;
    }).toList();
    list.sort((a, b) => (a.daysLeft() ?? 9999).compareTo(b.daysLeft() ?? 9999));
    return list;
  }

  JwExam? get nextExam => upcomingExams.isEmpty ? null : upcomingExams.first;

  List<JwCourse> todayCourses([DateTime? now]) {
    final dt = now ?? campusNow();
    final wk = JwScheduleUtils.computeWeekIndex(currentWeek1Monday, dt);
    final dow = dt.weekday;
    final list = currentCourses
        .where((c) => c.weekday == dow && c.activeInWeek(wk))
        .toList();
    list.sort((a, b) => a.startUnit.compareTo(b.startUnit));
    return list;
  }

  /// 启动 12 分钟定时教务探活保活
  void startKeepAlive() {
    _keepAliveTimer?.cancel();
    _keepAliveTimer = Timer.periodic(const Duration(minutes: 12), (_) {
      if (studentId.isNotEmpty || username.isNotEmpty) {
        unawaited(probeAlive());
      }
    });
  }

  void stopKeepAlive() {
    _keepAliveTimer?.cancel();
    _keepAliveTimer = null;
  }

  @override
  void dispose() {
    _keepAliveTimer?.cancel();
    super.dispose();
  }

  Future<void> loadCache() async {
    final f = _cacheFile;
    if (f == null || !await f.exists()) return;
    try {
      final raw = jsonDecode(await f.readAsString());
      if (raw is! Map) return;
      username = (raw['username'] ?? '').toString();
      useWebVpn = raw['useWebVpn'] == true;
      studentId = (raw['studentId'] ?? '').toString();
      bizTypeId = (raw['bizTypeId'] ?? '2').toString();
      layoutId = int.tryParse('${raw['layoutId'] ?? 0}') ?? 0;
      layoutName = (raw['layoutName'] ?? '').toString();
      semesterId =
          int.tryParse('${raw['semesterId'] ?? 0}') ??
          JwScheduleUtils.guessCurrentSemesterId();
      week1Monday = (raw['week1Monday'] ?? '').toString();
      currentSemesterId =
          int.tryParse('${raw['currentSemesterId'] ?? semesterId}') ??
          semesterId;
      currentWeek1Monday = (raw['currentWeek1Monday'] ?? week1Monday)
          .toString();
      if (raw['semesters'] is List && (raw['semesters'] as List).isNotEmpty) {
        semesters = (raw['semesters'] as List)
            .whereType<Map>()
            .map((e) => JwSemester.fromJson(Map<String, dynamic>.from(e)))
            .toList();
      }
      if (raw['layout'] is List && (raw['layout'] as List).isNotEmpty) {
        layout = (raw['layout'] as List)
            .whereType<Map>()
            .map((e) => JwLayoutUnit.fromJson(Map<String, dynamic>.from(e)))
            .toList();
      }
      if (raw['courses'] is List) {
        courses = (raw['courses'] as List)
            .whereType<Map>()
            .map((e) => JwCourse.fromJson(Map<String, dynamic>.from(e)))
            .toList();
      }
      currentCourses = raw['currentCourses'] is List
          ? (raw['currentCourses'] as List)
                .whereType<Map>()
                .map((e) => JwCourse.fromJson(Map<String, dynamic>.from(e)))
                .toList()
          : List<JwCourse>.from(courses);
      if (raw['exams'] is List) {
        exams = (raw['exams'] as List)
            .whereType<Map>()
            .map((e) => JwExam.fromJson(Map<String, dynamic>.from(e)))
            .toList();
      }
      if (raw['program'] is Map) {
        program = JwProgram.fromJson(
          Map<String, dynamic>.from(raw['program'] as Map),
        );
      }
      if (raw['profile'] is Map) {
        profile = JwProfile.fromJson(
          Map<String, dynamic>.from(raw['profile'] as Map),
        );
      }
      final ts = (raw['updatedAt'] ?? '').toString();
      if (ts.isNotEmpty) updatedAt = DateTime.tryParse(ts);
      notifyListeners();
    } catch (_) {}
  }

  Future<void> saveCache() async {
    final f = _cacheFile;
    if (f == null) return;
    try {
      await f.parent.create(recursive: true);
      final payload = {
        'username': username,
        'useWebVpn': useWebVpn,
        'studentId': studentId,
        'bizTypeId': bizTypeId,
        'layoutId': layoutId,
        'layoutName': layoutName,
        'semesterId': semesterId,
        'week1Monday': week1Monday,
        'currentSemesterId': currentSemesterId,
        'currentWeek1Monday': currentWeek1Monday,
        'semesters': semesters.map((e) => e.toJson()).toList(),
        'layout': layout.map((e) => e.toJson()).toList(),
        'courses': courses.map((e) => e.toJson()).toList(),
        'currentCourses': currentCourses.map((e) => e.toJson()).toList(),
        'exams': exams.map((e) => e.toJson()).toList(),
        'program': program.toJson(),
        'profile': profile.toJson(),
        if (updatedAt != null) 'updatedAt': updatedAt!.toIso8601String(),
      };
      await f.writeAsString(jsonEncode(payload));
    } catch (_) {}
  }

  String get savedPassword => _password;
  bool get hasPassword => _password.isNotEmpty;

  void loadSavedPassword(String password) {
    if (password.isNotEmpty) _password = password;
  }

  void setCredentials(String user, String password, {bool? webVpn}) {
    username = user.trim();
    if (password.isNotEmpty) _password = password;
    if (webVpn != null) useWebVpn = webVpn;
    _resetCasForm();
    unawaited(saveCache());
    notifyListeners();
  }

  /// 丢弃上一次 CAS 登录页的一次性表单（execution 等），下次必须重新拉取。
  void _resetCasForm() {
    _pendingCasHidden = {};
    _pendingCasKey = '';
    _pendingCasLoginUrl = '';
    _casFormPosted = false;
  }

  /// CAS 统一身份认证登录（支持图形验证码与 WebVPN）
  Future<bool> login({String captcha = ''}) async {
    if (username.isEmpty || _password.isEmpty) {
      lastError = '请先填写学号和统一身份认证密码';
      notifyListeners();
      return false;
    }
    busy = true;
    lastError = '';
    statusMessage = '正在连接工大统一身份认证…';
    notifyListeners();
    try {
      final serviceUrl = useWebVpn
          ? webVpnCasService
          : '$jxglstuBase/neusoft-sso/login';
      final casBase = useWebVpn
          ? WebVpnCodec.toWebVpn(casOrigin).replaceAll(RegExp(r'/$'), '')
          : casOrigin;

      if (captcha.trim().isEmpty ||
          _pendingCasHidden.isEmpty ||
          _casFormPosted) {
        // 上一次已经提交过表单（哪怕失败），execution 令牌已被消耗，
        // 必须重新 GET 登录页拿新令牌，否则验证码重试永远失败。
        _resetCasForm();
        final loginUrl =
            '$casBase/cas/login?service=${Uri.encodeQueryComponent(serviceUrl)}';
        final initResp = await _dio.get<String>(
          loginUrl,
          options: Options(responseType: ResponseType.plain),
        );
        final initHtml = initResp.data ?? '';
        _pendingCasLoginUrl = loginUrl;
        _pendingCasHidden = _extractHiddenInputs(initHtml);

        // 读取 LOGIN_FLAVORING 加密盐（优先 Cookie，再 checkInitParams）
        var salt = await _readCookie(Uri.parse(loginUrl), 'LOGIN_FLAVORING');
        if (salt.isEmpty) {
          try {
            await _dio.get<dynamic>('$casBase/cas/checkInitParams');
            salt = await _readCookie(Uri.parse(loginUrl), 'LOGIN_FLAVORING');
          } catch (_) {}
        }
        _pendingCasKey = salt;

        // 探测是否需要图形验证码
        final needCap =
            initHtml.contains('vercode') &&
            (initHtml.contains('captcha') || initHtml.contains('验证码'));
        if (needCap && captcha.trim().isEmpty) {
          await refreshCaptcha(casBase: casBase, referer: loginUrl);
          if (captchaImage != null && captchaImage!.isNotEmpty) {
            needsCaptcha = true;
            statusMessage = '请输入图形验证码后继续登录';
            return false;
          }
        }
      }

      final encPwd = _pendingCasKey.length == 16
          ? encryptCasPassword(_password, _pendingCasKey)
          : _password;
      final form = <String, String>{
        ..._pendingCasHidden,
        'username': username,
        'password': encPwd,
        if (captcha.trim().isNotEmpty) 'capcha': captcha.trim(),
      };

      _casFormPosted = true;
      var resp = await _dio.post<String>(
        _pendingCasLoginUrl,
        data: form,
        options: Options(
          contentType: Headers.formUrlEncodedContentType,
          responseType: ResponseType.plain,
        ),
      );
      var currentUrl = _pendingCasLoginUrl;
      for (var hop = 0; hop < 10; hop++) {
        final code = resp.statusCode ?? 0;
        final loc = resp.headers.value('location') ?? '';
        if (code >= 300 && code < 400 && loc.isNotEmpty) {
          currentUrl = Uri.parse(currentUrl).resolve(loc).toString();
          resp = await _dio.get<String>(
            currentUrl,
            options: Options(responseType: ResponseType.plain),
          );
          continue;
        }
        break;
      }

      final body = resp.data ?? '';
      if (currentUrl.contains('/cas/login') || looksLikeLoginPage(body)) {
        if (body.contains('验证码') || body.contains('vercode')) {
          needsCaptcha = true;
          await refreshCaptcha(casBase: casBase, referer: _pendingCasLoginUrl);
          lastError = '验证码错误或需要输入图形验证码';
        } else {
          lastError = '统一身份认证失败，请检查学号或密码';
        }
        _resetCasForm();
        return false;
      }

      needsCaptcha = false;
      captchaImage = null;
      _resetCasForm();
      lastProbeOk = true;
      lastProbeAt = DateTime.now();
      statusMessage = '教务登录成功';
      await saveCache();
      return true;
    } catch (e) {
      lastError = '教务登录异常：$e';
      _resetCasForm();
      return false;
    } finally {
      busy = false;
      notifyListeners();
    }
  }

  Future<void> refreshCaptcha({String? casBase, String? referer}) async {
    try {
      final base =
          casBase ??
          (useWebVpn
              ? WebVpnCodec.toWebVpn(casOrigin).replaceAll(RegExp(r'/$'), '')
              : casOrigin);
      final resp = await _dio.get<List<int>>(
        '$base/cas/vercode?t=${DateTime.now().millisecondsSinceEpoch}',
        options: Options(
          responseType: ResponseType.bytes,
          headers: {if (referer != null) 'Referer': referer},
        ),
      );
      if (resp.data != null && resp.data!.length > 64) {
        captchaImage = Uint8List.fromList(resp.data!);
        notifyListeners();
      }
    } catch (_) {}
  }

  /// 教务会话探活保活：访问课表 info 页判断是否掉线，掉线且已存密码则自动静默续期
  Future<bool?> probeAlive() async {
    try {
      final path = studentId.isNotEmpty
          ? '/for-std/course-table/info/$studentId'
          : '/for-std/course-table';
      final resp = await _dio.get<String>(
        '$_baseUrl$path',
        options: Options(responseType: ResponseType.plain),
      );
      final code = resp.statusCode ?? 0;
      final loc = (resp.headers.value('location') ?? '').toLowerCase();
      final body = resp.data ?? '';
      final isLogin =
          loc.contains('cas.hfut.edu.cn') ||
          loc.contains('/cas/login') ||
          loc.contains('/eams5-student/login') ||
          looksLikeLoginPage(body);
      final alive =
          !isLogin && (code == 200 || loc.contains('/course-table/info/'));
      lastProbeOk = alive;
      lastProbeAt = DateTime.now();
      notifyListeners();
      return alive;
    } catch (_) {
      lastProbeAt = DateTime.now();
      notifyListeners();
      return null;
    }
  }

  /// 同步全部教务数据（课表 + 考试 + 培养方案 + 学籍档案）
  Future<bool> syncAll({int? targetSemesterId}) async {
    if (busy) return false;
    busy = true;
    lastError = '';
    statusMessage = '正在同步教务课表与考试安排…';
    notifyListeners();
    try {
      final alive = await probeAlive();
      if (alive != true) {
        if (_password.isEmpty) {
          lastError = '教务会话未登录或已过期，请点击「统一认证账号」登录';
          return false;
        }
        final ok = await login();
        if (!ok) return false;
      }

      await _ensureStudentMeta();
      final targetSem = targetSemesterId ?? currentSemesterId;
      // 只有同步「当前学期」才更新首页周次；浏览历史学期不能污染今日课程。
      final updateCurrent = targetSem == currentSemesterId;
      await fetchTimetable(semester: targetSem, updateCurrent: updateCurrent);
      await fetchExams();
      await fetchProfile();
      await fetchProgram();
      updatedAt = DateTime.now();
      statusMessage = '教务同步完成（${courses.length} 门课 · ${exams.length} 场考试）';
      await saveCache();
      return true;
    } catch (e) {
      lastError = '教务同步失败：$e';
      return false;
    } finally {
      busy = false;
      notifyListeners();
    }
  }

  Future<void> _ensureStudentMeta() async {
    if (studentId.isEmpty) {
      var curUrl = '$_baseUrl/for-std/course-table';
      for (var hop = 0; hop < 8; hop++) {
        final resp = await _dio.get<String>(
          curUrl,
          options: Options(responseType: ResponseType.plain),
        );
        final loc = resp.headers.value('location') ?? '';
        final body = resp.data ?? '';
        for (final cand in [loc, curUrl, body]) {
          final m = RegExp(r'/course-table/info/(\d+)').firstMatch(cand);
          if (m != null) {
            studentId = m.group(1)!;
            break;
          }
        }
        if (studentId.isNotEmpty) break;
        final code = resp.statusCode ?? 0;
        if (code >= 300 && code < 400 && loc.isNotEmpty) {
          curUrl = Uri.parse(curUrl).resolve(loc).toString();
          continue;
        }
        break;
      }
      if (studentId.isEmpty) {
        throw StateError('未能解析教务 studentId，请重新登录统一认证');
      }
    }

    final infoResp = await _dio.get<String>(
      '$_baseUrl/for-std/course-table/info/$studentId',
      options: Options(responseType: ResponseType.plain),
    );
    final html = infoResp.data ?? '';
    if (looksLikeLoginPage(html)) {
      throw StateError('教务会话已过期，请重新认证');
    }
    final mBiz = RegExp(
      r'bizTypeId\s*[:=]\s*["'
      "'"
      r']?(\d+)',
    ).firstMatch(html);
    if (mBiz != null) bizTypeId = mBiz.group(1)!;
    final mLay = RegExp(
      r'timeTableLayoutId\s*[:=]\s*["'
      "'"
      r']?(\d+)',
    ).firstMatch(html);
    if (mLay != null) layoutId = int.tryParse(mLay.group(1)!) ?? layoutId;

    final semMatches = RegExp(
      r'<option[^>]*value=["'
      "'"
      r'](\d{3,4})["'
      "'"
      r'][^>]*>([^<]+)</option>',
    ).allMatches(html);
    final parsedSems = <JwSemester>[];
    for (final m in semMatches) {
      final sid = m.group(1)!;
      if (sid.endsWith('4')) {
        parsedSems.add(
          JwSemester(id: int.parse(sid), name: m.group(2)!.trim()),
        );
      }
    }
    if (parsedSems.isNotEmpty) semesters = parsedSems;
    // 教务页的 selected option 才是当前学期的权威来源；只靠本地日期猜测
    // 在开学前/假期会猜错，导致首页周次一直按错误学期计算。
    final selectedSemesterId = _selectedSemesterId(html);
    if (selectedSemesterId != null) {
      currentSemesterId = selectedSemesterId;
    }
  }

  Future<void> fetchTimetable({
    int? semester,
    bool updateCurrent = false,
  }) async {
    final targetSem = semester ?? semesterId;
    final dataResp = await _dio.get<dynamic>(
      '$_baseUrl/for-std/course-table/get-data',
      queryParameters: {
        'bizTypeId': bizTypeId,
        'semesterId': targetSem,
        'dataId': studentId,
      },
    );
    final d3 = _asMap(dataResp.data);
    final lessonIds = d3?['lessonIds'];
    if (lessonIds is! List) {
      throw StateError('课表 get-data 未返回 lessonIds');
    }

    var parsedCourses = <JwCourse>[];
    var parsedWeek1 = '';
    if (lessonIds.isNotEmpty) {
      final datumResp = await _dio.post<dynamic>(
        '$_baseUrl/ws/schedule-table/datum',
        data: {
          'lessonIds': lessonIds,
          'studentId': int.tryParse(studentId) ?? studentId,
          'weekIndex': '',
        },
      );
      final d4 = _asMap(datumResp.data);
      if (d4 != null) {
        parsedCourses = parseDatumJson(d4);
        parsedWeek1 = extractWeek1Monday(d4);
      }
    }

    // 解析为空时不能把界面标签改成新学期，也不能破坏旧课表。
    if (parsedCourses.isEmpty) {
      throw StateError('该学期课表为空或解析失败');
    }

    if (layoutId > 0) {
      try {
        final layResp = await _dio.post<dynamic>(
          '$_baseUrl/ws/schedule-table/timetable-layout',
          data: {'timeTableLayoutId': layoutId},
        );
        final layMap = _asMap(layResp.data);
        if (layMap != null) {
          final units = parseLayoutJson(layMap);
          if (units.isNotEmpty) layout = units;
          final nm = (layMap['result']?['nameZh'] ?? layMap['nameZh'] ?? '')
              .toString()
              .trim();
          if (nm.isNotEmpty) layoutName = nm;
        }
      } catch (_) {}
    }

    courses = parsedCourses;
    week1Monday = parsedWeek1.isNotEmpty ? parsedWeek1 : '';
    semesterId = targetSem;
    if (updateCurrent) {
      currentSemesterId = targetSem;
      currentWeek1Monday = parsedWeek1.isNotEmpty
          ? parsedWeek1
          : currentWeek1Monday;
      currentCourses = List<JwCourse>.from(parsedCourses);
    }
    if (!semesters.any((s) => s.id == targetSem)) {
      semesters = JwScheduleUtils.recentSemesters(targetSem);
    }
    notifyListeners();
  }

  Future<void> fetchExams() async {
    final resp = await _dio.get<String>(
      '$_baseUrl/for-std/exam-arrange/info/$studentId',
      options: Options(responseType: ResponseType.plain),
    );
    final text = resp.data ?? '';
    if (looksLikeLoginPage(text)) return;
    final parsed = parseExamsHtml(text);
    if (parsed.isNotEmpty || exams.isEmpty) {
      exams = parsed;
      notifyListeners();
    }
  }

  Future<void> fetchProfile() async {
    final resp = await _dio.get<String>(
      '$_baseUrl/for-std/student-info/info/$studentId',
      options: Options(responseType: ResponseType.plain),
    );
    final text = resp.data ?? '';
    if (looksLikeLoginPage(text)) return;
    final parsed = parseProfileHtml(text);
    if (!parsed.isEmpty) {
      profile = parsed;
      notifyListeners();
    }
  }

  Future<void> fetchProgram() async {
    try {
      final resp = await _dio.get<dynamic>(
        '$_baseUrl/ws/program-completion-preview/json/$studentId',
      );
      final parsed = parseProgramJson(resp.data);
      if (parsed.modules.isNotEmpty || parsed.requiredCredits > 0) {
        program = parsed;
        notifyListeners();
      }
    } catch (_) {}
  }

  /// 多源拉取工大通知公告（本校教务处 / 宣城教务处 / 宣城总站 / 全校搜索）
  Future<JwNewsResult> fetchNews({
    String source = 'jwc',
    String category = '',
    int page = 1,
    String keyword = '',
  }) async {
    final src = source.trim().toLowerCase();
    final pg = page < 1 ? 1 : page;
    final kw = keyword.trim();
    try {
      String url;
      String baseUrl;
      Response<String> resp;
      if (kw.isNotEmpty || src == 'search') {
        baseUrl = 'https://news.hfut.edu.cn/';
        url = '${baseUrl}zq_search.jsp?wbtreeid=1137';
        resp = await _dio.post<String>(
          url,
          data: {'sitenewskeycode': kw, 'currentnum': '$pg'},
          options: Options(
            contentType: Headers.formUrlEncodedContentType,
            responseType: ResponseType.plain,
          ),
        );
      } else if (src == 'xc') {
        baseUrl = 'https://xc.hfut.edu.cn/';
        url = pg > 1 ? '${baseUrl}1955/list$pg.htm' : '${baseUrl}1955/list.htm';
        resp = await _dio.get<String>(
          url,
          options: Options(responseType: ResponseType.plain),
        );
      } else if (src == 'xcjwb') {
        final cat = RegExp(r'^\d+$').hasMatch(category.trim())
            ? category.trim()
            : '714';
        baseUrl = 'https://xcjwb.hfut.edu.cn/';
        url = pg > 1 ? '$baseUrl$cat/list$pg.htm' : '$baseUrl$cat/list.htm';
        resp = await _dio.get<String>(
          url,
          options: Options(responseType: ResponseType.plain),
        );
      } else {
        final cat = RegExp(r'^[a-zA-Z0-9/_-]+$').hasMatch(category.trim())
            ? category.trim()
            : 'tzgg/jxbzl';
        baseUrl = 'https://jwc.hfut.edu.cn/';
        url = pg == 1 ? '$baseUrl$cat.htm' : '$baseUrl$cat/$pg.htm';
        resp = await _dio.get<String>(
          url,
          options: Options(responseType: ResponseType.plain),
        );
      }
      return parseNewsHtml(
        resp.data ?? '',
        url,
        source: kw.isNotEmpty ? 'search' : src,
        page: pg,
      );
    } catch (e) {
      return JwNewsResult(ok: false, source: src, page: pg, error: '$e');
    }
  }

  // -------------------- 纯静态解析函数（单测可直接覆盖） --------------------

  static String encryptCasPassword(String password, String key16) {
    final encrypter = aes.Encrypter(
      aes.AES(aes.Key.fromUtf8(key16), mode: aes.AESMode.ecb),
    );
    return encrypter.encrypt(password).base64;
  }

  static bool looksLikeLoginPage(String html) {
    final low = html.toLowerCase();
    return low.contains('cas/login') ||
        low.contains('/eams5-student/login') ||
        low.contains('统一身份认证');
  }

  static Map<String, String> _extractHiddenInputs(String html) {
    final doc = html_parser.parse(html);
    final out = <String, String>{};
    for (final inp in doc.querySelectorAll('input[type="hidden"]')) {
      final name = inp.attributes['name']?.trim() ?? '';
      if (name.isNotEmpty) {
        out[name] = inp.attributes['value'] ?? '';
      }
    }
    return out;
  }

  static int? _selectedSemesterId(String html) {
    final doc = html_parser.parse(html);
    for (final option in doc.querySelectorAll('option')) {
      if (option.attributes['selected'] == null) continue;
      final value = (option.attributes['value'] ?? '').trim();
      if (value.endsWith('4') && RegExp(r'^\d{3,4}$').hasMatch(value)) {
        return int.tryParse(value);
      }
    }
    return null;
  }

  Future<String> _readCookie(Uri uri, String name) async {
    final list = await _cookies.loadForRequest(uri);
    for (final c in list) {
      if (c.name == name && c.value.isNotEmpty) return c.value;
    }
    return '';
  }

  static Map<String, dynamic>? _asMap(dynamic data) {
    if (data is Map) return Map<String, dynamic>.from(data);
    if (data is String && data.trim().isNotEmpty) {
      try {
        final d = jsonDecode(data);
        if (d is Map) return Map<String, dynamic>.from(d);
      } catch (_) {}
    }
    return null;
  }

  static String _fmtHhmm(dynamic raw) {
    final s = '${raw ?? ''}'.trim();
    if (s.isEmpty) return '';
    if (s.contains(':')) {
      final p = s.split(':');
      return '${p[0].padLeft(2, '0')}:${p[1].padLeft(2, '0')}';
    }
    final n = int.tryParse(s);
    if (n != null && n >= 100 && n <= 2359) {
      return '${(n ~/ 100).toString().padLeft(2, '0')}:${(n % 100).toString().padLeft(2, '0')}';
    }
    return '';
  }

  static List<JwLayoutUnit> parseLayoutJson(Map<String, dynamic> data) {
    final result = data['result'] is Map ? data['result'] as Map : data;
    final units = result['courseUnitList'] ?? result['units'] ?? const [];
    if (units is! List) return const [];
    final out = <JwLayoutUnit>[];
    for (final item in units.whereType<Map>()) {
      final idx = int.tryParse('${item['indexNo'] ?? item['index'] ?? 0}') ?? 0;
      final st = _fmtHhmm(item['startTime']);
      final et = _fmtHhmm(item['endTime']);
      if (idx > 0 && st.isNotEmpty) {
        out.add(JwLayoutUnit(index: idx, startTime: st, endTime: et));
      }
    }
    out.sort((a, b) => a.index.compareTo(b.index));
    return out;
  }

  static String extractWeek1Monday(Map<String, dynamic> data) {
    final res = data['result'] is Map ? data['result'] as Map : data;
    final list = res['scheduleList'];
    if (list is! List) return '';
    for (final item in list.whereType<Map>()) {
      final ds = (item['date'] ?? '').toString().trim();
      final wk = int.tryParse('${item['weekIndex'] ?? 0}') ?? 0;
      final m = RegExp(r'^(\d{4})-(\d{1,2})-(\d{1,2})').firstMatch(ds);
      if (m != null && wk >= 1) {
        final d = DateTime(
          int.parse(m.group(1)!),
          int.parse(m.group(2)!),
          int.parse(m.group(3)!),
        );
        final mon = d.subtract(Duration(days: (wk - 1) * 7 + (d.weekday - 1)));
        return '${mon.year.toString().padLeft(4, '0')}-'
            '${mon.month.toString().padLeft(2, '0')}-'
            '${mon.day.toString().padLeft(2, '0')}';
      }
    }
    return '';
  }

  static List<JwCourse> parseDatumJson(Map<String, dynamic> data) {
    final res = data['result'] is Map ? data['result'] as Map : data;
    final lessonList = res['lessonList'];
    final scheduleList = res['scheduleList'];
    if (scheduleList is! List) return const [];

    final lessonMap = <String, Map<String, dynamic>>{};
    if (lessonList is List) {
      for (final l in lessonList.whereType<Map>()) {
        final id = '${l['id'] ?? ''}'.trim();
        if (id.isNotEmpty) lessonMap[id] = Map<String, dynamic>.from(l);
      }
    }

    // 按 (lessonId, weekday, startUnit, endUnit, room) 聚合周次
    final grouped = <String, _CourseAgg>{};
    for (final s in scheduleList.whereType<Map>()) {
      final lid = '${s['lessonId'] ?? ''}'.trim();
      final lesson = lessonMap[lid] ?? const {};
      final name = (lesson['courseName'] ?? s['courseName'] ?? '课程')
          .toString()
          .trim();
      final code = (lesson['code'] ?? '').toString().trim();
      final credits = (lesson['credits'] is num)
          ? (lesson['credits'] as num).toDouble()
          : double.tryParse('${lesson['credits'] ?? 0}') ?? 0;

      final roomObj = s['room'];
      final room = roomObj is Map
          ? (roomObj['nameZh'] ?? roomObj['name'] ?? '').toString().trim()
          : '${roomObj ?? ''}'.trim();

      var teachers = '';
      if (s['personName'] != null && '${s['personName']}'.trim().isNotEmpty) {
        teachers = '${s['personName']}'.trim();
      } else if (lesson['teacherAssignmentList'] is List) {
        teachers = (lesson['teacherAssignmentList'] as List)
            .whereType<Map>()
            .map(
              (t) =>
                  (t['name'] ?? t['person']?['nameZh'] ?? '').toString().trim(),
            )
            .where((t) => t.isNotEmpty)
            .toSet()
            .join('、');
      }

      var wd = int.tryParse('${s['weekday'] ?? 0}') ?? 0;
      if (wd < 1 || wd > 7) {
        final m = RegExp(
          r'^(\d{4})-(\d{1,2})-(\d{1,2})',
        ).firstMatch('${s['date'] ?? ''}');
        if (m != null) {
          wd = DateTime(
            int.parse(m.group(1)!),
            int.parse(m.group(2)!),
            int.parse(m.group(3)!),
          ).weekday;
        }
      }
      if (wd < 1 || wd > 7) continue;

      final su = int.tryParse('${s['startUnit'] ?? 1}') ?? 1;
      final eu = int.tryParse('${s['endUnit'] ?? su}') ?? su;
      final st = _fmtHhmm(s['startTime']);
      final et = _fmtHhmm(s['endTime']);
      final wk = int.tryParse('${s['weekIndex'] ?? 0}') ?? 0;

      final key = '$lid|$name|$wd|$su|$eu|$room';
      final agg = grouped.putIfAbsent(
        key,
        () => _CourseAgg(
          name: name,
          code: code,
          room: room,
          teachers: teachers,
          weekday: wd,
          startUnit: su,
          endUnit: eu,
          startTime: st,
          endTime: et,
          credits: credits,
        ),
      );
      if (wk > 0) agg.weeks.add(wk);
    }

    final out = grouped.values.map((a) {
      final wks = a.weeks.toList()..sort();
      return JwCourse(
        name: a.name,
        code: a.code,
        room: a.room,
        teachers: a.teachers,
        weekday: a.weekday,
        startUnit: a.startUnit,
        endUnit: a.endUnit,
        startTime: a.startTime,
        endTime: a.endTime,
        weeks: wks,
        weeksText: JwScheduleUtils.compressWeeks(wks),
        credits: a.credits,
      );
    }).toList();
    out.sort((a, b) {
      final c1 = a.weekday.compareTo(b.weekday);
      if (c1 != 0) return c1;
      return a.startUnit.compareTo(b.startUnit);
    });
    return out;
  }

  static List<JwExam> parseExamsHtml(String html) {
    final doc = html_parser.parse(html);
    final rows = doc.querySelectorAll('table tbody tr, table tr');
    final out = <JwExam>[];
    final seen = <String>{};
    for (final tr in rows) {
      final cells = tr
          .querySelectorAll('td')
          .map((e) => e.text.replaceAll(RegExp(r'\s+'), ' ').trim())
          .toList();
      if (cells.length < 3) continue;
      // 容错定位课程名、日期时间、考场
      var name = '';
      var dateTime = '';
      var place = '';
      var seatNo = '';
      var examType = '';
      for (final c in cells) {
        if (dateTime.isEmpty && RegExp(r'\d{4}-\d{1,2}-\d{1,2}').hasMatch(c)) {
          dateTime = c;
        } else if (place.isEmpty &&
            RegExp(r'(楼|室|教|区|东|西|南|北|科教|格物|敬亭|新安)\S*\d').hasMatch(c)) {
          place = c;
        } else if (examType.isEmpty &&
            (c.contains('期末') ||
                c.contains('期中') ||
                c.contains('补考') ||
                c.contains('重修'))) {
          examType = c;
        } else if (seatNo.isEmpty && RegExp(r'^\d{1,3}$').hasMatch(c)) {
          seatNo = c;
        }
      }
      // 课程名通常在索引 0 或 1（非纯数字编号）
      for (final c in cells.take(3)) {
        if (c.isNotEmpty &&
            !RegExp(r'^[\dA-Za-z._-]+$').hasMatch(c) &&
            c != dateTime &&
            c != place &&
            c != examType) {
          name = c;
          break;
        }
      }
      if (name.isEmpty) continue;
      final key = '$name|$dateTime|$place';
      if (!seen.add(key)) continue;
      out.add(
        JwExam(
          name: name,
          dateTime: dateTime,
          place: place,
          seatNo: seatNo,
          examType: examType,
        ),
      );
    }
    return out;
  }

  static JwProfile parseProfileHtml(String html) {
    final doc = html_parser.parse(html);
    final fields = <String, String>{};
    // 兼容 <dt>/<dd> 与 <th>/<td> 或成对 <td>
    final dts = doc.querySelectorAll('dt');
    final dds = doc.querySelectorAll('dd');
    for (var i = 0; i < dts.length && i < dds.length; i++) {
      final k = dts[i].text.replaceAll(RegExp(r'[:：\s]+'), '').trim();
      var v = dds[i].text.replaceAll(RegExp(r'\s+'), ' ').trim();
      if (k.isNotEmpty && v.isNotEmpty) {
        if (k.contains('证件') || k.contains('身份证')) {
          v = JwScheduleUtils.maskIdNo(v);
        }
        fields[k] = v;
      }
    }
    for (final tr in doc.querySelectorAll('tr')) {
      final cells = tr
          .querySelectorAll('th, td')
          .map((e) => e.text.replaceAll(RegExp(r'\s+'), ' ').trim())
          .toList();
      for (var i = 0; i + 1 < cells.length; i += 2) {
        final k = cells[i].replaceAll(RegExp(r'[:：\s]+'), '').trim();
        var v = cells[i + 1].trim();
        if (k.isNotEmpty && v.isNotEmpty && k.length <= 14) {
          if (k.contains('证件') || k.contains('身份证')) {
            v = JwScheduleUtils.maskIdNo(v);
          }
          fields.putIfAbsent(k, () => v);
        }
      }
    }
    final name = fields['姓名'] ?? fields['学生姓名'] ?? '';
    final sno = fields['学号'] ?? '';
    return JwProfile(name: name, studentNo: sno, fields: fields);
  }

  static JwProgram parseProgramJson(dynamic raw) {
    final root = _asMap(raw);
    if (root == null) return const JwProgram();
    final modules = <JwProgramModule>[];
    var totalReq = 0.0;
    var totalComp = 0.0;

    void walk(dynamic node) {
      if (node is List) {
        for (final item in node) {
          walk(item);
        }
        return;
      }
      if (node is! Map) return;
      final m = Map<String, dynamic>.from(node);
      final name = (m['typeName'] ?? m['nameZh'] ?? m['name'] ?? '')
          .toString()
          .trim();
      final req =
          double.tryParse(
            '${m['requireCredits'] ?? m['requiredCredits'] ?? 0}',
          ) ??
          0;
      final comp =
          double.tryParse(
            '${m['completedCredits'] ?? m['passedCredits'] ?? 0}',
          ) ??
          0;
      final rawCourses = m['planCourses'] ?? m['courses'];
      if (rawCourses is List && rawCourses.isNotEmpty) {
        final cList = <JwProgramCourse>[];
        for (final c in rawCourses.whereType<Map>()) {
          final cn = (c['courseName'] ?? c['nameZh'] ?? c['name'] ?? '')
              .toString()
              .trim();
          if (cn.isEmpty) continue;
          cList.add(
            JwProgramCourse(
              name: cn,
              code: (c['courseCode'] ?? c['code'] ?? '').toString(),
              credits: double.tryParse('${c['credits'] ?? 0}') ?? 0,
              passed:
                  c['passed'] == true ||
                  '${c['resultType'] ?? ''}'.toUpperCase() == 'PASSED',
              requiredCourse:
                  c['compulsory'] == true ||
                  '${c['courseProperty'] ?? ''}'.contains('必修'),
              score: (c['score'] ?? '').toString(),
            ),
          );
        }
        modules.add(
          JwProgramModule(
            name: name.isEmpty ? '课程模块' : name,
            requiredCredits: req,
            completedCredits: comp,
            courses: cList,
          ),
        );
        totalReq += req;
        totalComp += comp;
      }
      for (final childKey in const [
        'children',
        'childrenModules',
        'moduleList',
        'data',
      ]) {
        if (m[childKey] != null) walk(m[childKey]);
      }
    }

    walk(root);
    final rootReq =
        double.tryParse(
          '${root['requireCredits'] ?? root['requiredCredits'] ?? 0}',
        ) ??
        0;
    final rootComp =
        double.tryParse(
          '${root['completedCredits'] ?? root['passedCredits'] ?? 0}',
        ) ??
        0;
    return JwProgram(
      requiredCredits: rootReq > 0 ? rootReq : totalReq,
      completedCredits: rootComp > 0 ? rootComp : totalComp,
      modules: modules,
    );
  }

  static JwNewsResult parseNewsHtml(
    String html,
    String baseUrl, {
    String source = 'jwc',
    int page = 1,
    int limit = 40,
  }) {
    final baseUri = Uri.tryParse(baseUrl);
    final items = <JwNewsItem>[];
    final seen = <String>{};

    // 1) 优先解析本校教务处 l3-news--item 卡片
    final doc = html_parser.parse(html);
    for (final a in doc.querySelectorAll('a.l3-news--item')) {
      final href = (a.attributes['href'] ?? '').trim();
      final title =
          a
              .querySelector('.l3-news--title')
              ?.text
              .replaceAll(RegExp(r'\s+'), ' ')
              .trim() ??
          '';
      if (href.isEmpty || title.isEmpty) continue;
      final ym =
          a
              .querySelector('.l3-news--month')
              ?.text
              .replaceAll(RegExp(r'\s+'), '') ??
          '';
      final day =
          a
              .querySelector('.l3-news--day')
              ?.text
              .replaceAll(RegExp(r'\s+'), '') ??
          '';
      final date = (ym.isNotEmpty && day.isNotEmpty) ? '$ym-$day' : ym;
      final full = baseUri != null ? baseUri.resolve(href).toString() : href;
      if (!seen.add(full)) continue;
      items.add(
        JwNewsItem(
          title: title,
          date: date,
          link: full,
          vpnLink: WebVpnCodec.toWebVpn(full),
        ),
      );
      if (items.length >= limit) break;
    }

    // 2) 通用 li / tr 列表提取
    if (items.isEmpty) {
      final dateRe = RegExp(r'(\d{4}[-/.]\d{1,2}[-/.]\d{1,2})');
      for (final blk in doc.querySelectorAll('li, tr')) {
        final a = blk.querySelector('a[href]');
        if (a == null) continue;
        final href = (a.attributes['href'] ?? '').trim();
        if (href.isEmpty ||
            href.startsWith('javascript:') ||
            href.startsWith('#') ||
            href.startsWith('mailto:')) {
          continue;
        }
        final attrTitle = (a.attributes['title'] ?? '').trim();
        final textTitle = a.text.replaceAll(RegExp(r'\s+'), ' ').trim();
        final title = attrTitle.length > textTitle.length
            ? attrTitle
            : textTitle;
        if (title.length < 4 ||
            const {'首页', '上一页', '下一页', '尾页', '更多', '通知公告'}.contains(title)) {
          continue;
        }
        final full = baseUri != null ? baseUri.resolve(href).toString() : href;
        if (!seen.add(full)) continue;
        final dm = dateRe.firstMatch(blk.text);
        final date = dm != null
            ? dm.group(1)!.replaceAll('/', '-').replaceAll('.', '-')
            : '';
        if (date.isEmpty && title.length < 10) continue;
        items.add(
          JwNewsItem(
            title: title,
            date: date,
            link: full,
            vpnLink: WebVpnCodec.toWebVpn(full),
          ),
        );
        if (items.length >= limit) break;
      }
    }

    var totalPage = 1;
    for (final pat in [
      RegExp(
        r'all_pages["'
        "'"
        r']?\s*[:=]\s*["'
        "'"
        r']?(\d+)',
      ),
      RegExp(r'共\s*(\d+)\s*页'),
      RegExp(r'/\s*(\d+)\s*页'),
    ]) {
      final m = pat.firstMatch(html);
      if (m != null) {
        totalPage = int.tryParse(m.group(1)!) ?? 1;
        if (totalPage < 1) totalPage = 1;
        break;
      }
    }

    return JwNewsResult(
      ok: true,
      source: source,
      page: page,
      totalPage: totalPage,
      items: items,
    );
  }
}

class _CourseAgg {
  final String name;
  final String code;
  final String room;
  final String teachers;
  final int weekday;
  final int startUnit;
  final int endUnit;
  final String startTime;
  final String endTime;
  final double credits;
  final Set<int> weeks = {};

  _CourseAgg({
    required this.name,
    required this.code,
    required this.room,
    required this.teachers,
    required this.weekday,
    required this.startUnit,
    required this.endUnit,
    required this.startTime,
    required this.endTime,
    required this.credits,
  });
}
