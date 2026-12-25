import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile/l10n/app_localizations.dart';
import 'package:mobile/controllers/auth_state.dart';
import 'package:mobile/pages/settings/settings_page.dart';
import 'package:mobile/widgets/ui/components.dart';
import 'package:mobile/themes/app_themes.dart';
import 'package:mobile/themes/theme_provider.dart';
import 'package:provider/provider.dart';

import 'chat_harness.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(mockPlatformChannels);

  Future<void> show(WidgetTester tester) async {
    tester.view.devicePixelRatio = 3;
    // Tall enough that every group is built, so their order can be checked.
    tester.view.physicalSize = const Size(390, 2400) * 3;
    addTearDown(tester.view.reset);
    final theme = ThemeProvider();
    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider.value(value: theme),
          ChangeNotifierProvider(create: (_) => AuthState()),
        ],
        child: MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          theme: AppThemes.getTheme(ThemeType.frost),
          home: const Scaffold(body: SettingsPage(embedded: true)),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 300));
  }

  Future<void> search(WidgetTester tester, String text) async {
    await tester.enterText(find.byType(TextField), text);
    await tester.pump(const Duration(milliseconds: 100));
  }

  testWidgets('settings are in groups, in order', (tester) async {
    await show(tester);
    final labels = ['Account', 'Privacy and safety', 'Chats and data', 'About'];
    // The list builds its lower groups as they scroll into view.
    await tester.scrollUntilVisible(
      find.widgetWithText(SectionLabel, 'About'),
      200,
      scrollable: find.byType(Scrollable).first,
    );
    double top(String text) =>
        tester.getTopLeft(find.widgetWithText(SectionLabel, text)).dy;
    for (var i = 0; i + 1 < labels.length; i++) {
      expect(top(labels[i]), lessThan(top(labels[i + 1])), reason: labels[i]);
    }
    expect(find.text('Chat backup'), findsOne);
    expect(find.text('Privacy & security'), findsOne);
    await tester.scrollUntilVisible(
      find.text('Help & about'),
      200,
      scrollable: find.byType(Scrollable).first,
    );
    expect(find.text('Help & about'), findsOne);
  });

  testWidgets('a word from a setting\'s name finds it', (tester) async {
    await show(tester);
    await search(tester, 'backup');
    expect(find.text('Chat backup'), findsOne);
    expect(
      find.text('Account'),
      findsNothing,
      reason: 'groups hide while searching',
    );
    expect(find.text('Starred messages'), findsNothing);
  });

  testWidgets('a keyword finds a setting that does not say it', (tester) async {
    await show(tester);
    await search(tester, 'theme');
    expect(find.text('Appearance'), findsOne);
    await search(tester, 'sign out');
    expect(find.text('Account'), findsOne);
  });

  testWidgets('searching is not case sensitive', (tester) async {
    await show(tester);
    await search(tester, 'PRIVACY');
    expect(find.text('Privacy & security'), findsOne);
  });

  testWidgets('a search with no match says so', (tester) async {
    await show(tester);
    await search(tester, 'zzzz');
    expect(find.text('No settings found'), findsOne);
    expect(find.textContaining('Try another word'), findsOne);
  });

  testWidgets('clearing the search brings the groups back', (tester) async {
    await show(tester);
    await search(tester, 'backup');
    expect(
      find.widgetWithText(SectionLabel, 'Privacy and safety'),
      findsNothing,
    );
    await search(tester, '');
    expect(find.widgetWithText(SectionLabel, 'Privacy and safety'), findsOne);
    expect(find.text('Privacy & security'), findsOne);
  });
}
