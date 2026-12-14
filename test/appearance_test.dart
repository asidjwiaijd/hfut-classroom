import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hfut_live/app_controller.dart';
import 'package:hfut_live/models/appearance.dart';
import 'package:hfut_live/models/settings.dart';
import 'package:hfut_live/services/storage.dart';

void main() {
  test('unknown appearance values have usable defaults', () {
    final value = AppearanceSettings.fromJson({
      'mode': 'unknown',
      'accent': 'unknown',
    });
    expect(value.mode, ThemeMode.light);
    expect(value.accent, AppAccent.graphite);
  });

  test('HFUTone warm paper preset keeps terracotta accent and paper background', () {
    const preset = AppearanceSettings.hfutonePreset;
    expect(preset.mode, ThemeMode.light);
    expect(preset.accent, AppAccent.terracotta);
    expect(preset.background, AppBackground.hfutonePaper);
  });

  test(
    'appearance choices survive a real restart and calendar/library filters stay separate',
    () async {
      final root = await Directory.systemTemp.createTemp('hfut-appearance-');
      final storage = AppStorage(root);
      AppController create() => AppController(
        storage,
        AppSettings(downloadDirectory: '${root.path}/downloads'),
        demo: true,
      );
      final app = create();
      await app.initialize();
      await app.setAppearance(
        const AppearanceSettings(
          mode: ThemeMode.dark,
          accent: AppAccent.clay,
          background: AppBackground.image,
          imagePath: 'saved-background.png',
          customAccent: 0xffd9305a,
          customBackground: 0xffeeeeee,
          panelOpacity: .62,
          imageOpacity: .8,
          courseColors: {'fixture': 0xff55aa66},
        ),
      );
      app.filter(query: '日历搜索', subject: app.subjects.first);
      app.filterLibrary(query: '回放搜索', subject: app.subjects.last);
      expect(app.query, '日历搜索');
      expect(app.libraryQuery, '回放搜索');
      expect(app.subject, isNot(app.librarySubject));
      app.clearFilters();
      expect(app.libraryQuery, '回放搜索');
      await app.shutdown();
      app.dispose();
      final restored = create();
      await restored.initialize();
      expect(restored.appearance.mode, ThemeMode.dark);
      expect(restored.appearance.accent, AppAccent.clay);
      expect(restored.appearance.background, AppBackground.image);
      expect(restored.appearance.imagePath, 'saved-background.png');
      expect(restored.appearance.customAccent, 0xffd9305a);
      expect(restored.appearance.panelOpacity, .62);
      expect(restored.appearance.courseColors['fixture'], 0xff55aa66);
      await restored.shutdown();
      restored.dispose();
      await root.delete(recursive: true);
    },
  );

  test('both palettes keep primary and secondary text readable', () {
    double contrast(Color a, Color b) {
      final x = a.computeLuminance(), y = b.computeLuminance();
      return x > y ? (x + .05) / (y + .05) : (y + .05) / (x + .05);
    }

    for (final brightness in Brightness.values) {
      for (final accent in AppAccent.values) {
        final palette = AppPalette.from(
          AppearanceSettings(accent: accent),
          brightness,
        );
        expect(
          contrast(palette.ink, palette.surface),
          greaterThanOrEqualTo(4.5),
        );
        expect(
          contrast(palette.mutedText, palette.surface),
          greaterThanOrEqualTo(4.5),
        );
        expect(
          contrast(palette.accent, palette.surface),
          greaterThanOrEqualTo(4.5),
        );
      }
    }
  });
}
