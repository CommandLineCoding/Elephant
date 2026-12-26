import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile/themes/app_themes.dart';
import 'package:mobile/widgets/ui/components.dart';

void main() {
  final drawings = Directory('assets/illustrations')
      .listSync()
      .whereType<File>()
      .map((f) => f.path.replaceAll(r'\', '/'))
      .where((p) => p.endsWith('.svg'))
      .toList();

  Widget screen(ThemeType theme, {String? illustration}) => MaterialApp(
    theme: AppThemes.getTheme(theme),
    home: Scaffold(
      body: EmptyState(
        icon: Icons.forum_rounded,
        illustration: illustration,
        title: 'Nothing here',
        message: 'Yet.',
      ),
    ),
  );

  test('there are drawings to check', () => expect(drawings, isNotEmpty));

  for (final path in drawings) {
    testWidgets('$path is tinted from every theme', (tester) async {
      for (final theme in ThemeType.values) {
        await tester.pumpWidget(screen(theme, illustration: path));
        await tester.pumpAndSettle();

        final svg = tester.widget<SvgPicture>(find.byType(SvgPicture));
        expect(
          svg.colorFilter,
          ColorFilter.mode(
            AppThemes.getTheme(theme).colorScheme.onSurfaceVariant,
            BlendMode.srcIn,
          ),
        );
        expect(find.byIcon(Icons.forum_rounded), findsNothing);
        expect(tester.takeException(), isNull);
      }
    });
  }

  for (final (name, size, scale) in [
    ('in landscape', const Size(640, 300), 1.0),
    ('with large text', const Size(320, 480), 3.0),
  ]) {
    testWidgets('it scrolls instead of overflowing $name', (tester) async {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      tester.platformDispatcher.textScaleFactorTestValue = scale;
      addTearDown(tester.view.reset);
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);

      var tapped = 0;
      final state = EmptyState(
        icon: Icons.forum_rounded,
        illustration: drawings.first,
        title: 'No conversations yet',
        message: 'Find someone by their username and say hello.',
        actionLabel: 'Start a chat',
        onAction: () => tapped++,
      );
      // On its own, and inside a page that already scrolls, like the chat list.
      for (final body in [
        state,
        CustomScrollView(
          slivers: [SliverFillRemaining(hasScrollBody: false, child: state)],
        ),
      ]) {
        await tester.pumpWidget(
          MaterialApp(
            theme: AppThemes.getTheme(ThemeType.frost),
            home: Scaffold(body: body),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);

        await tester.ensureVisible(find.text('Start a chat'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Start a chat'));
      }
      expect(tapped, 2);
    });
  }

  testWidgets('without a drawing it keeps the icon', (tester) async {
    await tester.pumpWidget(screen(ThemeType.frost));
    expect(find.byIcon(Icons.forum_rounded), findsOne);
    expect(find.byType(SvgPicture), findsNothing);
  });
}
