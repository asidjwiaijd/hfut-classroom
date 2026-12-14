import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';

import '../app_controller.dart';
import '../models/jw_models.dart';
import '../services/jw_service.dart';
import '../services/webvpn_codec.dart';
import 'common.dart';

/// 工大教务（完整移植 HFUTone 教务模块）：
/// 周课表 · 考试倒计时 · 教务通知 · 培养方案 · 学籍档案 · WebVPN 链接转换
class JwPage extends StatefulWidget {
  final AppController app;
  const JwPage({super.key, required this.app});

  @override
  State<JwPage> createState() => _JwPageState();
}

class _JwPageState extends State<JwPage> {
  int _tab = 0;
  int? _selectedWeek;

  // 通知公告状态
  String _newsSource = 'jwc';
  String _newsCategory = 'tzgg/jxbzl';
  int _newsPage = 1;
  bool _newsLoading = false;
  JwNewsResult? _newsResult;
  final _newsSearchCtrl = TextEditingController();

  // WebVPN 转换器状态
  final _vpnInputCtrl = TextEditingController();
  String _vpnOutput = '';
  bool _vpnWasWebVpn = false;

  static const _tabs = [
    (Icons.calendar_view_week_outlined, '周课表'),
    (Icons.timer_outlined, '考试'),
    (Icons.campaign_outlined, '通知'),
    (Icons.account_tree_outlined, '培养方案'),
    (Icons.badge_outlined, '档案'),
    (Icons.vpn_lock_outlined, 'WebVPN'),
  ];

  static const _webVpnPresets = [
    ('教务系统', 'http://jxglstu.hfut.edu.cn/eams5-student/home'),
    ('信息门户', 'https://one.hfut.edu.cn/'),
    ('统一认证', 'https://cas.hfut.edu.cn/cas/login'),
    ('智慧教室', 'http://172.31.241.28/'),
    ('图书馆', 'https://lib.hfut.edu.cn/'),
    ('宣城教务', 'https://xcjwb.hfut.edu.cn/'),
  ];

  JwService get _jw => widget.app.jw;

  @override
  void dispose() {
    _newsSearchCtrl.dispose();
    _vpnInputCtrl.dispose();
    super.dispose();
  }

  int get _activeWeek {
    final base = _jw.displayWeek;
    return (_selectedWeek ?? (base > 0 ? base : 1)).clamp(1, 22);
  }

  Future<void> _loadNews({int? page, String? keyword}) async {
    if (_newsLoading) return;
    setState(() => _newsLoading = true);
    try {
      final pg = page ?? _newsPage;
      final res = await _jw.fetchNews(
        source: _newsSource,
        category: _newsCategory,
        page: pg,
        keyword: keyword ?? _newsSearchCtrl.text,
      );
      if (!mounted) return;
      setState(() {
        _newsPage = pg;
        _newsResult = res;
      });
    } finally {
      if (mounted) setState(() => _newsLoading = false);
    }
  }

  void _convertWebVpn(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) {
      setState(() {
        _vpnOutput = '';
        _vpnWasWebVpn = false;
      });
      return;
    }
    final wasVpn = WebVpnCodec.isWebVpnUrl(trimmed);
    final res = WebVpnCodec.smartConvert(trimmed);
    setState(() {
      _vpnOutput = res;
      _vpnWasWebVpn = wasVpn;
    });
  }

  Future<void> _openUrl(String url) async {
    final uri = Uri.tryParse(url);
    if (uri == null) return;
    try {
      await launchUrl(uri, mode: LaunchMode.externalApplication);
    } catch (e) {
      if (mounted) toast(context, '打开链接失败：$e', error: true);
    }
  }

  Future<void> _showAccountDialog() async {
    final userCtrl = TextEditingController(
      text: _jw.username.isNotEmpty ? _jw.username : widget.app.username,
    );
    final pwdCtrl = TextEditingController(text: _jw.savedPassword);
    final capCtrl = TextEditingController();
    var useVpn = _jw.useWebVpn;
    var obscure = true;

    await showDialog<void>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setModal) => AnimatedBuilder(
          animation: _jw,
          builder: (ctx, _) {
            final p = ctx.palette;
            return AlertDialog(
              title: const Text('统一身份认证账号'),
              content: SizedBox(
                width: 380,
                child: SingleChildScrollView(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Text(
                        '用于同步合肥工业大学教务课表、考试倒计时、培养方案与学籍档案，密码仅保存在本机安全存储中。',
                        style: TextStyle(fontSize: 12, color: p.mutedText),
                      ),
                      const SizedBox(height: 14),
                      TextField(
                        controller: userCtrl,
                        decoration: const InputDecoration(
                          labelText: '学号 / 工号',
                          prefixIcon: Icon(Icons.person_outline, size: 18),
                        ),
                      ),
                      const SizedBox(height: 10),
                      TextField(
                        controller: pwdCtrl,
                        obscureText: obscure,
                        decoration: InputDecoration(
                          labelText: '统一身份认证密码',
                          prefixIcon: const Icon(Icons.lock_outline, size: 18),
                          suffixIcon: IconButton(
                            onPressed: () => setModal(() => obscure = !obscure),
                            icon: Icon(
                              obscure
                                  ? Icons.visibility_outlined
                                  : Icons.visibility_off_outlined,
                              size: 18,
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(height: 8),
                      SwitchListTile(
                        dense: true,
                        contentPadding: EdgeInsets.zero,
                        value: useVpn,
                        onChanged: (v) => setModal(() => useVpn = v),
                        title: const Text('通过校外 WebVPN 访问教务', style: TextStyle(fontSize: 13)),
                        subtitle: Text(
                          '校内校园网建议关闭，直连更稳',
                          style: TextStyle(fontSize: 11, color: p.mutedText),
                        ),
                      ),
                      if (_jw.needsCaptcha || _jw.captchaImage != null) ...[
                        const SizedBox(height: 10),
                        Row(
                          children: [
                            Expanded(
                              child: TextField(
                                controller: capCtrl,
                                decoration: const InputDecoration(
                                  labelText: '图形验证码',
                                  prefixIcon: Icon(Icons.verified_user_outlined, size: 18),
                                ),
                              ),
                            ),
                            const SizedBox(width: 8),
                            InkWell(
                              onTap: () => _jw.refreshCaptcha(),
                              child: Container(
                                height: 42,
                                width: 108,
                                alignment: Alignment.center,
                                decoration: BoxDecoration(
                                  border: Border.all(color: p.lineColor),
                                  borderRadius: BorderRadius.circular(6),
                                ),
                                child: _jw.captchaImage != null
                                    ? Image.memory(_jw.captchaImage!, fit: BoxFit.contain)
                                    : Text('点击刷新', style: TextStyle(fontSize: 11, color: p.mutedText)),
                              ),
                            ),
                          ],
                        ),
                      ],
                      if (_jw.lastError.isNotEmpty) ...[
                        const SizedBox(height: 10),
                        Text(
                          _jw.lastError,
                          style: TextStyle(fontSize: 12, color: p.errorColor),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.of(ctx).pop(),
                  child: const Text('取消'),
                ),
                FilledButton(
                  onPressed: _jw.busy
                      ? null
                      : () async {
                          await widget.app.saveJwCredentials(
                            userCtrl.text,
                            pwdCtrl.text,
                            useWebVpn: useVpn,
                          );
                          final ok = await _jw.login(captcha: capCtrl.text);
                          if (!ctx.mounted) return;
                          if (ok) {
                            Navigator.of(ctx).pop();
                            unawaited(_jw.syncAll());
                          } else {
                            setModal(() {});
                          }
                        },
                  child: Text(_jw.busy ? '登录中…' : '保存并同步'),
                ),
              ],
            );
          },
        ),
      ),
    );
    userCtrl.dispose();
    pwdCtrl.dispose();
    capCtrl.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _jw,
      builder: (context, _) {
        final p = context.palette;
        final compact = MediaQuery.sizeOf(context).width < 760;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _buildHeader(context, p, compact),
            const SizedBox(height: 10),
            _buildTabBar(p),
            if (_jw.lastError.isNotEmpty) ...[
              const SizedBox(height: 8),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                decoration: BoxDecoration(
                  color: p.errorColor.withValues(alpha: .1),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Row(
                  children: [
                    Icon(Icons.error_outline, size: 16, color: p.errorColor),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        _jw.lastError,
                        style: TextStyle(fontSize: 12, color: p.errorColor),
                      ),
                    ),
                  ],
                ),
              ),
            ],
            const SizedBox(height: 10),
            Expanded(
              child: switch (_tab) {
                0 => _buildTimetableTab(context, p, compact),
                1 => _buildExamsTab(context, p),
                2 => _buildNewsTab(context, p),
                3 => _buildProgramTab(context, p),
                4 => _buildProfileTab(context, p),
                _ => _buildWebVpnTab(context, p),
              },
            ),
          ],
        );
      },
    );
  }

  Widget _buildHeader(BuildContext context, AppPalette p, bool compact) {
    final probeColor = _jw.lastProbeOk == true
        ? p.successColor
        : _jw.lastProbeOk == false
            ? p.errorColor
            : p.mutedText;
    final probeText = _jw.lastProbeOk == true
        ? '会话保活正常'
        : _jw.lastProbeOk == false
            ? '会话待续期'
            : '点击探活';

    return Panel(
      padding: EdgeInsets.symmetric(horizontal: compact ? 12 : 16, vertical: 10),
      child: Wrap(
        spacing: 10,
        runSpacing: 8,
        crossAxisAlignment: WrapCrossAlignment.center,
        alignment: WrapAlignment.spaceBetween,
        children: [
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.menu_book_outlined, size: 20, color: p.accent),
              const SizedBox(width: 8),
              Flexible(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Wrap(
                      spacing: 8,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        const Text(
                          '工大教务',
                          style: TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
                        ),
                        if (_jw.currentWeek > 0)
                          Container(
                            padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                            decoration: BoxDecoration(
                              color: p.accent.withValues(alpha: .14),
                              borderRadius: BorderRadius.circular(999),
                            ),
                            child: Text(
                              '第 ${_jw.currentWeek} 周',
                              style: TextStyle(
                                fontSize: 11,
                                color: p.accent,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                      ],
                    ),
                    Text(
                      _jw.statusMessage.isNotEmpty
                          ? _jw.statusMessage
                          : (_jw.username.isNotEmpty
                              ? '当前账号：${_jw.username} · ${_jw.courses.length} 门课 · ${_jw.exams.length} 场考试'
                              : '未绑定教务账号 · 课表、考试倒计时、通知与 WebVPN'),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 11.5, color: p.mutedText),
                    ),
                  ],
                ),
              ),
            ],
          ),
          Wrap(
            spacing: 8,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              InkWell(
                borderRadius: BorderRadius.circular(999),
                onTap: _jw.busy
                    ? null
                    : () async {
                        final ok = await _jw.probeAlive();
                        if (!context.mounted) return;
                        toast(
                          context,
                          ok == true
                              ? '教务会话保活正常'
                              : ok == false
                                  ? '教务会话已过期，可点击「同步教务」自动续期'
                                  : '无法连接教务服务器（请检查校园网/WebVPN）',
                          error: ok == false,
                        );
                      },
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                  decoration: BoxDecoration(
                    color: probeColor.withValues(alpha: .12),
                    borderRadius: BorderRadius.circular(999),
                    border: Border.all(color: probeColor.withValues(alpha: .35)),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Icons.circle, size: 7, color: probeColor),
                      const SizedBox(width: 6),
                      Text(
                        probeText,
                        style: TextStyle(
                          fontSize: 11.5,
                          color: probeColor,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              OutlinedButton.icon(
                onPressed: _showAccountDialog,
                icon: const Icon(Icons.key_outlined, size: 16),
                label: Text(_jw.username.isEmpty ? '统一认证账号' : '账号设置'),
              ),
              FilledButton.icon(
                onPressed: _jw.busy
                    ? null
                    : () async {
                        if (!_jw.hasPassword && _jw.lastProbeOk != true) {
                          await _showAccountDialog();
                          return;
                        }
                        await _jw.syncAll();
                      },
                icon: _jw.busy
                    ? const SizedBox(
                        width: 14,
                        height: 14,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.sync, size: 16),
                label: Text(_jw.busy ? '同步中…' : '同步教务'),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildTabBar(AppPalette p) {
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      child: Row(
        children: List.generate(_tabs.length, (i) {
          final selected = _tab == i;
          final (icon, label) = _tabs[i];
          final badge = i == 1 && _jw.upcomingExams.isNotEmpty
              ? ' (${_jw.upcomingExams.length})'
              : '';
          return Padding(
            padding: const EdgeInsets.only(right: 8),
            child: ChoiceChip(
              selected: selected,
              showCheckmark: false,
              avatar: Icon(
                icon,
                size: 16,
                color: selected ? p.accent : p.mutedText,
              ),
              label: Text('$label$badge'),
              onSelected: (_) {
                setState(() => _tab = i);
                if (i == 2 && _newsResult == null && !_newsLoading) {
                  unawaited(_loadNews(page: 1));
                }
              },
            ),
          );
        }),
      ),
    );
  }

  // -------------------- 1. 周课表 --------------------

  Widget _buildTimetableTab(BuildContext context, AppPalette p, bool compact) {
    if (_jw.courses.isEmpty) {
      return EmptyState(
        icon: Icons.calendar_view_week_outlined,
        title: '暂无教务课表数据',
        detail: '点击上方「统一认证账号」登录工大教务系统，即可同步本学期完整周课表与作息时间。',
        action: FilledButton.icon(
          onPressed: _showAccountDialog,
          icon: const Icon(Icons.login, size: 16),
          label: const Text('登录并同步教务'),
        ),
      );
    }

    final wk = _activeWeek;
    final weekCourses = _jw.courses.where((c) => c.activeInWeek(wk)).toList()
      ..sort((a, b) {
        final d = a.weekday.compareTo(b.weekday);
        return d != 0 ? d : a.startUnit.compareTo(b.startUnit);
      });
    final nextExam = _jw.nextExam;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (nextExam != null) ...[
          _ExamCountdownBanner(
            exam: nextExam,
            compact: true,
            onTap: () => setState(() => _tab = 1),
          ),
          const SizedBox(height: 8),
        ],
        Row(
          children: [
            IconButton(
              tooltip: '上一周',
              onPressed: wk > 1 ? () => setState(() => _selectedWeek = wk - 1) : null,
              icon: const Icon(Icons.chevron_left),
            ),
            Text(
              '第 $wk 周',
              style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
            ),
            IconButton(
              tooltip: '下一周',
              onPressed: wk < 22 ? () => setState(() => _selectedWeek = wk + 1) : null,
              icon: const Icon(Icons.chevron_right),
            ),
            if (_jw.currentWeek > 0 && _selectedWeek != null && _selectedWeek != _jw.currentWeek)
              TextButton(
                onPressed: () => setState(() => _selectedWeek = _jw.currentWeek),
                child: Text('回到本周（第 ${_jw.currentWeek} 周）'),
              ),
            const Spacer(),
            if (_jw.semesters.isNotEmpty)
              DropdownButton<int>(
                value: _jw.semesters.any((s) => s.id == _jw.semesterId)
                    ? _jw.semesterId
                    : _jw.semesters.first.id,
                underline: const SizedBox.shrink(),
                style: TextStyle(fontSize: 12.5, color: p.ink),
                items: _jw.semesters
                    .map((s) => DropdownMenuItem(value: s.id, child: Text(s.name)))
                    .toList(),
                onChanged: _jw.busy
                    ? null
                    : (v) {
                        if (v != null && v != _jw.semesterId) {
                          setState(() => _selectedWeek = null);
                          unawaited(_jw.syncAll(targetSemesterId: v));
                        }
                      },
              ),
          ],
        ),
        const SizedBox(height: 6),
        Expanded(
          child: compact
              ? _buildCompactTimetableList(p, weekCourses)
              : _buildDesktopTimetableGrid(p, weekCourses),
        ),
      ],
    );
  }

  Widget _buildCompactTimetableList(AppPalette p, List<JwCourse> weekCourses) {
    if (weekCourses.isEmpty) {
      return const EmptyState(
        icon: Icons.event_available_outlined,
        title: '本周无排课',
        detail: '可以切换上下周查看其他周次的课程安排。',
      );
    }
    const dayNames = ['', '周一', '周二', '周三', '周四', '周五', '周六', '周日'];
    final todayDow = DateTime.now().weekday;
    return ListView.separated(
      itemCount: weekCourses.length,
      separatorBuilder: (_, __) => const SizedBox(height: 8),
      itemBuilder: (context, i) {
        final c = weekCourses[i];
        final timeText = _unitTimeRange(c.startUnit, c.endUnit);
        final isToday = c.weekday == todayDow && _activeWeek == _jw.currentWeek;
        return Panel(
          padding: const EdgeInsets.all(12),
          child: Row(
            children: [
              Container(
                width: 58,
                padding: const EdgeInsets.symmetric(vertical: 6, horizontal: 4),
                decoration: BoxDecoration(
                  color: (isToday ? p.accent : p.mutedText).withValues(alpha: .12),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Column(
                  children: [
                    Text(
                      dayNames[c.weekday.clamp(1, 7)],
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: isToday ? p.accent : p.ink,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      '${c.startUnit}-${c.endUnit}节',
                      style: TextStyle(fontSize: 11, color: p.mutedText),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      c.name,
                      style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
                    ),
                    const SizedBox(height: 3),
                    Text(
                      [
                        if (c.room.isNotEmpty) c.room,
                        if (c.teachers.isNotEmpty) c.teachers,
                        if (timeText.isNotEmpty) timeText,
                      ].join(' · '),
                      style: TextStyle(fontSize: 12, color: p.mutedText),
                    ),
                  ],
                ),
              ),
              if (c.weeksText.isNotEmpty)
                Text(
                  c.weeksText,
                  style: TextStyle(fontSize: 11, color: p.mutedText),
                ),
            ],
          ),
        );
      },
    );
  }

  Widget _buildDesktopTimetableGrid(AppPalette p, List<JwCourse> weekCourses) {
    const dayNames = ['周一', '周二', '周三', '周四', '周五', '周六', '周日'];
    final todayDow = DateTime.now().weekday;
    final byDay = <int, List<JwCourse>>{
      for (var d = 1; d <= 7; d++) d: [],
    };
    for (final c in weekCourses) {
      if (c.weekday >= 1 && c.weekday <= 7) byDay[c.weekday]!.add(c);
    }

    return Panel(
      padding: const EdgeInsets.all(10),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: List.generate(7, (idx) {
          final dow = idx + 1;
          final items = byDay[dow]!;
          final isToday = dow == todayDow && _activeWeek == _jw.currentWeek;
          return Expanded(
            child: Container(
              margin: EdgeInsets.only(right: idx == 6 ? 0 : 6),
              decoration: BoxDecoration(
                color: isToday ? p.accent.withValues(alpha: .06) : p.canvas.withValues(alpha: .5),
                borderRadius: BorderRadius.circular(8),
                border: Border.all(
                  color: isToday ? p.accent.withValues(alpha: .45) : p.lineColor.withValues(alpha: .7),
                ),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Container(
                    padding: const EdgeInsets.symmetric(vertical: 7),
                    decoration: BoxDecoration(
                      color: isToday ? p.accent.withValues(alpha: .15) : Colors.transparent,
                      borderRadius: const BorderRadius.vertical(top: Radius.circular(7)),
                    ),
                    alignment: Alignment.center,
                    child: Text(
                      isToday ? '${dayNames[idx]} · 今日' : dayNames[idx],
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: isToday ? p.accent : p.ink,
                      ),
                    ),
                  ),
                  Expanded(
                    child: items.isEmpty
                        ? Center(
                            child: Text(
                              '无课',
                              style: TextStyle(fontSize: 11, color: p.mutedText.withValues(alpha: .6)),
                            ),
                          )
                        : ListView.separated(
                            padding: const EdgeInsets.all(6),
                            itemCount: items.length,
                            separatorBuilder: (_, __) => const SizedBox(height: 6),
                            itemBuilder: (_, i) {
                              final c = items[i];
                              final color = _courseTileColor(c.name, p);
                              final time = _unitTimeRange(c.startUnit, c.endUnit);
                              return Container(
                                padding: const EdgeInsets.all(8),
                                decoration: BoxDecoration(
                                  color: color.withValues(alpha: .12),
                                  borderRadius: BorderRadius.circular(6),
                                  border: Border(
                                    left: BorderSide(color: color, width: 3),
                                  ),
                                ),
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      c.name,
                                      maxLines: 2,
                                      overflow: TextOverflow.ellipsis,
                                      style: const TextStyle(
                                        fontSize: 12,
                                        fontWeight: FontWeight.w600,
                                      ),
                                    ),
                                    const SizedBox(height: 3),
                                    Text(
                                      '第${c.startUnit}-${c.endUnit}节${time.isNotEmpty ? ' · $time' : ''}',
                                      style: TextStyle(fontSize: 10.5, color: p.mutedText),
                                    ),
                                    if (c.room.isNotEmpty)
                                      Text(
                                        c.room,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(fontSize: 10.5, color: color),
                                      ),
                                    if (c.teachers.isNotEmpty)
                                      Text(
                                        c.teachers,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(fontSize: 10.5, color: p.mutedText),
                                      ),
                                  ],
                                ),
                              );
                            },
                          ),
                  ),
                ],
              ),
            ),
          );
        }),
      ),
    );
  }

  String _unitTimeRange(int startUnit, int endUnit) {
    final s = _jw.layout.where((u) => u.index == startUnit).firstOrNull;
    final e = _jw.layout.where((u) => u.index == endUnit).firstOrNull;
    if (s == null && e == null) return '';
    return '${s?.startTime ?? ''}–${e?.endTime ?? s?.endTime ?? ''}';
  }

  Color _courseTileColor(String name, AppPalette p) {
    final palette = [
      p.accent,
      const Color(0xff47664e),
      const Color(0xff53616b),
      const Color(0xff8c5a3c),
      const Color(0xff6b5b7b),
    ];
    final hash = name.codeUnits.fold<int>(0, (a, b) => a + b);
    return palette[hash % palette.length];
  }

  // -------------------- 2. 考试倒计时 --------------------

  Widget _buildExamsTab(BuildContext context, AppPalette p) {
    if (_jw.exams.isEmpty) {
      return EmptyState(
        icon: Icons.timer_outlined,
        title: '暂无考试安排',
        detail: '同步教务后将自动计算每场考试的剩余天数，并置顶展示最近的考前倒计时。',
        action: FilledButton.icon(
          onPressed: () => _jw.hasPassword ? _jw.syncAll() : _showAccountDialog(),
          icon: const Icon(Icons.sync, size: 16),
          label: const Text('同步考试安排'),
        ),
      );
    }

    final upcoming = _jw.upcomingExams;
    final past = _jw.exams.where((e) {
      final d = e.daysLeft();
      return d == null || d < 0;
    }).toList();

    return ListView(
      children: [
        if (upcoming.isNotEmpty) ...[
          _ExamCountdownBanner(exam: upcoming.first, compact: false),
          const SizedBox(height: 12),
        ],
        if (upcoming.isNotEmpty) ...[
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Text(
              '即将到来（${upcoming.length} 场）',
              style: TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w600,
                color: p.ink,
              ),
            ),
          ),
          for (final e in upcoming) ...[
            _buildExamRow(p, e, isPast: false),
            const SizedBox(height: 8),
          ],
        ],
        if (past.isNotEmpty) ...[
          const SizedBox(height: 8),
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Text(
              '已结束 / 待定（${past.length} 场）',
              style: TextStyle(fontSize: 13, color: p.mutedText),
            ),
          ),
          for (final e in past) ...[
            _buildExamRow(p, e, isPast: true),
            const SizedBox(height: 8),
          ],
        ],
      ],
    );
  }

  Widget _buildExamRow(AppPalette p, JwExam exam, {required bool isPast}) {
    final days = exam.daysLeft();
    final urgent = days != null && days >= 0 && days <= 3;
    final badgeColor = isPast
        ? p.mutedText
        : urgent
            ? p.errorColor
            : p.accent;
    final daysText = days == null
        ? '待定'
        : days < 0
            ? '已结束'
            : days == 0
                ? '今天'
                : '剩 $days 天';

    return Panel(
      padding: const EdgeInsets.all(14),
      child: Row(
        children: [
          Container(
            width: 72,
            padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 6),
            decoration: BoxDecoration(
              color: badgeColor.withValues(alpha: .12),
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: badgeColor.withValues(alpha: .35)),
            ),
            alignment: Alignment.center,
            child: Text(
              daysText,
              style: TextStyle(
                fontSize: days != null && days > 0 ? 15 : 13,
                fontWeight: FontWeight.w700,
                color: badgeColor,
              ),
            ),
          ),
          const SizedBox(width: 14),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  exam.name,
                  style: TextStyle(
                    fontSize: 14.5,
                    fontWeight: FontWeight.w600,
                    color: isPast ? p.mutedText : p.ink,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  [
                    if (exam.dateTime.isNotEmpty) exam.dateTime,
                    if (exam.place.isNotEmpty) exam.place,
                    if (exam.seatNo.isNotEmpty) '座号 ${exam.seatNo}',
                  ].join(' · '),
                  style: TextStyle(fontSize: 12, color: p.mutedText),
                ),
              ],
            ),
          ),
          if (exam.examType.isNotEmpty)
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
              decoration: BoxDecoration(
                color: p.lineColor.withValues(alpha: .45),
                borderRadius: BorderRadius.circular(6),
              ),
              child: Text(
                exam.examType,
                style: TextStyle(fontSize: 11, color: p.mutedText),
              ),
            ),
        ],
      ),
    );
  }

  // -------------------- 3. 教务通知 --------------------

  Widget _buildNewsTab(BuildContext context, AppPalette p) {
    final sources = const [
      ('jwc', '合肥教务处'),
      ('xcjwb', '宣城教务处'),
      ('xc', '宣城总站'),
    ];
    final categories = _newsSource == 'jwc'
        ? JwService.jwcCategories
        : _newsSource == 'xcjwb'
            ? JwService.xcjwbCategories
            : const <(String, String)>[];

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Panel(
          padding: const EdgeInsets.all(10),
          child: Wrap(
            spacing: 8,
            runSpacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              for (final (id, label) in sources)
                ChoiceChip(
                  selected: _newsSource == id,
                  showCheckmark: false,
                  label: Text(label),
                  onSelected: (_) {
                    setState(() {
                      _newsSource = id;
                      _newsPage = 1;
                      _newsCategory = id == 'jwc'
                          ? JwService.jwcCategories.first.$1
                          : id == 'xcjwb'
                              ? JwService.xcjwbCategories.first.$1
                              : '';
                    });
                    unawaited(_loadNews(page: 1));
                  },
                ),
              SizedBox(
                width: 220,
                child: TextField(
                  controller: _newsSearchCtrl,
                  onSubmitted: (_) => _loadNews(page: 1),
                  decoration: InputDecoration(
                    isDense: true,
                    hintText: '全校通知搜索…',
                    prefixIcon: const Icon(Icons.search, size: 17),
                    suffixIcon: IconButton(
                      onPressed: () => _loadNews(page: 1),
                      icon: const Icon(Icons.arrow_forward, size: 16),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
        if (categories.isNotEmpty && _newsSearchCtrl.text.trim().isEmpty) ...[
          const SizedBox(height: 6),
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              children: [
                for (final (cat, label) in categories)
                  Padding(
                    padding: const EdgeInsets.only(right: 6),
                    child: FilterChip(
                      selected: _newsCategory == cat,
                      showCheckmark: false,
                      label: Text(label, style: const TextStyle(fontSize: 12)),
                      onSelected: (_) {
                        setState(() {
                          _newsCategory = cat;
                          _newsPage = 1;
                        });
                        unawaited(_loadNews(page: 1));
                      },
                    ),
                  ),
              ],
            ),
          ),
        ],
        const SizedBox(height: 8),
        Expanded(
          child: _newsLoading
              ? const Center(child: CircularProgressIndicator())
              : (_newsResult == null || !_newsResult!.ok)
                  ? EmptyState(
                      icon: Icons.campaign_outlined,
                      title: _newsResult?.error.isNotEmpty == true
                          ? '拉取通知失败'
                          : '点击加载最新教务通知',
                      detail: _newsResult?.error ?? '支持合肥教务处、宣城教务处与全校通知检索。',
                      action: FilledButton.icon(
                        onPressed: () => _loadNews(page: 1),
                        icon: const Icon(Icons.refresh, size: 16),
                        label: const Text('刷新通知'),
                      ),
                    )
                  : _newsResult!.items.isEmpty
                      ? const EmptyState(
                          icon: Icons.inbox_outlined,
                          title: '暂无匹配通知',
                          detail: '可以切换栏目或调整搜索关键词。',
                        )
                      : ListView.separated(
                          itemCount: _newsResult!.items.length,
                          separatorBuilder: (_, __) => const SizedBox(height: 6),
                          itemBuilder: (_, i) {
                            final item = _newsResult!.items[i];
                            return Panel(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 14,
                                vertical: 10,
                              ),
                              child: Row(
                                children: [
                                  Expanded(
                                    child: InkWell(
                                      onTap: () => _openUrl(item.link),
                                      child: Column(
                                        crossAxisAlignment: CrossAxisAlignment.start,
                                        children: [
                                          Text(
                                            item.title,
                                            style: const TextStyle(
                                              fontSize: 13.5,
                                              fontWeight: FontWeight.w500,
                                            ),
                                          ),
                                          if (item.date.isNotEmpty) ...[
                                            const SizedBox(height: 3),
                                            Text(
                                              item.date,
                                              style: TextStyle(
                                                fontSize: 11.5,
                                                color: p.mutedText,
                                              ),
                                            ),
                                          ],
                                        ],
                                      ),
                                    ),
                                  ),
                                  IconButton(
                                    tooltip: 'WebVPN 打开',
                                    icon: const Icon(Icons.vpn_lock_outlined, size: 17),
                                    onPressed: () => _openUrl(
                                      item.vpnLink.isNotEmpty
                                          ? item.vpnLink
                                          : WebVpnCodec.toWebVpn(item.link),
                                    ),
                                  ),
                                  IconButton(
                                    tooltip: '复制链接',
                                    icon: const Icon(Icons.copy_outlined, size: 16),
                                    onPressed: () {
                                      Clipboard.setData(ClipboardData(text: item.link));
                                      toast(context, '已复制通知链接');
                                    },
                                  ),
                                ],
                              ),
                            );
                          },
                        ),
        ),
        if (_newsResult != null && _newsResult!.ok) ...[
          const SizedBox(height: 6),
          Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              TextButton.icon(
                onPressed: _newsPage > 1 ? () => _loadNews(page: _newsPage - 1) : null,
                icon: const Icon(Icons.chevron_left, size: 18),
                label: const Text('上一页'),
              ),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 12),
                child: Text(
                  '第 $_newsPage / ${_newsResult!.totalPage} 页',
                  style: TextStyle(fontSize: 12, color: p.mutedText),
                ),
              ),
              TextButton.icon(
                onPressed: _newsPage < _newsResult!.totalPage
                    ? () => _loadNews(page: _newsPage + 1)
                    : null,
                icon: const Icon(Icons.chevron_right, size: 18),
                label: const Text('下一页'),
              ),
            ],
          ),
        ],
      ],
    );
  }

  // -------------------- 4. 培养方案 --------------------

  Widget _buildProgramTab(BuildContext context, AppPalette p) {
    final prog = _jw.program;
    if (prog.modules.isEmpty && prog.requiredCredits <= 0) {
      return EmptyState(
        icon: Icons.account_tree_outlined,
        title: '暂无培养方案数据',
        detail: '同步教务后将展示总学分完成进度及各模块修读明细。',
        action: FilledButton.icon(
          onPressed: () => _jw.hasPassword ? _jw.syncAll() : _showAccountDialog(),
          icon: const Icon(Icons.sync, size: 16),
          label: const Text('同步培养方案'),
        ),
      );
    }

    final ratio = prog.requiredCredits > 0
        ? (prog.completedCredits / prog.requiredCredits).clamp(0.0, 1.0)
        : 0.0;

    return ListView(
      children: [
        Panel(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                '培养方案总览',
                style: TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
              ),
              const SizedBox(height: 8),
              LinearProgressIndicator(
                value: ratio,
                minHeight: 8,
                borderRadius: BorderRadius.circular(999),
              ),
              const SizedBox(height: 8),
              Text(
                '已获学分 ${prog.completedCredits.toStringAsFixed(1)} / 要求 ${prog.requiredCredits.toStringAsFixed(1)}',
                style: TextStyle(fontSize: 12.5, color: p.mutedText),
              ),
            ],
          ),
        ),
        const SizedBox(height: 10),
        for (final m in prog.modules) ...[
          Panel(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
            child: ExpansionTile(
              tilePadding: const EdgeInsets.symmetric(horizontal: 6),
              title: Text(m.name, style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600)),
              subtitle: Text(
                '已修 ${m.completedCredits.toStringAsFixed(1)} / 要求 ${m.requiredCredits.toStringAsFixed(1)} 学分 · ${m.courses.length} 门',
                style: TextStyle(fontSize: 11.5, color: p.mutedText),
              ),
              children: [
                for (final c in m.courses)
                  ListTile(
                    dense: true,
                    title: Text(c.name, style: const TextStyle(fontSize: 13)),
                    subtitle: Text(
                      [
                        if (c.code.isNotEmpty) c.code,
                        '${c.credits} 学分',
                        c.requiredCourse ? '必修' : '选修',
                        if (c.score.isNotEmpty) '成绩 ${c.score}',
                      ].join(' · '),
                      style: TextStyle(fontSize: 11.5, color: p.mutedText),
                    ),
                    trailing: _programStatusChip(p, c.passed ? 'passed' : 'pending'),
                  ),
              ],
            ),
          ),
          const SizedBox(height: 8),
        ],
      ],
    );
  }

  Widget _programStatusChip(AppPalette p, String status) {
    final (label, color) = switch (status) {
      'passed' => ('已修', p.successColor),
      'taking' => ('在修', p.accent),
      _ => ('未修', p.mutedText),
    };
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
      decoration: BoxDecoration(
        color: color.withValues(alpha: .12),
        borderRadius: BorderRadius.circular(999),
      ),
      child: Text(
        label,
        style: TextStyle(fontSize: 11, color: color, fontWeight: FontWeight.w600),
      ),
    );
  }

  // -------------------- 5. 学籍档案 --------------------

  Widget _buildProfileTab(BuildContext context, AppPalette p) {
    final prof = _jw.profile;
    if (prof.fields.isEmpty) {
      return EmptyState(
        icon: Icons.badge_outlined,
        title: '暂无学籍档案数据',
        detail: '同步教务后将展示脱敏学籍信息（身份证号自动掩码保护）。',
        action: FilledButton.icon(
          onPressed: () => _jw.hasPassword ? _jw.syncAll() : _showAccountDialog(),
          icon: const Icon(Icons.sync, size: 16),
          label: const Text('同步学籍档案'),
        ),
      );
    }

    return ListView(
      children: [
        Panel(
          padding: const EdgeInsets.all(16),
          child: Wrap(
            spacing: 16,
            runSpacing: 12,
            children: [
              for (final entry in prof.fields.entries)
                SizedBox(
                  width: 220,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        entry.key,
                        style: TextStyle(fontSize: 11.5, color: p.mutedText),
                      ),
                      const SizedBox(height: 2),
                      SelectableText(
                        entry.value,
                        style: const TextStyle(
                          fontSize: 13.5,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ],
                  ),
                ),
            ],
          ),
        ),
      ],
    );
  }

  // -------------------- 6. WebVPN 链接转换 --------------------

  Widget _buildWebVpnTab(BuildContext context, AppPalette p) {
    return ListView(
      children: [
        Panel(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const Text(
                '本地 AES-128-CFB WebVPN 链接双向转换',
                style: TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
              ),
              const SizedBox(height: 4),
              Text(
                '纯本地算法转换，无需网络请求。粘贴校园网内网地址自动转 WebVPN，粘贴 WebVPN 地址自动还原原始地址。',
                style: TextStyle(fontSize: 12, color: p.mutedText),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _vpnInputCtrl,
                onChanged: _convertWebVpn,
                decoration: InputDecoration(
                  labelText: '输入校园网 URL 或 WebVPN URL',
                  hintText: '例如 http://jxglstu.hfut.edu.cn/eams5-student/home',
                  suffixIcon: _vpnInputCtrl.text.isNotEmpty
                      ? IconButton(
                          onPressed: () {
                            _vpnInputCtrl.clear();
                            _convertWebVpn('');
                          },
                          icon: const Icon(Icons.clear, size: 18),
                        )
                      : null,
                ),
              ),
              const SizedBox(height: 10),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  for (final (label, url) in _webVpnPresets)
                    ActionChip(
                      label: Text(label, style: const TextStyle(fontSize: 12)),
                      onPressed: () {
                        _vpnInputCtrl.text = url;
                        _convertWebVpn(url);
                      },
                    ),
                ],
              ),
              if (_vpnOutput.isNotEmpty) ...[
                const SizedBox(height: 14),
                Container(
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: p.canvas,
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: p.lineColor),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        _vpnWasWebVpn ? '还原为校内原始地址' : 'WebVPN 校外访问地址',
                        style: TextStyle(
                          fontSize: 11.5,
                          color: p.accent,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const SizedBox(height: 6),
                      SelectableText(
                        _vpnOutput,
                        style: const TextStyle(fontSize: 12.5),
                      ),
                      const SizedBox(height: 10),
                      Row(
                        children: [
                          OutlinedButton.icon(
                            onPressed: () {
                              Clipboard.setData(ClipboardData(text: _vpnOutput));
                              toast(context, '已复制转换结果');
                            },
                            icon: const Icon(Icons.copy_outlined, size: 15),
                            label: const Text('复制'),
                          ),
                          const SizedBox(width: 8),
                          FilledButton.icon(
                            onPressed: () => _openUrl(_vpnOutput),
                            icon: const Icon(Icons.open_in_new, size: 15),
                            label: const Text('浏览器打开'),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ],
            ],
          ),
        ),
      ],
    );
  }
}

/// 首页紧凑教务条：仅在已同步教务数据（有最近考试或今日课表）时显示，点击直达「工大教务」
class JwHomeSummaryStrip extends StatelessWidget {
  final AppController app;
  const JwHomeSummaryStrip({super.key, required this.app});

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: app.jw,
      builder: (context, _) {
        final nextExam = app.jw.nextExam;
        final todayCourses = app.jw.todayCourses();
        if (nextExam == null && todayCourses.isEmpty) {
          return const SizedBox.shrink();
        }
        final p = context.palette;
        final days = nextExam?.daysLeft();
        final urgent = days != null && days <= 3;
        final badgeColor = urgent ? p.errorColor : p.accent;
        return Padding(
          padding: const EdgeInsets.only(bottom: 10),
          child: InkWell(
            borderRadius: BorderRadius.circular(10),
            onTap: () => app.navigate(7),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
              decoration: BoxDecoration(
                color: p.panel,
                borderRadius: BorderRadius.circular(10),
                border: Border.all(
                  color: nextExam != null
                      ? badgeColor.withValues(alpha: .38)
                      : p.lineColor,
                ),
              ),
              child: Row(
                children: [
                  Icon(
                    nextExam != null
                        ? Icons.timer_outlined
                        : Icons.menu_book_outlined,
                    size: 17,
                    color: badgeColor,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      nextExam != null
                          ? '最近考试：${nextExam.name}'
                              '${nextExam.place.isNotEmpty ? ' · ${nextExam.place}' : ''}'
                              '${todayCourses.isNotEmpty ? ' ｜ 今日教务 ${todayCourses.length} 节课' : ''}'
                          : '今日教务 ${todayCourses.length} 节课：${todayCourses.map((c) => c.name).take(2).join('、')}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ),
                  if (days != null) ...[
                    const SizedBox(width: 8),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 3,
                      ),
                      decoration: BoxDecoration(
                        color: badgeColor.withValues(alpha: .14),
                        borderRadius: BorderRadius.circular(999),
                      ),
                      child: Text(
                        days == 0 ? '今天开考' : '剩 $days 天',
                        style: TextStyle(
                          fontSize: 11.5,
                          fontWeight: FontWeight.w700,
                          color: badgeColor,
                        ),
                      ),
                    ),
                  ],
                  const SizedBox(width: 4),
                  Icon(Icons.chevron_right, size: 17, color: p.mutedText),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

/// 突出剩余天数的考试倒计时 Hero 卡片
class _ExamCountdownBanner extends StatelessWidget {
  final JwExam exam;
  final bool compact;
  final VoidCallback? onTap;

  const _ExamCountdownBanner({
    required this.exam,
    required this.compact,
    this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final days = exam.daysLeft() ?? 0;
    final urgent = days <= 3;
    final accent = urgent ? p.errorColor : p.accent;

    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(12),
      child: Container(
        padding: EdgeInsets.symmetric(
          horizontal: compact ? 14 : 18,
          vertical: compact ? 10 : 16,
        ),
        decoration: BoxDecoration(
          gradient: LinearGradient(
            colors: [
              accent.withValues(alpha: .16),
              p.panel,
            ],
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
          ),
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: accent.withValues(alpha: .42)),
        ),
        child: Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    days == 0 ? '今日考试 · 沉着应考' : '最近考前倒计时',
                    style: TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w600,
                      color: accent,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    exam.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: compact ? 15 : 18,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  const SizedBox(height: 3),
                  Text(
                    [
                      if (exam.dateTime.isNotEmpty) exam.dateTime,
                      if (exam.place.isNotEmpty) exam.place,
                      if (exam.seatNo.isNotEmpty) '座号 ${exam.seatNo}',
                    ].join(' · '),
                    style: TextStyle(fontSize: 12, color: p.mutedText),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 12),
            Container(
              padding: EdgeInsets.symmetric(
                horizontal: compact ? 14 : 18,
                vertical: compact ? 8 : 12,
              ),
              decoration: BoxDecoration(
                color: accent.withValues(alpha: .14),
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: accent.withValues(alpha: .35)),
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.baseline,
                textBaseline: TextBaseline.alphabetic,
                children: [
                  Text(
                    days == 0 ? '今' : '$days',
                    style: TextStyle(
                      fontSize: compact ? 24 : 32,
                      fontWeight: FontWeight.w800,
                      color: accent,
                      height: 1.0,
                    ),
                  ),
                  const SizedBox(width: 3),
                  Text(
                    '天',
                    style: TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w600,
                      color: accent,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
