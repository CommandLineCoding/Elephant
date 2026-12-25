import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile/core/language_names.dart';
import 'package:mobile/l10n/l10n.dart';
import 'package:mobile/pages/settings/language_picker.dart';
import 'package:mobile/services/language_settings.dart';
import 'package:shared_preferences/shared_preferences.dart';

Set<String> get _offered =>
    AppLocalizations.supportedLocales.map((l) => l.languageCode).toSet();

String _arbText(String code, String key) =>
    (jsonDecode(File('lib/l10n/app_$code.arb').readAsStringSync())
            as Map<String, dynamic>)[key]
        as String;

void main() {
  group('every language the app comes in', () {
    test('has a name in its own script and in English', () {
      expect(languageNames.keys.toSet(), _offered);
      for (final name in languageNames.values) {
        expect(name.own, isNotEmpty);
        expect(name.english, isNotEmpty);
      }
    });

    test('is listed for Android, so it offers a language for Elephant', () {
      final xml = File('android/app/src/main/res/xml/locales_config.xml')
          .readAsStringSync();
      final listed = RegExp(r'<locale android:name="([^"]+)"')
          .allMatches(xml)
          .map((m) => m.group(1)!)
          .toSet();
      expect(listed, _offered);
      expect(
        File('android/app/src/main/AndroidManifest.xml').readAsStringSync(),
        contains('android:localeConfig="@xml/locales_config"'),
      );
    });

    test('is offered with English first, then by English name', () {
      final codes = offeredLanguages();
      expect(codes.first, 'en');
      expect(codes.toSet(), _offered);
      final names = codes.skip(1).map((c) => languageNames[c]!.english);
      expect(names.toList(), [...names]..sort());
    });
  });

  group('LanguageSettings', () {
    setUp(() {
      SharedPreferences.setMockInitialValues({});
      LanguageSettings.instance = LanguageSettings();
    });

    test('follows the phone until a language is chosen', () async {
      await LanguageSettings.instance.load();
      expect(LanguageSettings.instance.code, isNull);
      expect(LanguageSettings.instance.locale, isNull);
    });

    test('keeps the chosen language for next time', () async {
      await LanguageSettings.instance.set('hi');
      expect(LanguageSettings.instance.locale, const Locale('hi'));

      final next = LanguageSettings();
      await next.load();
      expect(next.code, 'hi');
    });

    test('going back to the phone\'s language is kept too', () async {
      await LanguageSettings.instance.set('ta');
      await LanguageSettings.instance.set(null);
      final next = LanguageSettings();
      await next.load();
      expect(next.code, isNull);
    });

    test('a language the app does not come in is refused', () async {
      await LanguageSettings.instance.set('xx');
      expect(LanguageSettings.instance.code, isNull);
    });

    test('a saved language the app no longer has falls back', () async {
      SharedPreferences.setMockInitialValues({'app_language': 'xx'});
      await LanguageSettings.instance.load();
      expect(LanguageSettings.instance.code, isNull);
    });
  });

  testWidgets('choosing a language shows the app in it, and back', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    LanguageSettings.instance = LanguageSettings();

    await tester.pumpWidget(
      ListenableBuilder(
        listenable: LanguageSettings.instance,
        builder: (context, _) => MaterialApp(
          locale: LanguageSettings.instance.locale ?? const Locale('en'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Builder(
            builder: (context) => Scaffold(
              body: Column(
                children: [
                  Text(context.l10n.broadcastListsTitle),
                  TextButton(
                    onPressed: () => chooseLanguage(context),
                    child: const Text('open'),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
    expect(find.text('Broadcast lists'), findsOneWidget);

    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    expect(find.text('हिन्दी'), findsOneWidget);
    expect(find.text('Hindi'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('language-hi')));
    await tester.pumpAndSettle();
    expect(find.text(_arbText('hi', 'broadcastListsTitle')), findsOneWidget);
    expect(LanguageSettings.instance.code, 'hi');

    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('language-phone')));
    await tester.pumpAndSettle();
    expect(LanguageSettings.instance.code, isNull);
    expect(find.text('Broadcast lists'), findsOneWidget);
  });
}
