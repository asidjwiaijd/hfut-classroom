import 'dart:io';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;
import '../app_controller.dart';
import '../models/appearance.dart';
import 'common.dart';
import 'color_picker.dart';

class AppearanceSection extends StatefulWidget {
  final AppController app;
  const AppearanceSection({super.key, required this.app});
  @override
  State<AppearanceSection> createState() => _AppearanceSectionState();
}

class _AppearanceSectionState extends State<AppearanceSection> {
  AppController get app => widget.app;
  double? panelPreview, imagePreview;
  Future<void> _chooseImage() async {
    final picked = await FilePicker.platform.pickFiles(
      type: FileType.custom,
      allowedExtensions: ['png', 'jpg', 'jpeg', 'webp', 'bmp'],
    );
    final source = picked?.files.single.path;
    if (source == null) return;
    final destination = File(
      p.join(
        app.storage.root.path,
        'backgrounds',
        '${DateTime.now().microsecondsSinceEpoch}${p.extension(source)}',
      ),
    );
    await destination.parent.create(recursive: true);
    await File(source).copy(destination.path);
    await app.setAppearance(
      app.appearance.copyWith(
        background: AppBackground.image,
        imagePath: destination.path,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final value = app.appearance;
    final palette = context.palette;
    final isHfutone = value.background == AppBackground.hfutonePaper &&
        value.accent == AppAccent.terracotta &&
        value.customAccent == null;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
          decoration: BoxDecoration(
            color: const Color(0xfff7f4ed),
            borderRadius: BorderRadius.circular(10),
            border: Border.all(
              color: isHfutone
                  ? const Color(0xffcc785c)
                  : const Color(0xffeceae4),
              width: isHfutone ? 1.4 : 1,
            ),
          ),
          child: Row(
            children: [
              Row(
                mainAxisSize: MainAxisSize.min,
                children: const [
                  CircleAvatar(radius: 7, backgroundColor: Color(0xfff7f4ed)),
                  SizedBox(width: 4),
                  CircleAvatar(radius: 7, backgroundColor: Color(0xffcc785c)),
                  SizedBox(width: 4),
                  CircleAvatar(radius: 7, backgroundColor: Color(0xff1c1c1c)),
                ],
              ),
              const SizedBox(width: 12),
              const Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'HFUTone 暖纸面主题预设',
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                        color: Color(0xff1c1c1c),
                      ),
                    ),
                    Text(
                      '暖纸画布 #F7F4ED · 柔和卡片 #FCFBF8 · 赤陶强调色',
                      style: TextStyle(
                        fontSize: 11.5,
                        color: Color(0xff6e6a63),
                      ),
                    ),
                  ],
                ),
              ),
              FilledButton.tonal(
                onPressed: () => guarded(
                  context,
                  () => app.setAppearance(
                    AppearanceSettings.hfutonePreset.copyWith(
                      courseColors: value.courseColors,
                    ),
                  ),
                ),
                child: Text(isHfutone ? '已应用' : '一键应用'),
              ),
            ],
          ),
        ),
        const SizedBox(height: 18),
        const Text(
          '明暗模式',
          style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
        ),
        const SizedBox(height: 10),
        SegmentedButton<ThemeMode>(
          segments: const [
            ButtonSegment(
              value: ThemeMode.light,
              icon: Icon(Icons.light_mode_outlined, size: 17),
              label: Text('亮色'),
            ),
            ButtonSegment(
              value: ThemeMode.dark,
              icon: Icon(Icons.dark_mode_outlined, size: 17),
              label: Text('暗色'),
            ),
            ButtonSegment(
              value: ThemeMode.system,
              icon: Icon(Icons.settings_brightness_outlined, size: 17),
              label: Text('跟随系统'),
            ),
          ],
          selected: {value.mode},
          showSelectedIcon: false,
          onSelectionChanged: (v) => guarded(
            context,
            () => app.setAppearance(app.appearance.copyWith(mode: v.first)),
          ),
        ),
        const SizedBox(height: 22),
        const Text(
          '强调色',
          style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
        ),
        const SizedBox(height: 10),
        Wrap(
          spacing: 10,
          runSpacing: 8,
          children: [
            ...AppAccent.values.map(
              (a) => ChoiceChip(
                label: Text(a.label),
                selected: value.customAccent == null && value.accent == a,
                showCheckmark: true,
                avatar: CircleAvatar(radius: 7, backgroundColor: a.color),
                onSelected: (_) => guarded(
                  context,
                  () => app.setAppearance(
                    app.appearance.copyWith(accent: a, clearCustomAccent: true),
                  ),
                ),
              ),
            ),
            OutlinedButton.icon(
              icon: CircleAvatar(radius: 7, backgroundColor: value.accentColor),
              label: const Text('自定义主题色'),
              onPressed: () => guarded(context, () async {
                final chosen = await showAppColorPicker(
                  context,
                  title: '自定义主题色',
                  initial: value.accentColor,
                );
                if (chosen != null) {
                  await app.setAppearance(
                    app.appearance.copyWith(customAccent: chosen.toARGB32()),
                  );
                }
              }),
            ),
          ],
        ),
        const SizedBox(height: 22),
        const Text(
          '工作区背景',
          style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
        ),
        const SizedBox(height: 10),
        Wrap(
          spacing: 10,
          runSpacing: 8,
          children: [
            ...AppBackground.values.map(
              (b) => ChoiceChip(
                label: Text(b.label),
                selected: value.background == b,
                onSelected: (_) {
                  if (b == AppBackground.custom) {
                    guarded(context, () async {
                      final chosen = await showAppColorPicker(
                        context,
                        title: '自定义背景色',
                        initial: Color(value.customBackground ?? 0xfff5f4ef),
                      );
                      if (chosen != null) {
                        await app.setAppearance(
                          app.appearance.copyWith(
                            background: b,
                            customBackground: chosen.toARGB32(),
                          ),
                        );
                      }
                    });
                  } else if (b == AppBackground.image &&
                      value.imagePath.isEmpty) {
                    guarded(context, _chooseImage);
                  } else {
                    guarded(
                      context,
                      () => app.setAppearance(
                        app.appearance.copyWith(background: b),
                      ),
                    );
                  }
                },
              ),
            ),
            if (value.background == AppBackground.image)
              OutlinedButton.icon(
                onPressed: () => guarded(context, _chooseImage),
                icon: const Icon(Icons.image_outlined, size: 17),
                label: const Text('更换图片'),
              ),
          ],
        ),
        const SizedBox(height: 14),
        Row(
          children: [
            const SizedBox(width: 110, child: Text('面板不透明度')),
            Expanded(
              child: Slider(
                value: panelPreview ?? value.panelOpacity,
                min: .35,
                max: 1,
                key: const ValueKey('panel-opacity'),
                onChanged: (v) {
                  setState(() => panelPreview = v);
                  app.previewAppearance(
                    app.appearance.copyWith(panelOpacity: v),
                  );
                },
                onChangeEnd: (v) {
                  setState(() => panelPreview = null);
                  guarded(
                    context,
                    () => app.setAppearance(
                      app.appearance.copyWith(panelOpacity: v),
                    ),
                  );
                },
              ),
            ),
            SizedBox(
              width: 44,
              child: Text(
                '${((panelPreview ?? value.panelOpacity) * 100).round()}%',
              ),
            ),
          ],
        ),
        if (value.background == AppBackground.image)
          Row(
            children: [
              const SizedBox(width: 110, child: Text('背景图片强度')),
              Expanded(
                child: Slider(
                  value: imagePreview ?? value.imageOpacity,
                  key: const ValueKey('wallpaper-opacity'),
                  min: 0,
                  max: 1,
                  onChanged: (v) {
                    setState(() => imagePreview = v);
                    app.previewAppearance(
                      app.appearance.copyWith(imageOpacity: v),
                    );
                  },
                  onChangeEnd: (v) {
                    setState(() => imagePreview = null);
                    guarded(
                      context,
                      () => app.setAppearance(
                        app.appearance.copyWith(imageOpacity: v),
                      ),
                    );
                  },
                ),
              ),
              SizedBox(
                width: 44,
                child: Text(
                  '${((imagePreview ?? value.imageOpacity) * 100).round()}%',
                ),
              ),
            ],
          ),
        Container(
          height: 84,
          width: double.infinity,
          clipBehavior: Clip.antiAlias,
          decoration: BoxDecoration(
            color: palette.canvas,
            borderRadius: BorderRadius.circular(5),
            border: Border.all(color: palette.lineColor),
          ),
          child: Stack(
            fit: StackFit.expand,
            children: [
              if (value.background == AppBackground.image &&
                  value.imagePath.isNotEmpty)
                Opacity(
                  opacity: imagePreview ?? value.imageOpacity,
                  child: Image.file(
                    File(value.imagePath),
                    fit: BoxFit.cover,
                    cacheWidth: 800,
                    errorBuilder: (_, __, ___) =>
                        const Center(child: Text('背景图片不可用，请重新选择')),
                  ),
                ),
              Center(
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 20,
                    vertical: 12,
                  ),
                  decoration: BoxDecoration(
                    color: palette.surface.withValues(
                      alpha: panelPreview ?? value.panelOpacity,
                    ),
                    border: Border.all(color: palette.lineColor),
                    borderRadius: BorderRadius.circular(4),
                  ),
                  child: Text('外观预览', style: TextStyle(color: palette.ink)),
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 10),
        Text(
          '选择后立即生效并自动保存，无需点击底部「保存设置」。使用自定义壁纸时，建议将面板不透明度保持在 75%–90%，以确保课表和输入框清晰可读。',
          style: TextStyle(fontSize: 12, color: palette.mutedText, height: 1.45),
        ),
      ],
    );
  }
}
