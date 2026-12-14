import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../classroom_core/chaoxing_client.dart';
import '../classroom_core/models.dart';
import '../classroom_core/qr_sign_dispatcher.dart';
import '../classroom_core/rain_client.dart';
import '../classroom_core/store.dart';
import '../services/ai_quiz_service.dart';
import '../services/process_tools.dart';
import 'cli.dart';

/// 课程助手 CLI 命令处理器（100% 纯 Dart）
class HelperCli {
  final CliContext context;
  final HelperStore helperStore;
  final HeadlessChaoxingClient chaoxing;
  final HeadlessRainClient rain;
  final QrSignDispatcher dispatcher;

  HelperCli(
    this.context, {
    HelperStore? helperStore,
    HeadlessChaoxingClient? chaoxing,
    HeadlessRainClient? rain,
    QrSignDispatcher? dispatcher,
  }) : helperStore = helperStore ?? HelperStore(context.store),
       chaoxing =
           chaoxing ??
           HeadlessChaoxingClient(helperStore ?? HelperStore(context.store)),
       rain =
           rain ??
           HeadlessRainClient(helperStore ?? HelperStore(context.store)),
       dispatcher =
           dispatcher ??
           QrSignDispatcher(
             helperStore ?? HelperStore(context.store),
             chaoxing: chaoxing,
             rain: rain,
           );

  Future<dynamic> dispatch(String command) async {
    switch (command) {
      case 'helper accounts list':
        return _listAccounts();
      case 'helper accounts remove':
        return _removeAccount();
      case 'helper login qr':
        return _loginQr();
      case 'helper courses list':
        return _listCourses();
      case 'helper activities list':
        return _listActivities();
      case 'helper sign qr':
        return _signQr();
      case 'helper scan-watch':
        return _scanWatch();
      case 'helper auto-answer':
        return _autoAnswer();
      default:
        throw const CliFailure('invalid_command', '未知的 helper 命令。', 2);
    }
  }

  String _maskPhone(String phone) {
    final trimmed = phone.trim();
    if (trimmed.length < 7) return trimmed.isEmpty ? '' : '***';
    return '${trimmed.substring(0, 3)}****${trimmed.substring(trimmed.length - 4)}';
  }

  Map<String, dynamic> _sanitizedAccount(
    HelperAccount account, {
    bool active = false,
  }) => {
    'uid': account.uid,
    'name': account.name,
    'phone': _maskPhone(account.phone),
    'school': account.school,
    'platform': account.platform.name,
    if (account.server != null) 'server': account.server!.name,
    'status': account.status,
    'active': active,
  };

  Future<Map<String, dynamic>> _listAccounts() async {
    final accounts = await helperStore.loadAccounts();
    final activeCx = await helperStore.activeAccount(HelperPlatform.chaoxing);
    final activeRc = await helperStore.activeAccount(
      HelperPlatform.rainClassroom,
    );
    final items = accounts.map((a) {
      final isActive =
          (a.platform == HelperPlatform.chaoxing && activeCx?.uid == a.uid) ||
          (a.platform == HelperPlatform.rainClassroom &&
              activeRc?.uid == a.uid);
      return _sanitizedAccount(a, active: isActive);
    }).toList();
    return {'accounts': items, 'total': items.length};
  }

  Future<Map<String, dynamic>> _removeAccount() async {
    final uid = requiredOption(context.args, 'uid');
    final platformArg = context.args['platform'] as String?;
    final platform = platformArg == null
        ? null
        : HelperPlatform.fromString(platformArg);
    await helperStore.removeAccount(uid, platform: platform);
    return {
      'removed': true,
      'uid': uid,
      if (platform != null) 'platform': platform.name,
    };
  }

  Future<Map<String, dynamic>> _loginQr() async {
    final platform = HelperPlatform.fromString(
      requiredOption(context.args, 'platform'),
    );
    final wait = context.args['wait'] == true;
    final timeoutSec = positiveOption(
      context.args,
      'timeout',
      180,
      maximum: 600,
    );
    final outputArg = context.args['output'] as String?;

    if (platform == HelperPlatform.chaoxing) {
      final session = await chaoxing.startQrLogin();
      final qrPath =
          outputArg ??
          context.store.path('helper/chaoxing-qr-${session.sessionId}.png');
      await Directory(p.dirname(qrPath)).create(recursive: true);
      await File(qrPath).writeAsBytes(session.pngBytes, flush: true);

      if (!wait) {
        return {
          'platform': platform.name,
          'sessionId': session.sessionId,
          'qrPath': qrPath,
          'waiting': false,
        };
      }

      final deadline = DateTime.now().add(Duration(seconds: timeoutSec));
      while (DateTime.now().isBefore(deadline)) {
        final poll = await chaoxing.pollQrLogin(session.sessionId);
        if (poll.status == CxQrAuthStatus.confirmed && poll.account != null) {
          return {
            'platform': platform.name,
            'authenticated': true,
            'qrPath': qrPath,
            'account': _sanitizedAccount(poll.account!, active: true),
          };
        }
        if (poll.status == CxQrAuthStatus.expired ||
            poll.status == CxQrAuthStatus.failed) {
          throw CliFailure('login_failed', poll.message, 3);
        }
        await Future<void>.delayed(const Duration(seconds: 2));
      }
      throw const CliFailure('login_timeout', '学习通扫码登录超时。', 3);
    }

    final server = RainServer.fromString(context.args['server'] as String?);
    final session = await rain.startQrLogin(server: server);
    String? qrPath;
    if (session.qrImage.startsWith('data:image/') &&
        session.qrImage.contains(',')) {
      final b64 = session.qrImage.split(',').last;
      final bytes = base64Decode(b64);
      qrPath =
          outputArg ??
          context.store.path('helper/rain-qr-${session.sessionId}.png');
      await Directory(p.dirname(qrPath)).create(recursive: true);
      await File(qrPath).writeAsBytes(bytes, flush: true);
    }

    if (!wait) {
      return {
        'platform': platform.name,
        'server': server.name,
        'sessionId': session.sessionId,
        if (qrPath != null) 'qrPath': qrPath,
        if (session.qrContent.isNotEmpty) 'qrContent': session.qrContent,
        if (qrPath == null && session.qrImage.isNotEmpty)
          'qrImage': session.qrImage,
        'waiting': false,
      };
    }

    final deadline = DateTime.now().add(Duration(seconds: timeoutSec));
    while (DateTime.now().isBefore(deadline)) {
      final poll = await rain.pollQrLogin(session.sessionId);
      if (poll.status == RcQrAuthStatus.confirmed && poll.account != null) {
        return {
          'platform': platform.name,
          'server': server.name,
          'authenticated': true,
          if (qrPath != null) 'qrPath': qrPath,
          'account': _sanitizedAccount(poll.account!, active: true),
        };
      }
      if (poll.status == RcQrAuthStatus.expired ||
          poll.status == RcQrAuthStatus.failed) {
        throw CliFailure('login_failed', poll.message, 3);
      }
      await Future<void>.delayed(const Duration(seconds: 2));
    }
    throw const CliFailure('login_timeout', '雨课堂扫码登录超时。', 3);
  }

  Future<Map<String, dynamic>> _listCourses() async {
    final platformArg = (context.args['platform'] as String? ?? 'all')
        .trim()
        .toLowerCase();
    final includeCx = platformArg == 'all' || platformArg == 'chaoxing';
    final includeRc =
        platformArg == 'all' ||
        platformArg == 'rainclassroom' ||
        platformArg == 'rain';

    final courses = <Map<String, dynamic>>[];

    if (includeCx) {
      final cxAccount = await helperStore.activeAccount(
        HelperPlatform.chaoxing,
      );
      if (cxAccount != null) {
        final list = await chaoxing.courses(cxAccount);
        courses.addAll(list.map((c) => c.toJson()));
      }
    }

    if (includeRc) {
      final rcAccounts = await helperStore.accountsFor(
        HelperPlatform.rainClassroom,
      );
      for (final account in rcAccounts) {
        final list = await rain.courses(account);
        final lessons = await rain.onLesson(account);
        final activeLessonByClassroom = <String, Map<String, dynamic>>{};
        for (final item in lessons) {
          if (item is Map) {
            final classroomId =
                '${item['classroomId'] ?? item['classroom_id'] ?? ''}';
            if (classroomId.isNotEmpty) {
              activeLessonByClassroom[classroomId] = Map<String, dynamic>.from(
                item,
              );
            }
          }
        }
        for (final course in list) {
          final json = course.toJson();
          final active = activeLessonByClassroom[course.classId];
          json['onLesson'] = active != null;
          if (active != null) {
            json['lessonId'] =
                '${active['lessonId'] ?? active['lesson_id'] ?? ''}';
          }
          courses.add(json);
        }
      }
    }

    return {
      'platform': platformArg,
      'courses': courses,
      'total': courses.length,
    };
  }

  Future<Map<String, dynamic>> _listActivities() async {
    final courseId = requiredOption(context.args, 'course-id');
    final classId = requiredOption(context.args, 'class-id');
    final cpi = requiredOption(context.args, 'cpi');
    final account = await helperStore.activeAccount(HelperPlatform.chaoxing);
    if (account == null) {
      throw const CliFailure(
        'authentication_required',
        '请先使用 helper login qr --platform chaoxing 登录学习通账号。',
        3,
      );
    }
    final list = await chaoxing.activities(
      account,
      courseId: courseId,
      classId: classId,
      cpi: cpi,
    );
    return {
      'courseId': courseId,
      'classId': classId,
      'activities': list.map((a) => a.toJson()).toList(),
      'total': list.length,
    };
  }

  Future<Map<String, dynamic>> _signQr() async {
    final content = context.args['content'] as String?;
    final filePath = context.args['file'] as String?;
    final allAccounts = context.args['all-accounts'] == true;

    if ((content == null || content.trim().isEmpty) &&
        (filePath == null || filePath.trim().isEmpty)) {
      throw const CliFailure(
        'invalid_arguments',
        '请提供 --content URL 或 --file IMAGE_PATH。',
        2,
      );
    }

    if (content != null && content.trim().isNotEmpty) {
      try {
        final result = await dispatcher.signFromText(
          content.trim(),
          allAccounts: allAccounts,
        );
        return {'mode': 'content', 'signResult': result.toJson()};
      } on ArgumentError catch (e) {
        throw CliFailure('unsupported_qr', e.message.toString(), 2);
      }
    }

    final file = File(filePath!);
    if (!await file.exists()) {
      throw CliFailure('file_not_found', '找不到图片文件: $filePath', 4);
    }
    final bytes = await file.readAsBytes();
    final dispatchResult = await dispatcher.signFromPng(
      bytes,
      allAccounts: allAccounts,
      autoSign: true,
    );
    return {'mode': 'file', 'file': filePath, ...dispatchResult.toJson()};
  }

  Future<Map<String, dynamic>> _scanWatch() async {
    final sessionId = requiredOption(context.args, 'session-id');
    final sourceId = context.args['source-id'] as String?;
    final interval = positiveOption(context.args, 'interval', 15, maximum: 600);
    final duration = positiveOption(
      context.args,
      'duration',
      3600,
      maximum: 28800,
    );
    final autoSign = context.args['auto-sign'] == true;
    final allAccounts = context.args['all-accounts'] == true;

    final course = await context.session(sessionId);
    await context.authenticate();
    final detail = await context.api.detail(course);
    final streams = detail.streams;
    final source = sourceId != null
        ? streams.where((s) => context.sourceKey(s) == sourceId).firstOrNull
        : streams.where((s) => s.isPpt).firstOrNull ?? streams.firstOrNull;
    if (source == null) {
      throw const CliFailure('stream_not_found', '未找到可用的直播 PPT 通道。', 4);
    }

    final settings = await context.store.settings();
    final ffmpeg = await ProcessTools.executable(settings.ffmpegPath, 'ffmpeg');
    final headers = context.api.mediaHeaders(source.url);
    final tempFrame = File(
      context.store.path(
        'helper/scan-${DateTime.now().microsecondsSinceEpoch}.png',
      ),
    );
    await tempFrame.parent.create(recursive: true);

    final hits = <Map<String, dynamic>>[];
    var checks = 0;
    final deadline = DateTime.now().add(Duration(seconds: duration));

    try {
      while (DateTime.now().isBefore(deadline)) {
        checks++;
        final headerArg = headers.entries
            .map((e) => '${e.key}: ${e.value}\r\n')
            .join();
        final args = <String>[
          '-hide_banner',
          '-nostdin',
          '-y',
          if (source.url.startsWith('http') && headerArg.isNotEmpty) ...[
            '-headers',
            headerArg,
          ],
          '-i',
          source.url,
          '-frames:v',
          '1',
          '-f',
          'image2',
          tempFrame.path,
        ];
        final proc = await Process.run(ffmpeg, args).timeout(
          const Duration(seconds: 20),
          onTimeout: () => ProcessResult(0, 1, '', 'ffmpeg timeout'),
        );
        if (proc.exitCode == 0 && await tempFrame.exists()) {
          final pngBytes = await tempFrame.readAsBytes();
          final result = await dispatcher.signFromPng(
            pngBytes,
            allAccounts: allAccounts,
            autoSign: autoSign,
          );
          if (result.found) {
            hits.add({
              'checkedAt': DateTime.now().toIso8601String(),
              ...result.toJson(),
            });
          }
        }
        final remaining = deadline.difference(DateTime.now());
        if (remaining <= Duration.zero) break;
        final wait = remaining.inSeconds < interval
            ? remaining
            : Duration(seconds: interval);
        await Future<void>.delayed(wait);
      }
    } finally {
      if (await tempFrame.exists()) {
        await tempFrame.delete();
      }
    }

    return {
      'sessionId': sessionId,
      'sourceId': context.sourceKey(source),
      'interval': interval,
      'duration': duration,
      'autoSign': autoSign,
      'checks': checks,
      'hits': hits,
    };
  }

  Future<Map<String, dynamic>> _autoAnswer() async {
    final platform = HelperPlatform.fromString(
      requiredOption(context.args, 'platform'),
    );
    final delaySec = positiveOption(context.args, 'delay', 15, maximum: 600);
    final duration = positiveOption(
      context.args,
      'duration',
      3600,
      maximum: 28800,
    );
    final autoSubmit = context.args['auto-submit'] == true;

    final savedAiKey = (await context.store.secret('ai_quiz_api_key')).trim();
    final savedConfig = AiQuizConfig.fromJson(
      await context.store.read('ai_quiz_config.json', shared: true),
      apiKey: savedAiKey,
    );
    final envKey = (Platform.environment['DASHSCOPE_API_KEY'] ?? '').trim();
    final apiKey = envKey.isNotEmpty
        ? envKey
        : savedAiKey.isNotEmpty
            ? savedAiKey
            : await context.store.secret('dashscope_key');
    final localAi = savedConfig.baseUrl.contains('localhost') ||
        savedConfig.baseUrl.contains('127.0.0.1');
    if (apiKey.isEmpty && !localAi) {
      throw const CliFailure(
        'api_key_required',
        '请先通过 auth asr-key 配置 dashscope_key，或设置 DASHSCOPE_API_KEY。',
        3,
      );
    }

    if (platform == HelperPlatform.rainClassroom) {
      final lessonId = requiredOption(context.args, 'lesson-id');
      final account = await helperStore.activeAccount(
        HelperPlatform.rainClassroom,
      );
      if (account == null) {
        throw const CliFailure(
          'authentication_required',
          '请先使用 helper login qr --platform rainClassroom 登录雨课堂账号。',
          3,
        );
      }
      final events = <Map<String, dynamic>>[];
      await rain.watchLessonAndAnswer(
        account: account,
        lessonId: lessonId,
        apiKey: apiKey,
        autoSubmit: autoSubmit,
        delay: Duration(seconds: delaySec),
        cancelSignal: Future<void>.delayed(Duration(seconds: duration)),
        aiQuizConfig: savedConfig.copyWith(apiKey: apiKey),
        onEvent: (event) => events.add(event.toJson()),
      );
      return {
        'platform': platform.name,
        'lessonId': lessonId,
        'autoSubmit': autoSubmit,
        'events': events,
      };
    }

    final courseId = requiredOption(context.args, 'course-id');
    final classId = requiredOption(context.args, 'class-id');
    final cpi = requiredOption(context.args, 'cpi');
    final account = await helperStore.activeAccount(HelperPlatform.chaoxing);
    if (account == null) {
      throw const CliFailure(
        'authentication_required',
        '请先使用 helper login qr --platform chaoxing 登录学习通账号。',
        3,
      );
    }
    final events = await chaoxing.autoAnswerCourseQuizzes(
      account,
      courseId: courseId,
      classId: classId,
      cpi: cpi,
      apiKey: apiKey,
      autoSubmit: autoSubmit,
    );
    return {
      'platform': platform.name,
      'courseId': courseId,
      'classId': classId,
      'autoSubmit': autoSubmit,
      'events': events.map((e) => e.toJson()).toList(),
    };
  }
}
