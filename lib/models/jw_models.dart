// 合肥工业大学教务系统（eams5-student）数据模型与课表计算工具。
// 对齐 HFUTone `src/jwapi.py` / `src/jwschedule.py` / `src/jwnews.py`。

import '../services/campus_time.dart';

class JwLayoutUnit {
  final int index;
  final String startTime;
  final String endTime;

  const JwLayoutUnit({
    required this.index,
    required this.startTime,
    required this.endTime,
  });

  Map<String, dynamic> toJson() => {
        'index': index,
        'startTime': startTime,
        'endTime': endTime,
      };

  factory JwLayoutUnit.fromJson(Map<String, dynamic> j) => JwLayoutUnit(
        index: int.tryParse('${j['index'] ?? 0}') ?? 0,
        startTime: (j['startTime'] ?? '').toString(),
        endTime: (j['endTime'] ?? '').toString(),
      );
}

const List<JwLayoutUnit> defaultHfutLayout = [
  JwLayoutUnit(index: 1, startTime: '08:00', endTime: '08:50'),
  JwLayoutUnit(index: 2, startTime: '09:00', endTime: '09:50'),
  JwLayoutUnit(index: 3, startTime: '10:10', endTime: '11:00'),
  JwLayoutUnit(index: 4, startTime: '11:10', endTime: '12:00'),
  JwLayoutUnit(index: 5, startTime: '14:00', endTime: '14:50'),
  JwLayoutUnit(index: 6, startTime: '15:00', endTime: '15:50'),
  JwLayoutUnit(index: 7, startTime: '16:10', endTime: '17:00'),
  JwLayoutUnit(index: 8, startTime: '17:10', endTime: '18:00'),
  JwLayoutUnit(index: 9, startTime: '19:00', endTime: '19:50'),
  JwLayoutUnit(index: 10, startTime: '20:00', endTime: '20:50'),
  JwLayoutUnit(index: 11, startTime: '21:00', endTime: '21:50'),
];

class JwSemester {
  final int id;
  final String name;

  const JwSemester({required this.id, required this.name});

  Map<String, dynamic> toJson() => {'id': id, 'name': name};

  factory JwSemester.fromJson(Map<String, dynamic> j) => JwSemester(
        id: int.tryParse('${j['id'] ?? 0}') ?? 0,
        name: (j['name'] ?? '').toString(),
      );
}

class JwCourse {
  final String name;
  final String code;
  final String room;
  final String teachers;
  final int weekday; // 1=周一 .. 7=周日
  final int startUnit;
  final int endUnit;
  final String startTime;
  final String endTime;
  final List<int> weeks;
  final String weeksText;
  final double credits;

  const JwCourse({
    required this.name,
    this.code = '',
    this.room = '',
    this.teachers = '',
    required this.weekday,
    required this.startUnit,
    required this.endUnit,
    this.startTime = '',
    this.endTime = '',
    this.weeks = const [],
    this.weeksText = '',
    this.credits = 0,
  });

  bool activeInWeek(int week) => weeks.isEmpty || weeks.contains(week);

  Map<String, dynamic> toJson() => {
        'name': name,
        'code': code,
        'room': room,
        'teachers': teachers,
        'weekday': weekday,
        'startUnit': startUnit,
        'endUnit': endUnit,
        'startTime': startTime,
        'endTime': endTime,
        'weeks': weeks,
        'weeksText': weeksText,
        'credits': credits,
      };

  factory JwCourse.fromJson(Map<String, dynamic> j) => JwCourse(
        name: (j['name'] ?? '课程').toString(),
        code: (j['code'] ?? '').toString(),
        room: (j['room'] ?? '').toString(),
        teachers: (j['teachers'] ?? '').toString(),
        weekday: int.tryParse('${j['weekday'] ?? 1}') ?? 1,
        startUnit: int.tryParse('${j['startUnit'] ?? 1}') ?? 1,
        endUnit: int.tryParse('${j['endUnit'] ?? j['startUnit'] ?? 1}') ?? 1,
        startTime: (j['startTime'] ?? '').toString(),
        endTime: (j['endTime'] ?? '').toString(),
        weeks: (j['weeks'] is List)
            ? (j['weeks'] as List)
                .map((e) => int.tryParse('$e'))
                .whereType<int>()
                .toList()
            : const [],
        weeksText: (j['weeksText'] ?? '').toString(),
        credits: (j['credits'] is num)
            ? (j['credits'] as num).toDouble()
            : double.tryParse('${j['credits'] ?? 0}') ?? 0,
      );
}

class JwExam {
  final String name;
  final String dateTime;
  final String place;
  final String seatNo;
  final String examType;
  final String status;

  const JwExam({
    required this.name,
    this.dateTime = '',
    this.place = '',
    this.seatNo = '',
    this.examType = '',
    this.status = '',
  });

  /// 动态计算距离开考剩余天数（负数为已结束，0 为今天开考，null 为无日期）
  int? daysLeft({DateTime? today}) {
    final m = RegExp(r'(\d{4})-(\d{1,2})-(\d{1,2})').firstMatch(dateTime);
    if (m == null) return null;
    final y = int.tryParse(m.group(1)!);
    final mo = int.tryParse(m.group(2)!);
    final d = int.tryParse(m.group(3)!);
    if (y == null || mo == null || d == null) return null;
    final ref = today ?? DateTime.now();
    final todayDate = DateTime(ref.year, ref.month, ref.day);
    final examDate = DateTime(y, mo, d);
    return examDate.difference(todayDate).inDays;
  }

  Map<String, dynamic> toJson() => {
        'name': name,
        'dateTime': dateTime,
        'place': place,
        'seatNo': seatNo,
        'examType': examType,
        'status': status,
      };

  factory JwExam.fromJson(Map<String, dynamic> j) => JwExam(
        name: (j['name'] ?? '考试').toString(),
        dateTime: (j['dateTime'] ?? '').toString(),
        place: (j['place'] ?? '').toString(),
        seatNo: (j['seatNo'] ?? '').toString(),
        examType: (j['examType'] ?? '').toString(),
        status: (j['status'] ?? '').toString(),
      );
}

class JwProgramCourse {
  final String name;
  final String code;
  final double credits;
  final bool passed;
  final bool requiredCourse;
  final String score;

  const JwProgramCourse({
    required this.name,
    this.code = '',
    this.credits = 0,
    this.passed = false,
    this.requiredCourse = false,
    this.score = '',
  });

  Map<String, dynamic> toJson() => {
        'name': name,
        'code': code,
        'credits': credits,
        'passed': passed,
        'required': requiredCourse,
        'score': score,
      };

  factory JwProgramCourse.fromJson(Map<String, dynamic> j) => JwProgramCourse(
        name: (j['name'] ?? '').toString(),
        code: (j['code'] ?? '').toString(),
        credits: (j['credits'] is num)
            ? (j['credits'] as num).toDouble()
            : double.tryParse('${j['credits'] ?? 0}') ?? 0,
        passed: j['passed'] == true,
        requiredCourse: j['required'] == true,
        score: (j['score'] ?? '').toString(),
      );
}

class JwProgramModule {
  final String name;
  final double requiredCredits;
  final double completedCredits;
  final List<JwProgramCourse> courses;

  const JwProgramModule({
    required this.name,
    this.requiredCredits = 0,
    this.completedCredits = 0,
    this.courses = const [],
  });

  Map<String, dynamic> toJson() => {
        'name': name,
        'requiredCredits': requiredCredits,
        'completedCredits': completedCredits,
        'courses': courses.map((e) => e.toJson()).toList(),
      };

  factory JwProgramModule.fromJson(Map<String, dynamic> j) => JwProgramModule(
        name: (j['name'] ?? '课程模块').toString(),
        requiredCredits: (j['requiredCredits'] is num)
            ? (j['requiredCredits'] as num).toDouble()
            : double.tryParse('${j['requiredCredits'] ?? 0}') ?? 0,
        completedCredits: (j['completedCredits'] is num)
            ? (j['completedCredits'] as num).toDouble()
            : double.tryParse('${j['completedCredits'] ?? 0}') ?? 0,
        courses: (j['courses'] is List)
            ? (j['courses'] as List)
                .whereType<Map>()
                .map((e) => JwProgramCourse.fromJson(Map<String, dynamic>.from(e)))
                .toList()
            : const [],
      );
}

class JwProgram {
  final double requiredCredits;
  final double completedCredits;
  final List<JwProgramModule> modules;

  const JwProgram({
    this.requiredCredits = 0,
    this.completedCredits = 0,
    this.modules = const [],
  });

  double get ratio =>
      requiredCredits > 0 ? (completedCredits / requiredCredits).clamp(0.0, 1.0) : 0.0;

  Map<String, dynamic> toJson() => {
        'requiredCredits': requiredCredits,
        'completedCredits': completedCredits,
        'modules': modules.map((e) => e.toJson()).toList(),
      };

  factory JwProgram.fromJson(Map<String, dynamic> j) => JwProgram(
        requiredCredits: (j['requiredCredits'] is num)
            ? (j['requiredCredits'] as num).toDouble()
            : double.tryParse('${j['requiredCredits'] ?? 0}') ?? 0,
        completedCredits: (j['completedCredits'] is num)
            ? (j['completedCredits'] as num).toDouble()
            : double.tryParse('${j['completedCredits'] ?? 0}') ?? 0,
        modules: (j['modules'] is List)
            ? (j['modules'] as List)
                .whereType<Map>()
                .map((e) => JwProgramModule.fromJson(Map<String, dynamic>.from(e)))
                .toList()
            : const [],
      );
}

class JwProfile {
  final String name;
  final String studentNo;
  final Map<String, String> fields;

  const JwProfile({
    this.name = '',
    this.studentNo = '',
    this.fields = const {},
  });

  bool get isEmpty => name.isEmpty && studentNo.isEmpty && fields.isEmpty;

  Map<String, dynamic> toJson() => {
        'name': name,
        'studentNo': studentNo,
        'fields': fields,
      };

  factory JwProfile.fromJson(Map<String, dynamic> j) => JwProfile(
        name: (j['name'] ?? '').toString(),
        studentNo: (j['studentNo'] ?? '').toString(),
        fields: (j['fields'] is Map)
            ? (j['fields'] as Map).map((k, v) => MapEntry('$k', '$v'))
            : const {},
      );
}

class JwNewsItem {
  final String title;
  final String date;
  final String link;
  final String vpnLink;

  const JwNewsItem({
    required this.title,
    this.date = '',
    required this.link,
    this.vpnLink = '',
  });

  Map<String, dynamic> toJson() => {
        'title': title,
        'date': date,
        'link': link,
        'vpnLink': vpnLink,
      };
}

class JwNewsResult {
  final bool ok;
  final String source;
  final int page;
  final int totalPage;
  final List<JwNewsItem> items;
  final String error;

  const JwNewsResult({
    required this.ok,
    required this.source,
    this.page = 1,
    this.totalPage = 1,
    this.items = const [],
    this.error = '',
  });
}

/// 教务课表与日期辅助算法（完全对齐 HFUTone `src/jwapi.py` & `src/jwschedule.py`）
class JwScheduleUtils {
  /// HFUT 学期 ID 计算：2016-2017 第一学期 = 34，每学期 +20
  static int semesterIdFor(int startYear, int term) =>
      34 + ((startYear - 2016) * 2 + (term - 1)) * 20;

  static String parseSemesterName(int semesterId) {
    final idx = (semesterId - 34) ~/ 20;
    final startYear = 2016 + (idx ~/ 2);
    final term = (idx % 2) + 1;
    return '$startYear-${startYear + 1} 第$term学期';
  }

  static int guessCurrentSemesterId([DateTime? now]) {
    final d = now ?? DateTime.now();
    if (d.month >= 8) return semesterIdFor(d.year, 1);
    if (d.month == 1) return semesterIdFor(d.year - 1, 1);
    return semesterIdFor(d.year - 1, 2);
  }

  static List<JwSemester> recentSemesters([int? centerId]) {
    final c = centerId ?? guessCurrentSemesterId();
    return [
      for (var delta = -4; delta <= 1; delta++)
        JwSemester(
          id: c + delta * 20,
          name: parseSemesterName(c + delta * 20),
        ),
    ].reversed.toList();
  }

  static int computeWeekIndex(String week1Monday, [DateTime? today]) {
    final now = today ?? campusNow();
    final ref = DateTime(now.year, now.month, now.day);
    DateTime? start;
    final m = RegExp(r'^(\d{4})-(\d{1,2})-(\d{1,2})').firstMatch(week1Monday.trim());
    if (m != null) {
      start = DateTime(
        int.parse(m.group(1)!),
        int.parse(m.group(2)!),
        int.parse(m.group(3)!),
      );
    }
    if (start == null) {
      if (ref.month >= 8 || ref.month == 1) {
        final sy = ref.month == 1 ? ref.year - 1 : ref.year;
        final anchor = DateTime(sy, 9, 1);
        final offset = anchor.weekday == DateTime.monday
            ? 0
            : (8 - anchor.weekday);
        start = anchor.add(Duration(days: offset));
      } else {
        final anchor = DateTime(ref.year, 2, 24);
        start = anchor.subtract(Duration(days: anchor.weekday - 1));
      }
    }
    final wk = (ref.difference(start).inDays ~/ 7) + 1;
    return wk.clamp(1, 22);
  }

  static String compressWeeks(List<int> weeks) {
    if (weeks.isEmpty) return '';
    final sorted = weeks.toSet().toList()..sort();
    final ranges = <String>[];
    var s = sorted.first;
    var prev = sorted.first;
    for (var i = 1; i < sorted.length; i++) {
      final w = sorted[i];
      if (w == prev + 1) {
        prev = w;
      } else {
        ranges.add(s == prev ? '$s' : '$s-$prev');
        s = prev = w;
      }
    }
    ranges.add(s == prev ? '$s' : '$s-$prev');
    return '${ranges.join(",")}周';
  }

  static String normalizeCourseName(String name) {
    var s = name.trim().toLowerCase();
    if (s.isEmpty) return '';
    s = s.replaceAll(RegExp(r'[（(][^（）()]{0,16}[）)]'), '');
    s = s.replaceAll(RegExp(r'[\[【][^\]】]{0,16}[\]】]'), '');
    s = s.replaceAll(RegExp(r'[\s·•\-—_:：,，.。/\\]+'), '');
    return s;
  }

  static bool courseNamesMatch(String a, String b) {
    final na = normalizeCourseName(a);
    final nb = normalizeCourseName(b);
    if (na.length < 2 || nb.length < 2) return false;
    return na == nb || na.contains(nb) || nb.contains(na);
  }

  static String maskIdNo(String raw) {
    final s = raw.trim();
    if (s.length >= 15) {
      return '${s.substring(0, 6)}********${s.substring(s.length - 4)}';
    }
    return s;
  }

  static int? hhmmToMin(String s) {
    final m = RegExp(r'^(\d{1,2}):(\d{2})$').firstMatch(s.trim());
    if (m == null) return null;
    final h = int.parse(m.group(1)!);
    final mi = int.parse(m.group(2)!);
    if (h < 0 || h > 23 || mi < 0 || mi > 59) return null;
    return h * 60 + mi;
  }
}
