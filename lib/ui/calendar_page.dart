import 'dart:math';
import 'package:flutter/foundation.dart';
import '../services/calendar_layout.dart';
import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import '../app_controller.dart';
import '../models/course.dart';
import 'common.dart';
import 'course_visibility.dart';
import 'course_search.dart';
import 'jw_page.dart';
import 'phone_calendar.dart';
import 'phone_ui.dart';
import '../services/campus_time.dart';

class CalendarPage extends StatefulWidget {
  final AppController app;
  final void Function(Course) onOpen;
  const CalendarPage({super.key, required this.app, required this.onOpen});
  @override
  State<CalendarPage> createState() => _CalendarPageState();
}

class _CalendarPageState extends State<CalendarPage> {
  int mode = 0;
  bool _initialModeSet = false;
  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!_initialModeSet) {
      mode = MediaQuery.sizeOf(context).width < 680 ? 2 : 0;
      _initialModeSet = true;
    }
  }

  List<Course>? _layoutCourses;
  DateTime? _layoutMonday;
  CalendarWeekLayout? _layout;
  AppController get app => widget.app;
  DateTime get date => app.calendarDate;
  DateTime get monday => DateTime(
    date.year,
    date.month,
    date.day,
  ).subtract(Duration(days: date.weekday - 1));
  void move(int direction) {
    app.selectDate(
      mode == 1
          ? DateTime(date.year, date.month + direction, 1)
          : date.add(Duration(days: direction * (mode == 2 ? 1 : 7))),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (phoneLayout(context)) {
      return PhoneCalendar(app: app, onOpen: widget.onOpen);
    }
    final data = app.filteredCourses;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        ToolbarSurface(
          child: Wrap(
            spacing: 4,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Tooltip(
                message: '选择日期',
                child: TextButton.icon(
                  onPressed: () async {
                    final picked = await showDatePicker(
                      context: context,
                      initialDate: date,
                      firstDate: DateTime(2000),
                      lastDate: DateTime(2100, 12, 31),
                    );
                    if (picked != null) app.selectDate(picked);
                  },
                  icon: Icon(Icons.calendar_today_outlined, size: 17),
                  label: Text(
                    mode == 2
                        ? DateFormat('yyyy 年 M 月 d 日').format(date)
                        : DateFormat('yyyy 年 M 月').format(date),
                    style: TextStyle(fontSize: 18, fontWeight: FontWeight.w600),
                  ),
                ),
              ),
              SizedBox(width: 4),
              IconButton(
                onPressed: () => move(-1),
                tooltip: mode == 2
                    ? '前一天'
                    : mode == 1
                    ? '上个月'
                    : '上一周',
                icon: Icon(Icons.chevron_left),
              ),
              IconButton(
                onPressed: () => move(1),
                tooltip: mode == 2
                    ? '后一天'
                    : mode == 1
                    ? '下个月'
                    : '下一周',
                icon: Icon(Icons.chevron_right),
              ),
              TextButton(
                onPressed: () => app.selectDate(campusNow()),
                child: Text('今天'),
              ),
              SizedBox(width: 8),
              HiddenCoursesButton(app: app),
              SizedBox(width: 8),
              SegmentedButton<int>(
                segments: [
                  ButtonSegment(value: 0, label: Text('周历')),
                  ButtonSegment(value: 1, label: Text('月历')),
                  ButtonSegment(value: 2, label: Text('日程')),
                ],
                selected: {mode},
                showSelectedIcon: false,
                onSelectionChanged: (s) => setState(() => mode = s.first),
              ),
            ],
          ),
        ),
        SizedBox(height: 14),
        JwHomeSummaryStrip(app: app),
        _filters(),
        SizedBox(height: 16),
        Expanded(
          child: AnimatedSwitcher(
            duration: MediaQuery.disableAnimationsOf(context)
                ? Duration.zero
                : const Duration(milliseconds: 180),
            switchInCurve: Curves.easeOutCubic,
            switchOutCurve: Curves.easeIn,
            layoutBuilder: (current, previous) => Stack(
              fit: StackFit.expand,
              children: [...previous, if (current != null) current],
            ),
            child: KeyedSubtree(
              key: ValueKey((mode, data.isEmpty)),
              child: data.isEmpty
                  ? EmptyState(
                      title: app.courses.isEmpty ? '把课堂放进日历' : '没有匹配的课程',
                      detail: app.courses.isEmpty
                          ? '登录并同步课程后，可查看历史课堂和未来安排。'
                          : '调整筛选条件，或在「隐藏管理」中恢复课程。',
                      action: app.courses.isEmpty
                          ? null
                          : TextButton(
                              onPressed: app.clearFilters,
                              child: Text('清除筛选'),
                            ),
                    )
                  : switch (mode) {
                      1 => _wideCalendar(data, month: true),
                      2 => _agenda(data),
                      _ => _wideCalendar(data),
                    },
            ),
          ),
        ),
        if (app.query.isNotEmpty ||
            app.subject.isNotEmpty ||
            app.status != null)
          Align(
            alignment: Alignment.centerRight,
            child: TextButton(onPressed: app.clearFilters, child: Text('清除筛选')),
          ),
      ],
    );
  }

  Widget _filters() {
    final search = CourseSearchField(
      value: app.query,
      onChanged: (q) => app.filter(query: q),
      hint: '搜索课程、教师或教室',
    );
    final subject = DropdownButtonFormField<String>(
      key: ValueKey(app.subject),
      initialValue: app.subject,
      decoration: InputDecoration(
        isDense: true,
        prefixIcon: Icon(Icons.school_outlined, size: 18),
      ),
      isExpanded: true,
      items: [
        DropdownMenuItem(value: '', child: Text('全部课程')),
        ...app.subjects.map(
          (s) => DropdownMenuItem(
            value: s,
            child: Text(s, overflow: TextOverflow.ellipsis),
          ),
        ),
      ],
      onChanged: (s) => app.filter(subject: s),
    );
    final status = SizedBox(
      width: 128,
      child: DropdownButtonFormField<int>(
        key: ValueKey(app.status),
        initialValue: app.status ?? 0,
        decoration: InputDecoration(isDense: true),
        items: [
          DropdownMenuItem(value: 0, child: Text('全部状态')),
          DropdownMenuItem(value: 1, child: Text('未开始')),
          DropdownMenuItem(value: 2, child: Text('进行中')),
          DropdownMenuItem(value: 3, child: Text('已结束')),
        ],
        onChanged: (s) =>
            app.filter(status: s == 0 ? null : s, clearStatus: s == 0),
      ),
    );
    return LayoutBuilder(
      builder: (context, bounds) => bounds.maxWidth < 600
          ? Column(
              children: [
                search,
                const SizedBox(height: 8),
                Row(
                  children: [
                    Expanded(child: subject),
                    const SizedBox(width: 8),
                    status,
                  ],
                ),
              ],
            )
          : Row(
              children: [
                SizedBox(width: 220, child: search),
                const SizedBox(width: 10),
                Expanded(child: subject),
                const SizedBox(width: 10),
                status,
              ],
            ),
    );
  }

  Widget _wideCalendar(List<Course> data, {bool month = false}) =>
      LayoutBuilder(
        builder: (context, bounds) {
          final content = month ? _month(data) : _week(data);
          if (bounds.maxWidth >= 680) return content;
          return SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: SizedBox(
              width: 780,
              height: bounds.maxHeight,
              child: content,
            ),
          );
        },
      );
  Widget _week(List<Course> courses) {
    final startOfWeek = monday;
    if (_layout == null ||
        _layoutMonday != startOfWeek ||
        !listEquals(_layoutCourses, courses)) {
      _layout = CalendarWeekLayout(courses, startOfWeek);
      _layoutMonday = startOfWeek;
      _layoutCourses = List.of(courses);
    }
    final layout = _layout!;
    const hourHeight = 62.0;
    final height = (layout.lastHour - layout.firstHour) * hourHeight;
    return Panel(
      padding: EdgeInsets.zero,
      child: Column(
        children: [
          SizedBox(
            height: 64,
            child: Row(
              children: [
                const SizedBox(width: 58),
                ...List.generate(7, (i) {
                  final day = startOfWeek.add(Duration(days: i));
                  final today = DateUtils.isSameDay(day, campusNow());
                  return Expanded(
                    child: InkWell(
                      onTap: () {
                        app.selectDate(day);
                        setState(() => mode = 2);
                      },
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Text(
                            ['周一', '周二', '周三', '周四', '周五', '周六', '周日'][i],
                            style: TextStyle(
                              color: context.palette.mutedText,
                              fontSize: 11,
                            ),
                          ),
                          const SizedBox(height: 5),
                          Container(
                            width: 28,
                            height: 28,
                            alignment: Alignment.center,
                            decoration: BoxDecoration(
                              color: today
                                  ? context.palette.accent
                                  : Colors.transparent,
                              borderRadius: BorderRadius.circular(5),
                            ),
                            child: Text(
                              '${day.day}',
                              style: TextStyle(
                                color: today
                                    ? Theme.of(context).colorScheme.onPrimary
                                    : context.palette.ink,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  );
                }),
              ],
            ),
          ),
          Expanded(
            child: LayoutBuilder(
              builder: (context, bounds) {
                final columnWidth = (bounds.maxWidth - 58) / 7;
                return SingleChildScrollView(
                  child: RepaintBoundary(
                    child: SizedBox(
                      height: height,
                      child: Stack(
                        children: [
                          Positioned.fill(
                            child: CustomPaint(
                              painter: _WeekGridPainter(
                                context.palette.lineColor.withValues(
                                  alpha: .65,
                                ),
                                layout.lastHour - layout.firstHour,
                              ),
                            ),
                          ),
                          ...List.generate(
                            layout.lastHour - layout.firstHour,
                            (i) => Positioned(
                              top: i * hourHeight + 8,
                              left: 12,
                              child: Text(
                                '${(i + layout.firstHour).toString().padLeft(2, '0')}:00',
                                style: TextStyle(
                                  color: context.palette.mutedText,
                                  fontSize: 10,
                                ),
                              ),
                            ),
                          ),
                          for (var day = 0; day < 7; day++)
                            ...layout.days[day].map((event) {
                              final boundary = startOfWeek.add(
                                Duration(days: day),
                              );
                              final top =
                                  (event.start.difference(boundary).inMinutes /
                                          60 -
                                      layout.firstHour) *
                                  hourHeight;
                              final eventHeight = max(
                                48.0,
                                event.end.difference(event.start).inMinutes /
                                        60 *
                                        hourHeight -
                                    4,
                              );
                              final laneWidth = columnWidth / event.lanes;
                              return Positioned(
                                top: top.clamp(0, height - 48),
                                left:
                                    58 +
                                    day * columnWidth +
                                    event.lane * laneWidth +
                                    3,
                                width: max(10, laneWidth - 6),
                                height: min(
                                  eventHeight,
                                  height - top.clamp(0, height - 48),
                                ),
                                child: _event(event.course),
                              );
                            }),
                        ],
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
        ],
      ),
    );
  }

  Widget _event(Course course) {
    final color = courseColor(context, course);
    return CourseVisibilityTarget(
      app: app,
      course: course,
      child: Tooltip(
        message:
            '${app.courseVisibility.isHidden(course) ? '已隐藏 · ' : ''}${course.name}\n${timeLabel(course)}\n右键可隐藏或恢复',
        child: Material(
          color: color.withValues(alpha: course.status == 3 ? .09 : .15),
          borderRadius: BorderRadius.circular(8),
          child: InkWell(
            onTap: () => widget.onOpen(course),
            borderRadius: BorderRadius.circular(8),
            child: Container(
              padding: EdgeInsets.all(8),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(8),
                border: Border(left: BorderSide(color: color, width: 3)),
              ),
              child: LayoutBuilder(
                builder: (context, bounds) => Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '${app.courseVisibility.isHidden(course) ? '已隐藏 · ' : ''}${course.subject}',
                      maxLines: bounds.maxHeight < 70 ? 1 : 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12,
                        height: 1.35,
                        color: color,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    if (bounds.maxHeight >= 66) ...[
                      SizedBox(height: 5),
                      Text(
                        course.classroom,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: context.palette.mutedText,
                          fontSize: 10,
                        ),
                      ),
                    ],
                    Spacer(),
                    Text(
                      timeLabel(course),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: context.palette.mutedText,
                        fontSize: 10,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _month(List<Course> courses) {
    final first = DateTime(date.year, date.month, 1);
    final gridStart = first.subtract(Duration(days: first.weekday - 1));
    return Panel(
      padding: EdgeInsets.zero,
      child: Column(
        children: [
          SizedBox(
            height: 38,
            child: Row(
              children: ['周一', '周二', '周三', '周四', '周五', '周六', '周日']
                  .map(
                    (d) => Expanded(
                      child: Center(
                        child: Text(
                          d,
                          style: TextStyle(
                            color: context.palette.mutedText,
                            fontSize: 12,
                          ),
                        ),
                      ),
                    ),
                  )
                  .toList(),
            ),
          ),
          Expanded(
            child: LayoutBuilder(
              builder: (context, bounds) => GridView.builder(
                physics: ClampingScrollPhysics(),
                itemCount: 42,
                gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                  crossAxisCount: 7,
                  mainAxisExtent: max(76, bounds.maxHeight / 6),
                ),
                itemBuilder: (context, i) {
                  final day = gridStart.add(Duration(days: i));
                  final events = courses.where((c) => c.occursOn(day)).toList();
                  final shown = bounds.maxHeight / 6 < 90 ? 1 : 2;
                  return InkWell(
                    onTap: () {
                      app.selectDate(day);
                      setState(() => mode = 2);
                    },
                    child: Container(
                      padding: EdgeInsets.all(7),
                      decoration: BoxDecoration(
                        border: Border.all(
                          color: context.palette.lineColor.withValues(
                            alpha: .45,
                          ),
                        ),
                        color: DateUtils.isSameDay(day, campusNow())
                            ? context.palette.accent.withValues(alpha: .07)
                            : null,
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            '${day.day}',
                            style: TextStyle(
                              fontSize: 12,
                              color: day.month == date.month
                                  ? context.palette.ink
                                  : context.palette.mutedText.withValues(
                                      alpha: .4,
                                    ),
                            ),
                          ),
                          SizedBox(height: 3),
                          ...events
                              .take(shown)
                              .map(
                                (c) => Padding(
                                  padding: EdgeInsets.only(top: 3),
                                  child: InkWell(
                                    onTap: () => widget.onOpen(c),
                                    child: Text(
                                      c.subject,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: 10,
                                        color: courseColor(context, c),
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                          if (events.length > shown &&
                              bounds.maxHeight / 6 >= 80)
                            Text(
                              '+${events.length - shown} 节',
                              style: TextStyle(
                                color: context.palette.mutedText,
                                fontSize: 9,
                              ),
                            ),
                        ],
                      ),
                    ),
                  );
                },
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _agenda(List<Course> courses) {
    final dayCourses = courses.where((c) => c.occursOn(date)).toList();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          DateFormat('M 月 d 日 · EEEE', 'zh_CN').format(date),
          style: TextStyle(fontSize: 16),
        ),
        SizedBox(height: 16),
        Expanded(
          child: dayCourses.isEmpty
              ? EmptyState(title: '这一天没有课程', detail: '选择其他日期，或调整筛选条件。')
              : ListView.separated(
                  itemCount: dayCourses.length,
                  separatorBuilder: (_, _) => SizedBox(height: 12),
                  itemBuilder: (context, i) => CourseListRow(
                    title:
                        '${app.courseVisibility.isHidden(dayCourses[i]) ? '已隐藏 · ' : ''}${dayCourses[i].subject}',
                    subtitle:
                        '${dayCourses[i].teacher} · ${dayCourses[i].classroom}',
                    date: dayCourses[i].start == null
                        ? '时间待确认'
                        : DateFormat(
                            'MM/dd E',
                            'zh_CN',
                          ).format(dayCourses[i].start!),
                    time: timeLabel(dayCourses[i]),
                    badge: StatusBadge(dayCourses[i]),
                    actions: CourseVisibilityMenu(
                      app: app,
                      course: dayCourses[i],
                    ),
                    onTap: () => widget.onOpen(dayCourses[i]),
                  ),
                ),
        ),
      ],
    );
  }
}

class _WeekGridPainter extends CustomPainter {
  final Color color;
  final int hours;
  _WeekGridPainter(this.color, this.hours);
  @override
  void paint(Canvas canvas, Size size) {
    final pen = Paint()
      ..color = color
      ..strokeWidth = 1;
    final width = (size.width - 58) / 7;
    for (var hour = 0; hour <= hours; hour++) {
      canvas.drawLine(
        Offset(58, hour * 62.0),
        Offset(size.width, hour * 62.0),
        pen,
      );
    }
    for (var day = 0; day <= 7; day++) {
      final x = 58 + width * day;
      canvas.drawLine(Offset(x, 0), Offset(x, size.height), pen);
    }
  }

  @override
  bool shouldRepaint(_WeekGridPainter oldDelegate) =>
      oldDelegate.color != color || oldDelegate.hours != hours;
}
