import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import '../app_controller.dart';
import '../models/course.dart';
import 'common.dart';
import 'course_search.dart';
import 'jw_page.dart';
import 'phone_ui.dart';
import '../services/campus_time.dart';

class PhoneCalendar extends StatelessWidget {
  final AppController app;
  final ValueChanged<Course> onOpen;
  const PhoneCalendar({super.key, required this.app, required this.onOpen});
  @override
  Widget build(BuildContext context) {
    final date = app.calendarDate;
    final monday = DateUtils.dateOnly(
      date,
    ).subtract(Duration(days: date.weekday - 1));
    final data = app.filteredCourses;
    final lessons = data.where((c) => c.occursOn(date)).toList()
      ..sort((a, b) => (a.start ?? date).compareTo(b.start ?? date));
    final p = context.palette;
    final filtered = app.subject.isNotEmpty || app.status != null;
    final scroll = CustomScrollView(
      key: const PageStorageKey('phone-calendar'),
      physics: const AlwaysScrollableScrollPhysics(),
      keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
      slivers: [
        SliverToBoxAdapter(
          child: Column(
            children: [
              Row(
                children: [
                  Expanded(
                    child: Align(
                      alignment: Alignment.centerLeft,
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
                        icon: const Icon(Icons.expand_more, size: 18),
                        iconAlignment: IconAlignment.end,
                        label: Text(
                          DateFormat('yyyy 年 M 月').format(date),
                          style: const TextStyle(
                            fontSize: 18,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    ),
                  ),
                  TextButton(
                    onPressed: () => app.selectDate(campusNow()),
                    child: const Text('今天'),
                  ),
                  IconButton(
                    tooltip: '上一周',
                    onPressed: () =>
                        app.selectDate(date.subtract(const Duration(days: 7))),
                    icon: const Icon(Icons.chevron_left),
                  ),
                  IconButton(
                    tooltip: '下一周',
                    onPressed: () =>
                        app.selectDate(date.add(const Duration(days: 7))),
                    icon: const Icon(Icons.chevron_right),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              JwHomeSummaryStrip(app: app),
              Row(
                children: List.generate(7, (i) {
                  final day = monday.add(Duration(days: i));
                  final selected = DateUtils.isSameDay(date, day);
                  final today = DateUtils.isSameDay(campusNow(), day);
                  final count = data.where((c) => c.occursOn(day)).length;
                  return Expanded(
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 2),
                      child: Semantics(
                        selected: selected,
                        label: '${DateFormat('M月d日').format(day)}，$count 节课',
                        child: Material(
                          color: selected ? p.accent : p.panel,
                          borderRadius: BorderRadius.circular(12),
                          child: InkWell(
                            borderRadius: BorderRadius.circular(12),
                            onTap: () => app.selectDate(day),
                            child: Padding(
                              padding: const EdgeInsets.symmetric(vertical: 10),
                              child: Column(
                                children: [
                                  Text(
                                    ['一', '二', '三', '四', '五', '六', '日'][i],
                                    style: TextStyle(
                                      fontSize: 11,
                                      color: selected
                                          ? Theme.of(
                                              context,
                                            ).colorScheme.onPrimary
                                          : p.mutedText,
                                    ),
                                  ),
                                  const SizedBox(height: 6),
                                  Text(
                                    '${day.day}',
                                    style: TextStyle(
                                      fontSize: 18,
                                      fontWeight: FontWeight.w600,
                                      color: selected
                                          ? Theme.of(
                                              context,
                                            ).colorScheme.onPrimary
                                          : today
                                          ? p.accent
                                          : p.ink,
                                    ),
                                  ),
                                  const SizedBox(height: 6),
                                  Container(
                                    width: 4,
                                    height: 4,
                                    decoration: BoxDecoration(
                                      shape: BoxShape.circle,
                                      color: count == 0
                                          ? Colors.transparent
                                          : selected
                                          ? Theme.of(
                                              context,
                                            ).colorScheme.onPrimary
                                          : p.accent,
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
                }),
              ),
              const SizedBox(height: 16),
              Row(
                children: [
                  Expanded(
                    child: CourseSearchField(
                      value: app.query,
                      hint: '搜索课程或教师',
                      onChanged: (v) => app.filter(query: v),
                    ),
                  ),
                  const SizedBox(width: 8),
                  IconButton.filledTonal(
                    tooltip: '筛选课程',
                    isSelected: filtered,
                    onPressed: () => showPhoneFilters(context, app),
                    icon: Icon(filtered ? Icons.filter_alt : Icons.tune),
                  ),
                ],
              ),
              Padding(
                padding: const EdgeInsets.symmetric(
                  vertical: 16,
                  horizontal: 2,
                ),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        DateFormat('M 月 d 日 · EEEE', 'zh_CN').format(date),
                        style: const TextStyle(fontWeight: FontWeight.w600),
                      ),
                    ),
                    Text(
                      '${lessons.length} 节课',
                      style: TextStyle(fontSize: 12, color: p.mutedText),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
        if (lessons.isEmpty)
          SliverFillRemaining(
            hasScrollBody: false,
            child: EmptyState(
              title: app.courses.isEmpty ? '把课堂放进日历' : '这一天没有课程',
              detail: app.courses.isEmpty
                  ? '登录并同步课程，查看课堂与回放。'
                  : '点击上方日期切换；点月份可选择任意日期。',
              action: app.query.isNotEmpty || filtered
                  ? TextButton(
                      onPressed: app.clearFilters,
                      child: const Text('清除筛选'),
                    )
                  : null,
            ),
          )
        else
          SliverList.builder(
            itemCount: lessons.length,
            itemBuilder: (context, i) => PhoneLessonCard(
              app: app,
              course: lessons[i],
              onTap: () => onOpen(lessons[i]),
            ),
          ),
        const SliverToBoxAdapter(child: SizedBox(height: 12)),
      ],
    );
    return app.connected
        ? RefreshIndicator(
            onRefresh: () => guarded(context, app.refresh),
            child: scroll,
          )
        : scroll;
  }
}
