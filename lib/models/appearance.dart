import 'package:flutter/material.dart';
import 'course.dart';

enum AppAccent {
  graphite('石墨', Color(0xff454c49)),
  forest('松绿', Color(0xff236448)),
  clay('陶土', Color(0xffa34b32)),
  slate('海灰', Color(0xff285c91)),
  terracotta('赤陶 · HFUTone', Color(0xffcc785c));

  final String label;
  final Color color;
  const AppAccent(this.label, this.color);
}

enum AppBackground {
  neutral('中性灰'),
  paper('暖纸色'),
  hfutonePaper('HFUTone 暖纸面'),
  custom('自定义纯色'),
  image('本地图片');

  final String label;
  const AppBackground(this.label);
}

String courseAppearanceKey(Course course) =>
    '${course.subject}\u001f${course.teacher}\u001f${course.organization}';

class AppearanceSettings {
  final ThemeMode mode;
  final AppAccent accent;
  final AppBackground background;
  final String imagePath;
  final int? customAccent;
  final int? customBackground;
  final double panelOpacity;
  final double imageOpacity;
  final Map<String, int> courseColors;
  Color get accentColor => Color(customAccent ?? accent.color.toARGB32());
  const AppearanceSettings({
    this.mode = ThemeMode.light,
    this.accent = AppAccent.graphite,
    this.background = AppBackground.paper,
    this.imagePath = '',
    this.customAccent,
    this.customBackground,
    this.panelOpacity = .78,
    this.imageOpacity = .65,
    this.courseColors = const {},
  });

  /// HFUTone 标志性暖纸面预设（#F7F4ED 纸面画布 · #FCFBF8 卡片 · #CC785C 赤陶强调色）
  static const AppearanceSettings hfutonePreset = AppearanceSettings(
    mode: ThemeMode.light,
    accent: AppAccent.terracotta,
    background: AppBackground.hfutonePaper,
    panelOpacity: .96,
  );
  factory AppearanceSettings.fromJson(dynamic value) {
    final raw = jsonMap(value);
    return AppearanceSettings(
      mode:
          ThemeMode.values.where((v) => v.name == raw['mode']).firstOrNull ??
          ThemeMode.light,
      accent:
          AppAccent.values.where((v) => v.name == raw['accent']).firstOrNull ??
          AppAccent.graphite,
      background:
          AppBackground.values
              .where((v) => v.name == raw['background'])
              .firstOrNull ??
          AppBackground.paper,
      imagePath: '${raw['imagePath'] ?? ''}',
      customAccent: raw['customAccent'] is num
          ? (raw['customAccent'] as num).toInt()
          : null,
      customBackground: raw['customBackground'] is num
          ? (raw['customBackground'] as num).toInt()
          : null,
      panelOpacity:
          ((raw['panelOpacity'] is num ? raw['panelOpacity'] as num : .78)
                  .toDouble())
              .clamp(.35, 1),
      imageOpacity:
          ((raw['imageOpacity'] is num ? raw['imageOpacity'] as num : .65)
                  .toDouble())
              .clamp(0, 1),
      courseColors: jsonMap(
        raw['courseColors'],
      ).map((key, value) => MapEntry(key, number(value))),
    );
  }
  AppearanceSettings copyWith({
    ThemeMode? mode,
    AppAccent? accent,
    AppBackground? background,
    String? imagePath,
    int? customAccent,
    bool clearCustomAccent = false,
    int? customBackground,
    double? panelOpacity,
    double? imageOpacity,
    Map<String, int>? courseColors,
  }) => AppearanceSettings(
    mode: mode ?? this.mode,
    accent: accent ?? this.accent,
    background: background ?? this.background,
    imagePath: imagePath ?? this.imagePath,
    customAccent: clearCustomAccent ? null : customAccent ?? this.customAccent,
    customBackground: customBackground ?? this.customBackground,
    panelOpacity: (panelOpacity ?? this.panelOpacity).clamp(.35, 1),
    imageOpacity: (imageOpacity ?? this.imageOpacity).clamp(0, 1),
    courseColors: courseColors ?? this.courseColors,
  );
  Map<String, dynamic> toJson() => {
    'mode': mode.name,
    'accent': accent.name,
    'background': background.name,
    'imagePath': imagePath,
    'customAccent': customAccent,
    'customBackground': customBackground,
    'panelOpacity': panelOpacity,
    'imageOpacity': imageOpacity,
    'courseColors': courseColors,
  };
}

@immutable
class AppPalette extends ThemeExtension<AppPalette> {
  final Color panel;
  final Map<String, int> courseColors;
  final Color accent,
      surface,
      canvas,
      ink,
      mutedText,
      lineColor,
      errorColor,
      successColor;
  const AppPalette({
    this.panel = const Color(0xc7ffffff),
    this.courseColors = const {},
    required this.accent,
    required this.surface,
    required this.canvas,
    required this.ink,
    required this.mutedText,
    required this.lineColor,
    required this.errorColor,
    required this.successColor,
  });
  factory AppPalette.from(
    AppearanceSettings appearance,
    Brightness brightness,
  ) {
    final dark = brightness == Brightness.dark;
    final warmPaper = appearance.background == AppBackground.hfutonePaper;
    final original = appearance.accentColor;
    var hsl = HSLColor.fromColor(original);
    // Keep a user-selected hue visible without losing readable control labels.
    var readable = original;
    final face = dark
        ? (warmPaper ? const Color(0xff262320) : const Color(0xff232622))
        : (warmPaper ? const Color(0xfffcfbf8) : const Color(0xffffffff));
    double contrast(Color a, Color b) {
      final x = a.computeLuminance(), y = b.computeLuminance();
      return (x > y ? (x + .05) / (y + .05) : (y + .05) / (x + .05));
    }

    for (var i = 0; i < 80 && contrast(readable, face) < 4.5; i++) {
      hsl = hsl.withLightness(
        (hsl.lightness + (dark ? .01 : -.01)).clamp(0, 1),
      );
      readable = hsl.toColor();
    }
    return AppPalette(
      panel: face.withValues(alpha: appearance.panelOpacity),
      courseColors: appearance.courseColors,
      accent: readable,
      surface: face,
      canvas:
          appearance.background == AppBackground.custom &&
              appearance.customBackground != null
          ? Color(appearance.customBackground!)
          : dark
          ? (warmPaper ? const Color(0xff1b1917) : const Color(0xff191c19))
          : warmPaper
          ? const Color(0xfff7f4ed)
          : appearance.background == AppBackground.paper
          ? const Color(0xfff5f4ef)
          : const Color(0xfff2f3f2),
      ink: dark
          ? (warmPaper ? const Color(0xffefeae2) : const Color(0xffe7e9e3))
          : (warmPaper ? const Color(0xff1c1c1c) : const Color(0xff242923)),
      mutedText: dark
          ? (warmPaper ? const Color(0xffaea69b) : const Color(0xffa8afa4))
          : (warmPaper ? const Color(0xff6e6a63) : const Color(0xff6a7069)),
      lineColor: dark
          ? (warmPaper ? const Color(0xff3e3933) : const Color(0xff3a3f37))
          : (warmPaper ? const Color(0xffeceae4) : const Color(0xffdfe2db)),
      errorColor: dark ? const Color(0xffe8a08d) : const Color(0xffa13f32),
      successColor: dark ? const Color(0xff9bbfa2) : const Color(0xff3f6952),
    );
  }
  @override
  AppPalette copyWith({
    Color? panel,
    Map<String, int>? courseColors,
    Color? accent,
    Color? surface,
    Color? canvas,
    Color? ink,
    Color? mutedText,
    Color? lineColor,
    Color? errorColor,
    Color? successColor,
  }) => AppPalette(
    panel: panel ?? this.panel,
    courseColors: courseColors ?? this.courseColors,
    accent: accent ?? this.accent,
    surface: surface ?? this.surface,
    canvas: canvas ?? this.canvas,
    ink: ink ?? this.ink,
    mutedText: mutedText ?? this.mutedText,
    lineColor: lineColor ?? this.lineColor,
    errorColor: errorColor ?? this.errorColor,
    successColor: successColor ?? this.successColor,
  );
  @override
  AppPalette lerp(covariant AppPalette? other, double t) {
    if (other == null) return this;
    return AppPalette(
      panel: Color.lerp(panel, other.panel, t)!,
      courseColors: other.courseColors,
      accent: Color.lerp(accent, other.accent, t)!,
      surface: Color.lerp(surface, other.surface, t)!,
      canvas: Color.lerp(canvas, other.canvas, t)!,
      ink: Color.lerp(ink, other.ink, t)!,
      mutedText: Color.lerp(mutedText, other.mutedText, t)!,
      lineColor: Color.lerp(lineColor, other.lineColor, t)!,
      errorColor: Color.lerp(errorColor, other.errorColor, t)!,
      successColor: Color.lerp(successColor, other.successColor, t)!,
    );
  }
}

extension PaletteContext on BuildContext {
  AppPalette get palette =>
      Theme.of(this).extension<AppPalette>() ??
      AppPalette.from(const AppearanceSettings(), Theme.of(this).brightness);
}
