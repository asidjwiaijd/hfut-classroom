import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hfut_live/models/jw_models.dart';
import 'package:hfut_live/services/jw_service.dart';
import 'package:hfut_live/services/webvpn_codec.dart';

class _JwMockAdapter implements HttpClientAdapter {
  final Future<ResponseBody> Function(RequestOptions options) handler;

  _JwMockAdapter(this.handler);

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<List<int>>? requestStream,
    Future<void>? cancelFuture,
  ) => handler(options);

  @override
  void close({bool force = false}) {}
}

ResponseBody _html(String body, {int status = 200}) => ResponseBody.fromString(
  body,
  status,
  headers: {
    Headers.contentTypeHeader: ['text/html; charset=utf-8'],
  },
);

String _casPage(String execution) =>
    '<html><body><form>'
    '<input type="hidden" name="execution" value="$execution">'
    '<input name="capcha" placeholder="验证码 vercode">'
    '</form></body></html>';

void main() {
  group('WebVpnCodec AES-128-CFB', () {
    test('roundtrip for http/https default and custom ports with query', () {
      const urls = [
        'http://jxglstu.hfut.edu.cn/eams5-student/home',
        'https://cas.hfut.edu.cn/cas/login?service=abc#frag',
        'http://172.31.241.28:8080/live/room?id=42',
        'https://jwc.hfut.edu.cn/tzgg/jxbzl.htm',
      ];
      for (final url in urls) {
        final vpn = WebVpnCodec.toWebVpn(url);
        expect(vpn.startsWith('https://webvpn.hfut.edu.cn/'), isTrue);
        expect(WebVpnCodec.isWebVpnUrl(vpn), isTrue);
        final back = WebVpnCodec.fromWebVpn(vpn);
        expect(back, url);
      }
    });

    test('smartConvert converts bidirectionally', () {
      const origin = 'http://jxglstu.hfut.edu.cn/eams5-student/home';
      final toVpn = WebVpnCodec.smartConvert(origin);
      expect(WebVpnCodec.isWebVpnUrl(toVpn), isTrue);

      final toOrigin = WebVpnCodec.smartConvert(toVpn);
      expect(WebVpnCodec.isWebVpnUrl(toOrigin), isFalse);
      expect(toOrigin, origin);
    });
  });

  group('JwScheduleUtils & JwModels', () {
    test('compressWeeks compresses ranges and singletons', () {
      expect(
        JwScheduleUtils.compressWeeks([1, 2, 3, 4, 6, 8, 9, 10]),
        '1-4,6,8-10周',
      );
      expect(JwScheduleUtils.compressWeeks([5]), '5周');
      expect(JwScheduleUtils.compressWeeks([]), '');
    });

    test('computeWeekIndex returns 1-based week from week1Monday', () {
      expect(
        JwScheduleUtils.computeWeekIndex('2026-09-07', DateTime(2026, 9, 7)),
        1,
      );
      expect(
        JwScheduleUtils.computeWeekIndex('2026-09-07', DateTime(2026, 9, 21)),
        3,
      );
    });

    test('maskIdNo masks middle digits safely', () {
      expect(
        JwScheduleUtils.maskIdNo('340102200401011234'),
        '340102********1234',
      );
    });

    test('JwExam daysLeft computes remaining days accurately', () {
      const exam = JwExam(
        name: '模拟电子技术',
        dateTime: '2026-12-23 14:00~16:00',
        place: '西二102',
      );
      expect(exam.daysLeft(today: DateTime(2026, 12, 13, 15, 0)), 10);
      expect(exam.daysLeft(today: DateTime(2026, 12, 23, 9, 0)), 0);
      expect(exam.daysLeft(today: DateTime(2026, 12, 25, 9, 0)), -2);
    });
  });

  group('JwService static parsers & probeAlive', () {
    test('parseLayoutJson & extractWeek1Monday & parseDatumJson', () {
      final layout = JwService.parseLayoutJson({
        'result': {
          'courseUnitList': [
            {'indexNo': 1, 'startTime': 800, 'endTime': 850},
            {'indexNo': 2, 'startTime': '09:00', 'endTime': '09:50'},
          ],
        },
      });
      expect(layout.length, 2);
      expect(layout.first.startTime, '08:00');
      expect(layout.last.endTime, '09:50');

      final datum = {
        'result': {
          'lessonList': [
            {
              'id': 101,
              'courseName': '概率论与数理统计',
              'code': 'MATH201',
              'credits': 3.5,
              'teacherAssignmentList': [
                {'name': '吴茜茜'},
              ],
            },
          ],
          'scheduleList': [
            {
              'lessonId': 101,
              'date': '2026-09-14',
              'weekday': 1,
              'weekIndex': 2,
              'startUnit': 3,
              'endUnit': 4,
              'startTime': 1010,
              'endTime': 1200,
              'room': {'nameZh': '西二302'},
            },
            {
              'lessonId': 101,
              'date': '2026-09-21',
              'weekday': 1,
              'weekIndex': 3,
              'startUnit': 3,
              'endUnit': 4,
              'startTime': 1010,
              'endTime': 1200,
              'room': {'nameZh': '西二302'},
            },
          ],
        },
      };

      expect(JwService.extractWeek1Monday(datum), '2026-09-07');
      final courses = JwService.parseDatumJson(datum);
      expect(courses.length, 1);
      expect(courses.first.name, '概率论与数理统计');
      expect(courses.first.room, '西二302');
      expect(courses.first.teachers, '吴茜茜');
      expect(courses.first.weeks, [2, 3]);
      expect(courses.first.weeksText, '2-3周');
    });

    test('parseExamsHtml extracts exam details cleanly', () {
      const html = '''
        <table><tbody>
          <tr>
            <td>EE201</td>
            <td>模拟电子技术</td>
            <td>2026-12-23 14:00~16:00</td>
            <td>西二102</td>
            <td>28</td>
            <td>期末考试</td>
          </tr>
        </tbody></table>
      ''';
      final exams = JwService.parseExamsHtml(html);
      expect(exams.length, 1);
      expect(exams.first.name, '模拟电子技术');
      expect(exams.first.dateTime, '2026-12-23 14:00~16:00');
      expect(exams.first.place, '西二102');
      expect(exams.first.seatNo, '28');
      expect(exams.first.examType, '期末考试');
    });

    test('parseProfileHtml masks ID card numbers', () {
      const html = '''
        <dl>
          <dt>姓名：</dt><dd>张三</dd>
          <dt>学号：</dt><dd>2023210001</dd>
          <dt>身份证号：</dt><dd>340102200401011234</dd>
        </dl>
      ''';
      final profile = JwService.parseProfileHtml(html);
      expect(profile.name, '张三');
      expect(profile.studentNo, '2023210001');
      expect(profile.fields['身份证号'], '340102********1234');
    });

    test('parseProgramJson aggregates modules and credits', () {
      final prog = JwService.parseProgramJson({
        'requireCredits': 160,
        'completedCredits': 92.5,
        'children': [
          {
            'typeName': '通识必修课',
            'requireCredits': 40,
            'completedCredits': 38,
            'planCourses': [
              {
                'courseName': '高等数学A',
                'courseCode': 'MATH101',
                'credits': 5.5,
                'passed': true,
                'compulsory': true,
                'score': '91',
              },
            ],
          },
        ],
      });
      expect(prog.requiredCredits, 160);
      expect(prog.completedCredits, 92.5);
      expect(prog.modules.length, 1);
      expect(prog.modules.first.courses.first.passed, isTrue);
    });

    test('parseNewsHtml parses both l3-news--item and generic li lists', () {
      const jwcHtml = '''
        <div>
          <a class="l3-news--item" href="info/1001/2345.htm">
            <span class="l3-news--title">关于2026年秋季学期期末考试安排的通知</span>
            <span class="l3-news--month">2026-12</span>
            <span class="l3-news--day">10</span>
          </a>
          <span>共 12 页</span>
        </div>
      ''';
      final r1 = JwService.parseNewsHtml(
        jwcHtml,
        'https://jwc.hfut.edu.cn/tzgg/jxbzl.htm',
      );
      expect(r1.ok, isTrue);
      expect(r1.totalPage, 12);
      expect(r1.items.length, 1);
      expect(r1.items.first.date, '2026-12-10');
      expect(WebVpnCodec.isWebVpnUrl(r1.items.first.vpnLink), isTrue);

      const xcHtml = '''
        <ul>
          <li><a href="2026/1211/c714a99/page.htm" title="宣城校区关于做好冬季选课工作的通知">宣城校区通知</a><span>2026-12-11</span></li>
        </ul>
      ''';
      final r2 = JwService.parseNewsHtml(
        xcHtml,
        'https://xcjwb.hfut.edu.cn/714/list.htm',
        source: 'xcjwb',
      );
      expect(r2.items.length, 1);
      expect(r2.items.first.title, '宣城校区关于做好冬季选课工作的通知');
      expect(r2.items.first.date, '2026-12-11');
    });

    test(
      'probeAlive detects active vs expired session and cache roundtrip works',
      () async {
        final tmp = await Directory.systemTemp.createTemp('jw-test-');
        addTearDown(() async {
          try {
            await tmp.delete(recursive: true);
          } catch (_) {}
        });
        final cacheFile = File(
          '${tmp.path}${Platform.pathSeparator}jw_cache.json',
        );

        var expired = false;
        final dio = Dio();
        dio.interceptors.add(
          InterceptorsWrapper(
            onRequest: (options, handler) {
              if (expired) {
                handler.resolve(
                  Response<String>(
                    requestOptions: options,
                    statusCode: 302,
                    headers: Headers.fromMap({
                      'location': ['https://cas.hfut.edu.cn/cas/login'],
                    }),
                    data: '',
                  ),
                );
              } else {
                handler.resolve(
                  Response<String>(
                    requestOptions: options,
                    statusCode: 200,
                    data: '<html><body>我的课表</body></html>',
                  ),
                );
              }
            },
          ),
        );

        final svc = JwService(dio: dio, cacheFile: cacheFile);
        svc.setCredentials('2023210001', 'secret');
        svc.exams = [
          const JwExam(
            name: '数据结构',
            dateTime: '2027-01-10 09:00',
            place: '东一101',
          ),
        ];
        await svc.saveCache();

        expect(await svc.probeAlive(), isTrue);
        expired = true;
        expect(await svc.probeAlive(), isFalse);

        final svc2 = JwService(dio: dio, cacheFile: cacheFile);
        await svc2.loadCache();
        expect(svc2.username, '2023210001');
        expect(svc2.exams.length, 1);
        expect(svc2.exams.first.name, '数据结构');
        svc.dispose();
        svc2.dispose();
      },
    );

    test('验证码输错后重试会重新拉取 CAS 登录页并使用新的 execution', () async {
      var getLoginCount = 0;
      var postCount = 0;
      final posts = <Map<String, String>>[];
      final dio = Dio();
      dio.options.validateStatus = (status) => status != null && status < 500;
      dio.httpClientAdapter = _JwMockAdapter((options) async {
        final path = options.uri.path;
        if (path == '/cas/vercode') {
          return ResponseBody.fromBytes(List<int>.filled(80, 1), 200);
        }
        if (path == '/cas/login' && options.method == 'GET') {
          getLoginCount++;
          return _html(_casPage('execution_$getLoginCount'));
        }
        if (path == '/cas/login' && options.method == 'POST') {
          postCount++;
          posts.add(Map<String, String>.from(options.data as Map));
          if (postCount == 1) return _html(_casPage('execution_1'));
          return ResponseBody.fromString(
            '',
            302,
            headers: {
              'location': [
                'http://jxglstu.hfut.edu.cn/eams5-student/neusoft-sso/login',
              ],
            },
          );
        }
        if (path == '/neusoft-sso/login') {
          return _html('<html><body>我的课表</body></html>');
        }
        return _html('<html><body>我的课表</body></html>');
      });
      final svc = JwService(dio: dio);
      svc.setCredentials('2023210001', 'secret');

      // 第一次先拿到登录页，提示需要验证码。
      expect(await svc.login(), isFalse);
      expect(svc.needsCaptcha, isTrue);
      expect(getLoginCount, 1);

      // 第一次提交验证码错误：execution_1 已被服务端消费。
      expect(await svc.login(captcha: 'wrong'), isFalse);
      expect(posts.single['execution'], 'execution_1');

      // 重试时必须重新 GET 登录页，拿 execution_2 而不是复用旧令牌。
      expect(await svc.login(captcha: 'right'), isTrue, reason: svc.lastError);
      expect(getLoginCount, 2);
      expect(posts.length, 2);
      expect(posts.last['execution'], 'execution_2');
      svc.dispose();
    });

    test('浏览历史学期不覆盖首页当前学期与 week1Monday', () async {
      final dio = Dio()
        ..httpClientAdapter = _JwMockAdapter((options) async {
          final path = options.uri.path;
          if (path.endsWith('/for-std/course-table/get-data')) {
            final sem = options.queryParameters['semesterId'];
            if (sem == 200) {
              return ResponseBody.fromString(
                '{"lessonIds":[202]}',
                200,
                headers: {
                  Headers.contentTypeHeader: [
                    'application/json; charset=utf-8',
                  ],
                },
              );
            }
            return ResponseBody.fromString(
              '{"lessonIds":[101]}',
              200,
              headers: {
                Headers.contentTypeHeader: ['application/json; charset=utf-8'],
              },
            );
          }
          if (path.endsWith('/ws/schedule-table/datum')) {
            final data = options.data as Map;
            final ids = (data['lessonIds'] as List).cast<int>();
            final id = ids.first;
            final name = id == 101 ? '本学期课程' : '历史学期课程';
            final date = id == 101 ? '2026-09-14' : '2026-03-02';
            return ResponseBody.fromString(
              jsonEncode({
                'result': {
                  'lessonList': [
                    {'id': id, 'courseName': name},
                  ],
                  'scheduleList': [
                    {
                      'lessonId': id,
                      'date': date,
                      'weekday': 1,
                      'weekIndex': 1,
                      'startUnit': 1,
                      'endUnit': 2,
                      'startTime': 800,
                      'endTime': 940,
                    },
                  ],
                },
              }),
              200,
              headers: {
                Headers.contentTypeHeader: ['application/json; charset=utf-8'],
              },
            );
          }
          return _html('<html><body>ok</body></html>');
        });
      final svc = JwService(dio: dio);
      svc.studentId = '2023210001';
      svc.bizTypeId = '2';
      svc.layoutId = 0;
      svc.currentSemesterId = 100;
      svc.currentWeek1Monday = '2026-09-07';
      svc.currentCourses = [
        const JwCourse(
          name: '本学期课程',
          weekday: 1,
          startUnit: 1,
          endUnit: 2,
          weeks: [1],
        ),
      ];
      svc.semesterId = 100;
      svc.week1Monday = '2026-09-07';
      svc.courses = List.of(svc.currentCourses);

      await svc.fetchTimetable(semester: 200);
      expect(svc.semesterId, 200);
      expect(svc.courses.single.name, '历史学期课程');
      expect(svc.week1Monday, '2026-03-02');
      // 首页状态必须保持当前学期。
      expect(svc.currentSemesterId, 100);
      expect(svc.currentWeek1Monday, '2026-09-07');
      expect(svc.currentCourses.single.name, '本学期课程');

      // 新学期解析为空时，不能把 semesterId 标成新学期。
      dio.httpClientAdapter = _JwMockAdapter((options) async {
        if (options.uri.path.endsWith('/for-std/course-table/get-data')) {
          return ResponseBody.fromString(
            '{"lessonIds":[301]}',
            200,
            headers: {
              Headers.contentTypeHeader: ['application/json; charset=utf-8'],
            },
          );
        }
        return ResponseBody.fromString(
          '{"result":{"lessonList":[],"scheduleList":[]}}',
          200,
          headers: {
            Headers.contentTypeHeader: ['application/json; charset=utf-8'],
          },
        );
      });
      await expectLater(
        svc.fetchTimetable(semester: 300, updateCurrent: true),
        throwsA(isA<StateError>()),
      );
      expect(svc.semesterId, 200);
      expect(svc.currentSemesterId, 100);
      expect(svc.currentWeek1Monday, '2026-09-07');
      svc.dispose();
    });

    test('首次同步用教务页面 selected 学期校准当前学期，避免日期猜测错误', () async {
      final dio = Dio()
        ..httpClientAdapter = _JwMockAdapter((options) async {
          final path = options.uri.path;
          if (path.endsWith('/for-std/course-table/info/2023210001')) {
            return _html(
              '<html><body>'
              '<option value="414">2025-2026 第1学期</option>'
              '<option selected value="434">2026-2027 第1学期</option>'
              '<script>var bizTypeId = 2; var timeTableLayoutId = 0;</script>'
              '</body></html>',
            );
          }
          if (path.endsWith('/for-std/course-table/get-data')) {
            return ResponseBody.fromString(
              '{"lessonIds":[101]}',
              200,
              headers: {
                Headers.contentTypeHeader: ['application/json; charset=utf-8'],
              },
            );
          }
          if (path.endsWith('/ws/schedule-table/datum')) {
            return ResponseBody.fromString(
              jsonEncode({
                'result': {
                  'lessonList': [
                    {'id': 101, 'courseName': '新学期课程'},
                  ],
                  'scheduleList': [
                    {
                      'lessonId': 101,
                      'date': '2026-09-14',
                      'weekday': 1,
                      'weekIndex': 1,
                      'startUnit': 1,
                      'endUnit': 2,
                      'startTime': 800,
                      'endTime': 940,
                    },
                  ],
                },
              }),
              200,
              headers: {
                Headers.contentTypeHeader: ['application/json; charset=utf-8'],
              },
            );
          }
          return _html('<html><body>ok</body></html>');
        });
      final svc = JwService(dio: dio);
      svc
        ..studentId = '2023210001'
        ..bizTypeId = '2'
        ..layoutId = 0
        ..currentSemesterId = 999
        ..semesterId = 999;
      final ok = await svc.syncAll();
      expect(ok, isTrue);
      expect(svc.currentSemesterId, 434);
      expect(svc.semesterId, 434);
      expect(svc.currentWeek1Monday, '2026-09-14');
      expect(svc.currentCourses.single.name, '新学期课程');
      svc.dispose();
    });
  });
}
