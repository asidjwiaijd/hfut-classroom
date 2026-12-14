import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:window_manager/window_manager.dart';
import '../app_controller.dart';
import '../models/appearance.dart';
import '../services/platform_support.dart';
import 'agent_workspace_page.dart';
import 'calendar_page.dart';
import 'common.dart';
import 'course_dialog.dart';
import 'course_helper_page.dart';
import 'jobs_page.dart';
import 'jw_page.dart';
import 'library_page.dart';
import 'login_dialog.dart';
import 'page_transition.dart';
import 'quick_setup_dialog.dart';
import 'phone_ui.dart';
import 'relay_dialogs.dart';
import 'settings_page.dart';
import 'workspace_page.dart';

const classroomTitle = '工大课堂直播姬';
const classroomWindowTitle = bool.fromEnvironment('HFUT_ASSISTANT_PREVIEW')
    ? '工大课堂直播姬 · 多账号课程预览'
    : classroomTitle;

class AppShell extends StatelessWidget {
  final AppController app;
  const AppShell({super.key, required this.app});
  static const names = [
    '课程日历',
    '播放工作台',
    '回放资料库',
    '下载与转写',
    '设置',
    '课程助手',
    '智能体',
    '工大教务',
  ];
  static const icons = [
    Icons.calendar_month_outlined,
    Icons.play_circle_outline,
    Icons.video_library_outlined,
    Icons.download_outlined,
    Icons.tune,
    Icons.school_outlined,
    Icons.smart_toy_outlined,
    Icons.menu_book_outlined,
  ];
  @override
  Widget build(BuildContext context) => CallbackShortcuts(
    bindings: {
      const SingleActivator(LogicalKeyboardKey.keyR, control: true): () {
        if (!app.busy && !app.restoringSession) app.refresh();
      },
      for (var i = 0; i < names.length; i++)
        SingleActivator(
          [
            LogicalKeyboardKey.digit1,
            LogicalKeyboardKey.digit2,
            LogicalKeyboardKey.digit3,
            LogicalKeyboardKey.digit4,
            LogicalKeyboardKey.digit5,
            LogicalKeyboardKey.digit6,
            LogicalKeyboardKey.digit7,
            LogicalKeyboardKey.digit8,
          ][i],
          alt: true,
        ): () =>
            app.navigate(i),
    },
    child: Focus(
      autofocus: true,
      child: AnimatedBuilder(
        animation: app,
        child: _DesktopBackground(app: app),
        builder: (context, background) {
          final p = context.palette;
          if (MediaQuery.sizeOf(context).width < 760 || !AppPlatform.desktop) {
            return _MobileShell(app: app, background: background!);
          }
          return Scaffold(
            backgroundColor: p.canvas,
            body: Stack(
              fit: StackFit.expand,
              children: [
                background!,
                Column(
                  children: [
                    _WindowHeader(app: app),
                    if (app.busy) const LinearProgressIndicator(minHeight: 2),
                    Expanded(
                      child: Row(
                        children: [
                          Container(
                            width: 164,
                            decoration: BoxDecoration(
                              color: p.panel,
                              border: Border(
                                right: BorderSide(
                                  color: p.lineColor.withValues(alpha: .65),
                                ),
                              ),
                            ),
                            child: SingleChildScrollView(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                children: [
                                  const SizedBox(height: 12),
                                  ...List.generate(
                                    names.length,
                                    (i) => Padding(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 8,
                                        vertical: 3,
                                      ),
                                      child: Tooltip(
                                        message: '${names[i]} · Alt+${i + 1}',
                                        child: Material(
                                          color: app.page == i
                                              ? p.accent.withValues(alpha: .18)
                                              : Colors.transparent,
                                          borderRadius: BorderRadius.circular(
                                            5,
                                          ),
                                          child: InkWell(
                                            borderRadius: BorderRadius.circular(
                                              5,
                                            ),
                                            onTap: () => app.navigate(i),
                                            child: Padding(
                                              padding:
                                                  const EdgeInsets.symmetric(
                                                    horizontal: 12,
                                                    vertical: 12,
                                                  ),
                                              child: Row(
                                                children: [
                                                  Icon(
                                                    icons[i],
                                                    size: 20,
                                                    color: app.page == i
                                                        ? p.accent
                                                        : p.mutedText,
                                                  ),
                                                  const SizedBox(width: 10),
                                                  Expanded(
                                                    child: Text(
                                                      names[i],
                                                      style: TextStyle(
                                                        fontSize: 13,
                                                        fontWeight:
                                                            app.page == i
                                                            ? FontWeight.w600
                                                            : FontWeight.normal,
                                                      ),
                                                    ),
                                                  ),
                                                  if (i == 3)
                                                    ListenableBuilder(
                                                      listenable: app.jobs,
                                                      builder: (_, __) =>
                                                          app.jobs.jobs.any(
                                                            (j) => j.active,
                                                          )
                                                          ? Icon(
                                                              Icons.circle,
                                                              size: 5,
                                                              color: p.accent,
                                                            )
                                                          : const SizedBox.shrink(),
                                                    ),
                                                ],
                                              ),
                                            ),
                                          ),
                                        ),
                                      ),
                                    ),
                                  ),
                                  const SizedBox(height: 12),
                                ],
                              ),
                            ),
                          ),
                          Expanded(
                            child: Column(
                              children: [
                                if (app.error.isNotEmpty)
                                  Container(
                                    color: p.errorColor.withValues(alpha: .1),
                                    padding: const EdgeInsets.fromLTRB(
                                      16,
                                      4,
                                      4,
                                      4,
                                    ),
                                    child: Row(
                                      children: [
                                        Icon(
                                          Icons.error_outline,
                                          size: 18,
                                          color: p.errorColor,
                                        ),
                                        const SizedBox(width: 8),
                                        Expanded(
                                          child: SelectableText(
                                            app.error,
                                            maxLines: 3,
                                            style: TextStyle(
                                              color: p.errorColor,
                                              fontSize: 12,
                                            ),
                                          ),
                                        ),
                                        IconButton(
                                          tooltip: '收起提示',
                                          onPressed: app.dismissError,
                                          icon: const Icon(
                                            Icons.close,
                                            size: 16,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                Expanded(
                                  child: Padding(
                                    padding: const EdgeInsets.fromLTRB(
                                      20,
                                      16,
                                      20,
                                      16,
                                    ),
                                    child: !app.ready
                                        ? const Center(
                                            child: CircularProgressIndicator(),
                                          )
                                        : _PageHost(app: app),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                    _StatusBar(app: app),
                  ],
                ),
              ],
            ),
          );
        },
      ),
    ),
  );
}

class _MobileShell extends StatelessWidget {
  final AppController app;
  final Widget background;
  const _MobileShell({required this.app, required this.background});

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    return PopScope(
      canPop: app.page == 0,
      onPopInvokedWithResult: (popped, _) {
        if (!popped) app.navigate(0);
      },
      child: Scaffold(
        backgroundColor: p.canvas,
        body: Stack(
          fit: StackFit.expand,
          children: [
            background,
            SafeArea(
              bottom: false,
              child: Column(
                children: [
                  Container(
                    height: phoneLayout(context) ? 54 : 58,
                    padding: const EdgeInsets.only(left: 16, right: 4),
                    color: p.panel,
                    child: Row(
                      children: [
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            mainAxisAlignment: MainAxisAlignment.center,
                            children: [
                              if (!phoneLayout(context))
                                Text(
                                  classroomTitle,
                                  style: TextStyle(
                                    fontSize: 11,
                                    color: p.mutedText,
                                  ),
                                ),
                              Text(
                                AppShell.names[app.page],
                                style: const TextStyle(
                                  fontSize: 17,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ],
                          ),
                        ),
                        IconButton(
                          tooltip:
                              Theme.of(context).brightness == Brightness.dark
                              ? '切换亮色'
                              : '切换暗色',
                          onPressed: () => app.setAppearance(
                            app.appearance.copyWith(
                              mode:
                                  Theme.of(context).brightness ==
                                      Brightness.dark
                                  ? ThemeMode.light
                                  : ThemeMode.dark,
                            ),
                          ),
                          icon: Icon(
                            Theme.of(context).brightness == Brightness.dark
                                ? Icons.light_mode_outlined
                                : Icons.dark_mode_outlined,
                            size: 21,
                          ),
                        ),
                        IconButton(
                          tooltip: '快速配置',
                          onPressed: !app.ready
                              ? null
                              : () => showQuickSetup(context, app),
                          icon: const Icon(Icons.tune, size: 22),
                        ),
                        IconButton(
                          tooltip: '同步课程',
                          onPressed: app.busy || app.restoringSession
                              ? null
                              : () => guarded(context, app.refresh),
                          icon: const Icon(Icons.sync, size: 22),
                        ),
                        if (app.connected)
                          PopupMenuButton<String>(
                            tooltip: '账号',
                            icon: const Icon(Icons.person_outline, size: 22),
                            onSelected: (_) => guarded(context, app.logout),
                            itemBuilder: (_) => [
                              PopupMenuItem(
                                enabled: false,
                                child: Text(
                                  app.username.isEmpty ? '已登录' : app.username,
                                ),
                              ),
                              const PopupMenuItem(
                                value: 'logout',
                                child: Text('退出登录'),
                              ),
                            ],
                          )
                        else
                          IconButton(
                            tooltip: '连接账号',
                            onPressed: !app.ready || app.restoringSession
                                ? null
                                : () {
                                    app.leaveDemo();
                                    showLogin(context, app);
                                  },
                            icon: const Icon(Icons.person_outline, size: 22),
                          ),
                      ],
                    ),
                  ),
                  SizedBox(
                    height: 2,
                    child: app.busy
                        ? const LinearProgressIndicator(minHeight: 2)
                        : null,
                  ),
                  if (app.error.isNotEmpty)
                    Container(
                      color: p.errorColor.withValues(alpha: .1),
                      padding: const EdgeInsets.only(left: 12),
                      child: Row(
                        children: [
                          Expanded(
                            child: Text(
                              app.error,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                color: p.errorColor,
                                fontSize: 12,
                              ),
                            ),
                          ),
                          IconButton(
                            onPressed: app.dismissError,
                            tooltip: '收起提示',
                            icon: const Icon(Icons.close, size: 18),
                          ),
                        ],
                      ),
                    ),
                  Expanded(
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(12, 10, 12, 8),
                      child: app.ready
                          ? LayoutBuilder(
                              builder: (context, bounds) =>
                                  (!phoneLayout(context) &&
                                          bounds.maxHeight < 440 ||
                                      app.page == 3 && bounds.maxHeight < 360)
                                  ? SingleChildScrollView(
                                      primary: false,
                                      child: SizedBox(
                                        height: bounds.maxHeight.clamp(
                                          440,
                                          double.infinity,
                                        ),
                                        child: _PageHost(app: app),
                                      ),
                                    )
                                  : _PageHost(app: app),
                            )
                          : const Center(child: CircularProgressIndicator()),
                    ),
                  ),
                  if (MediaQuery.viewInsetsOf(context).bottom == 0)
                    NavigationBar(
                      height: 64,
                      backgroundColor: p.panel,
                      surfaceTintColor: Colors.transparent,
                      indicatorColor: p.accent.withValues(alpha: .16),
                      selectedIndex: switch (app.page) {
                        0 => 0,
                        1 => 1,
                        5 => 2,
                        6 => 3,
                        _ => 4,
                      },
                      onDestinationSelected: (idx) {
                        switch (idx) {
                          case 0:
                            app.navigate(0);
                            break;
                          case 1:
                            app.navigate(1);
                            break;
                          case 2:
                            app.navigate(5);
                            break;
                          case 3:
                            app.navigate(6);
                            break;
                          case 4:
                            _showMoreSheet(context, app);
                            break;
                        }
                      },
                      destinations: const [
                        NavigationDestination(
                          icon: Icon(Icons.calendar_month_outlined, size: 22),
                          label: '课程',
                        ),
                        NavigationDestination(
                          icon: Icon(Icons.play_circle_outline, size: 22),
                          label: '播放',
                        ),
                        NavigationDestination(
                          icon: Icon(Icons.school_outlined, size: 22),
                          label: '助手',
                        ),
                        NavigationDestination(
                          icon: Icon(Icons.smart_toy_outlined, size: 22),
                          label: '智能体',
                        ),
                        NavigationDestination(
                          icon: Icon(Icons.more_horiz, size: 22),
                          label: '更多',
                        ),
                      ],
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  void _showMoreSheet(BuildContext context, AppController app) {
    showModalBottomSheet<void>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (final idx in const [7, 2, 3, 4])
              ListTile(
                leading: Icon(AppShell.icons[idx]),
                title: Text(AppShell.names[idx]),
                selected: app.page == idx,
                onTap: () {
                  Navigator.of(ctx).pop();
                  app.navigate(idx);
                },
              ),
          ],
        ),
      ),
    );
  }
}

class _DesktopBackground extends StatelessWidget {
  final AppController app;
  const _DesktopBackground({required this.app});
  @override
  Widget build(BuildContext context) =>
      ValueListenableBuilder<AppearanceSettings>(
        valueListenable: app.appearanceChanges,
        builder: (context, value, _) => RepaintBoundary(
          child: SizedBox.expand(
            child:
                value.background == AppBackground.image &&
                    value.imagePath.isNotEmpty
                ? Opacity(
                    key: const ValueKey('wallpaper-strength'),
                    opacity: value.imageOpacity,
                    child: Image.file(
                      File(value.imagePath),
                      key: ValueKey(value.imagePath),
                      fit: BoxFit.cover,
                      cacheWidth: 1920,
                      errorBuilder: (_, __, ___) => const SizedBox.shrink(),
                    ),
                  )
                : const SizedBox.shrink(),
          ),
        ),
      );
}

class _WindowHeader extends StatelessWidget {
  final AppController app;
  const _WindowHeader({required this.app});
  Future<void> _maximize() async {
    if (await windowManager.isMaximized()) {
      await windowManager.unmaximize();
    } else {
      await windowManager.maximize();
    }
  }

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    return Container(
      height: 46,
      decoration: BoxDecoration(
        color: p.panel,
        border: Border(
          bottom: BorderSide(color: p.lineColor.withValues(alpha: .6)),
        ),
      ),
      child: Row(
        children: [
          Expanded(
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onPanStart: (_) => windowManager.startDragging(),
              onDoubleTap: () => guarded(context, _maximize),
              child: Padding(
                padding: const EdgeInsets.only(left: 18),
                child: Row(
                  children: [
                    const Text(
                      classroomWindowTitle,
                      style: TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(width: 18),
                    AnimatedSwitcher(
                      duration: MediaQuery.disableAnimationsOf(context)
                          ? Duration.zero
                          : const Duration(milliseconds: 160),
                      child: Text(
                        AppShell.names[app.page],
                        key: ValueKey(app.page),
                        style: TextStyle(fontSize: 12, color: p.mutedText),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
          if (app.demo)
            Padding(
              padding: const EdgeInsets.only(right: 10),
              child: Text(
                '示例数据',
                style: TextStyle(fontSize: 11, color: p.mutedText),
              ),
            ),
          IconButton(
            tooltip: Theme.of(context).brightness == Brightness.dark
                ? '切换亮色'
                : '切换暗色',
            onPressed: () => guarded(
              context,
              () => app.setAppearance(
                app.appearance.copyWith(
                  mode: Theme.of(context).brightness == Brightness.dark
                      ? ThemeMode.light
                      : ThemeMode.dark,
                ),
              ),
            ),
            icon: Icon(
              Theme.of(context).brightness == Brightness.dark
                  ? Icons.light_mode_outlined
                  : Icons.dark_mode_outlined,
              size: 18,
            ),
          ),
          TextButton.icon(
            onPressed: !app.ready ? null : () => showQuickSetup(context, app),
            icon: const Icon(Icons.tune, size: 17),
            label: const Text('快速配置', style: TextStyle(fontSize: 12)),
          ),
          TextButton.icon(
            onPressed: app.busy || app.restoringSession || !app.ready
                ? null
                : () => app.refresh(),
            icon: const Icon(Icons.sync, size: 17),
            label: Text(
              app.busy ? '同步中' : '同步课程',
              style: const TextStyle(fontSize: 12),
            ),
          ),
          if (app.connected)
            PopupMenuButton<String>(
              tooltip: '账号',
              onSelected: (_) => guarded(context, app.logout),
              itemBuilder: (_) => const [
                PopupMenuItem(value: 'logout', child: Text('退出登录')),
              ],
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 12,
                ),
                child: Row(
                  children: [
                    const Icon(Icons.person_outline, size: 17),
                    const SizedBox(width: 6),
                    Text(
                      app.username.isEmpty ? '已登录' : app.username,
                      style: const TextStyle(fontSize: 12),
                    ),
                    const Icon(Icons.expand_more, size: 15),
                  ],
                ),
              ),
            )
          else
            TextButton.icon(
              onPressed: app.restoringSession || !app.ready
                  ? null
                  : () {
                      app.leaveDemo();
                      showLogin(context, app);
                    },
              icon: const Icon(Icons.person_outline, size: 17),
              label: const Text('连接账号', style: TextStyle(fontSize: 12)),
            ),
          const SizedBox(width: 8),
          SizedBox(
            width: 38,
            child: IconButton(
              tooltip: '最小化',
              onPressed: () => guarded(context, windowManager.minimize),
              icon: const Icon(Icons.remove, size: 17),
            ),
          ),
          SizedBox(
            width: 38,
            child: IconButton(
              tooltip: '最大化 / 还原',
              onPressed: () => guarded(context, _maximize),
              icon: const Icon(Icons.crop_square, size: 15),
            ),
          ),
          SizedBox(
            width: 40,
            child: IconButton(
              tooltip: '关闭',
              hoverColor: p.errorColor.withValues(alpha: .15),
              onPressed: () => guarded(context, windowManager.close),
              icon: const Icon(Icons.close, size: 18),
            ),
          ),
        ],
      ),
    );
  }
}

class _PageHost extends StatelessWidget {
  final AppController app;
  const _PageHost({required this.app});
  @override
  Widget build(BuildContext context) {
    void open(course) => showCourse(context, app, course);
    return RetainedPageView(
      index: app.page,
      pageCount: AppShell.names.length,
      pageBuilder: (_, index) => switch (index) {
        0 => CalendarPage(app: app, onOpen: open),
        1 => WorkspacePage(app: app, onOpen: open),
        2 => LibraryPage(app: app, onOpen: open),
        3 => JobsPage(app: app),
        4 => SettingsPage(app: app),
        5 => CourseHelperPage(app: app),
        6 => AgentWorkspacePage(app: app),
        _ => JwPage(app: app),
      },
    );
  }
}

class _StatusBar extends StatelessWidget {
  final AppController app;
  const _StatusBar({required this.app});

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final connection = app.demo
        ? '演示模式'
        : app.restoringSession
        ? '正在连接…'
        : app.connected
        ? '已登录'
        : '未登录';
    final network = app.settings.usingRelay
        ? '中继代理'
        : app.settings.external
        ? '外网映射'
        : '直连';
    final courses = app.page == 0 ? app.filteredCourses : null;
    final pending = courses?.where((c) => c.start == null).length ?? 0;
    return Container(
      key: const ValueKey('app-status-bar'),
      height: 30,
      padding: const EdgeInsets.symmetric(horizontal: 16),
      decoration: BoxDecoration(
        color: p.panel,
        border: Border(
          top: BorderSide(color: p.lineColor.withValues(alpha: .5)),
        ),
      ),
      child: DefaultTextStyle(
        style: Theme.of(
          context,
        ).textTheme.bodySmall!.copyWith(color: p.mutedText, fontSize: 11),
        child: Row(
          children: [
            Tooltip(
              message: app.settings.usingRelay
                  ? '$connection · $network（点击打开中继控制面板）'
                  : '$connection · $network',
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    Icons.circle,
                    size: 6,
                    color: app.connected ? p.successColor : p.mutedText,
                  ),
                  const SizedBox(width: 6),
                  Text(connection),
                  const SizedBox(width: 8),
                  InkWell(
                    borderRadius: BorderRadius.circular(4),
                    onTap: app.settings.usingRelay
                        ? () => showRelayJobs(context, app)
                        : null,
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 6,
                        vertical: 1,
                      ),
                      decoration: BoxDecoration(
                        color: app.settings.usingRelay
                            ? p.accent.withValues(alpha: .12)
                            : p.lineColor.withValues(alpha: .35),
                        borderRadius: BorderRadius.circular(4),
                      ),
                      child: Text(
                        network,
                        style: TextStyle(
                          fontSize: 11,
                          color: app.settings.usingRelay
                              ? p.accent
                              : p.mutedText,
                          fontWeight: app.settings.usingRelay
                              ? FontWeight.w600
                              : FontWeight.normal,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 24),
            Expanded(
              child: Tooltip(
                message: app.message,
                child: Text(
                  app.message.isEmpty ? '课程缓存可离线查看' : app.message,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ),
            if (courses != null) ...[
              const SizedBox(width: 16),
              for (final status in [
                ('进行中', p.successColor),
                ('未开始', p.accent),
                ('已结束', p.mutedText),
              ]) ...[
                Icon(Icons.circle, color: status.$2, size: 6),
                const SizedBox(width: 5),
                Text(status.$1),
                const SizedBox(width: 16),
              ],
              Text('${courses.length} 条记录'),
              if (pending > 0) Text(' · $pending 条时间待确认'),
            ],
          ],
        ),
      ),
    );
  }
}
