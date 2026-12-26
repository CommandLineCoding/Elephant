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

  testWidgets('without a drawing it keeps the icon', (tester) async {
    await tester.pumpWidget(screen(ThemeType.frost));
    expect(find.byIcon(Icons.forum_rounded), findsOne);
    expect(find.byType(SvgPicture), findsNothing);
  });
}
