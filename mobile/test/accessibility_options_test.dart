import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile/pages/settings/appearance.dart';
import 'package:mobile/services/motion_settings.dart';
import 'package:mobile/themes/app_themes.dart';
import 'package:mobile/themes/theme_provider.dart';
import 'package:mobile/widgets/chat_page_widgets.dart';
import 'package:mobile/widgets/ui/surfaces.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'chat_harness.dart';

double contrast(Color a, Color b) {
  final la = a.computeLuminance(), lb = b.computeLuminance();
  return (math.max(la, lb) + 0.05) / (math.min(la, lb) + 0.05);
}

/// A page under [disable] (the phone's, or the app's, reduce-motion setting).
Widget under({required bool disable, required Widget child}) => MaterialApp(
  theme: AppThemes.getTheme(ThemeType.frost),
  home: Builder(
    builder: (context) => MediaQuery(
      data: MediaQuery.of(context).copyWith(disableAnimations: disable),
      child: child,
    ),
  ),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(mockPlatformChannels);
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    MotionSettings.instance = MotionSettings();
  });

  group('the high-contrast theme', () {
    final p = AppThemes.contrastPalette;

    test(
      'is selectable, and goes after the others so saved choices still match',
      () {
        expect(ThemeType.values.last, ThemeType.contrast);
        expect(ThemeType.values.indexOf(ThemeType.nebula), 3);
        expect(AppThemes.paletteOf(ThemeType.contrast), same(p));
        expect(p.name, 'High contrast');
      },
    );

    test('has far more contrast than the standard AA minimum', () {
      // WCAG AAA asks for 7:1 for normal text; these are well past it.
      expect(contrast(p.text, p.background), greaterThanOrEqualTo(15));
      expect(contrast(p.text, p.surface), greaterThanOrEqualTo(15));
      expect(contrast(p.muted, p.background), greaterThanOrEqualTo(7));
      expect(contrast(p.muted, p.surface), greaterThanOrEqualTo(7));
      expect(contrast(p.accent, p.background), greaterThanOrEqualTo(7));
      expect(contrast(p.onAccent, p.accent), greaterThanOrEqualTo(7));
      expect(contrast(p.text, p.incomingBubble), greaterThanOrEqualTo(7));
    });

    test('draws outlines you can see', () {
      expect(contrast(p.outline, p.background), greaterThanOrEqualTo(7));
      expect(contrast(p.outline, p.surface), greaterThanOrEqualTo(7));
      final theme = AppThemes.getTheme(ThemeType.contrast);
      expect(theme.extension<ElephantTokens>()!.hairline, p.outline);
    });

    test('beats every other theme for text on its background', () {
      final own = contrast(p.text, p.background);
      for (final other in ThemeType.values.where(
        (t) => t != ThemeType.contrast,
      )) {
        final o = AppThemes.paletteOf(other);
        expect(
          own,
          greaterThan(contrast(o.text, o.background)),
          reason: o.name,
        );
      }
    });
  });

  group('the reduce-motion choice', () {
    test('follows the phone until it is set', () async {
      final m = MotionSettings();
      await m.load();
      expect(m.choice, ReduceMotion.system);
      expect(m.reduced(phoneAsks: false), isFalse);
      expect(m.reduced(phoneAsks: true), isTrue);
    });

    test('on and off override the phone', () async {
      final m = MotionSettings();
      await m.set(ReduceMotion.on);
      expect(m.reduced(phoneAsks: false), isTrue);
      await m.set(ReduceMotion.off);
      expect(m.reduced(phoneAsks: true), isFalse);
    });

    test(
      'is remembered, and a damaged value falls back to the phone',
      () async {
        await MotionSettings().set(ReduceMotion.on);
        final again = MotionSettings();
        await again.load();
        expect(again.choice, ReduceMotion.on);

        SharedPreferences.setMockInitialValues({'reduce_motion': 'banana'});
        final broken = MotionSettings();
        await broken.load();
        expect(broken.choice, ReduceMotion.system);
      },
    );

    test('tells listeners when it changes, and only then', () async {
      final m = MotionSettings();
      var told = 0;
      m.addListener(() => told++);
      await m.set(ReduceMotion.on);
      await m.set(ReduceMotion.on);
      expect(told, 1);
    });
  });

  group('what moves', () {
    testWidgets('a duration is dropped to nothing when motion is reduced', (
      tester,
    ) async {
      late Duration reduced, normal;
      await tester.pumpWidget(
        under(
          disable: true,
          child: Builder(
            builder: (context) {
              reduced = context.motion(const Duration(milliseconds: 300));
              return const SizedBox();
            },
          ),
        ),
      );
      await tester.pumpWidget(
        under(
          disable: false,
          child: Builder(
            builder: (context) {
              normal = context.motion(const Duration(milliseconds: 300));
              return const SizedBox();
            },
          ),
        ),
      );
      expect(reduced, Duration.zero);
      expect(normal, const Duration(milliseconds: 300));
    });

    testWidgets('screens slide in, unless motion is reduced', (tester) async {
      Future<bool> sliding(ThemeData theme) async {
        await tester.pumpWidget(const SizedBox());
        await tester.pumpWidget(
          MaterialApp(
            theme: theme,
            home: Builder(
              builder: (context) => TextButton(
                onPressed: () => Navigator.push(
                  context,
                  MaterialPageRoute(
                    builder: (_) => const Scaffold(body: Text('next')),
                  ),
                ),
                child: const Text('go'),
              ),
            ),
          ),
        );
        await tester.tap(find.text('go'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 60));
        // Mid-transition the new page is still on its way (sideways or up).
        final during = tester.getTopLeft(find.text('next'));
        await tester.pumpAndSettle();
        return during != tester.getTopLeft(find.text('next'));
      }

      final base = AppThemes.getTheme(ThemeType.frost);
      expect(
        await sliding(base),
        isTrue,
        reason: 'the normal transition moves',
      );
      expect(
        await sliding(base.copyWith(pageTransitionsTheme: noMotionTransitions)),
        isFalse,
        reason: 'the reduced one is in place at once',
      );
    });

    testWidgets(
      'the typing dots bounce, and hold still when motion is reduced',
      (tester) async {
        await tester.pumpWidget(
          under(disable: false, child: const Scaffold(body: TypingIndicator())),
        );
        await tester.pump(const Duration(milliseconds: 100));
        expect(tester.binding.hasScheduledFrame, isTrue, reason: 'looping');

        await tester.pumpWidget(
          under(disable: true, child: const Scaffold(body: TypingIndicator())),
        );
        await tester.pump(const Duration(milliseconds: 100));
        await tester.pump(const Duration(milliseconds: 100));
        expect(
          tester.binding.hasScheduledFrame,
          isFalse,
          reason: 'not looping',
        );
      },
    );

    testWidgets(
      'a button fades in 150 ms, or not at all when motion is reduced',
      (tester) async {
        Future<Duration> fadeFor(bool disable) async {
          await tester.pumpWidget(
            under(
              disable: disable,
              child: Scaffold(
                body: PrimaryButton(label: 'Go', onPressed: () {}),
              ),
            ),
          );
          return tester
              .widget<AnimatedOpacity>(find.byType(AnimatedOpacity))
              .duration;
        }

        expect(await fadeFor(false), const Duration(milliseconds: 150));
        expect(await fadeFor(true), Duration.zero);
      },
    );
  });

  group('the Appearance page', () {
    Widget app() => MultiProvider(
      providers: [ChangeNotifierProvider(create: (_) => ThemeProvider())],
      child: MaterialApp(
        theme: AppThemes.getTheme(ThemeType.frost),
        home: const AppearanceSettings(),
      ),
    );

    testWidgets('has the reduce-motion choice, and it is saved', (
      tester,
    ) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(800, 2600);
      addTearDown(tester.view.reset);
      await tester.pumpWidget(app());
      await tester.pumpAndSettle();

      expect(find.text('Accessibility'), findsOne);
      expect(find.text('Reduce motion'), findsOne);
      expect(find.textContaining('Follows your phone'), findsOne);

      await tester.tap(find.text('Reduce motion'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('On'));
      await tester.pumpAndSettle();
      expect(MotionSettings.instance.choice, ReduceMotion.on);
      expect(find.text('Screens appear without moving'), findsOne);
    });

    testWidgets('lists the high-contrast theme among the themes', (
      tester,
    ) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(800, 3000);
      addTearDown(tester.view.reset);
      await tester.pumpWidget(app());
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(
        find.text('High contrast'),
        200,
        scrollable: find.byType(Scrollable).first,
      );
      expect(find.text('High contrast'), findsOne);
    });
  });
}
