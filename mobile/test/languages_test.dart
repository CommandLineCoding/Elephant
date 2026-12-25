import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile/l10n/app_localizations.dart';

/// The Indian languages the app ships, besides English. Each one is a
/// language Flutter's own widgets (date pickers, buttons, screen reader
/// labels) also come in.
const indianLanguages = [
  'as',
  'bn',
  'gu',
  'hi',
  'kn',
  'ml',
  'mr',
  'ne',
  'or',
  'pa',
  'ta',
  'te',
  'ur',
];

Map<String, dynamic> _arb(String locale) =>
    jsonDecode(File('lib/l10n/app_$locale.arb').readAsStringSync())
        as Map<String, dynamic>;

Iterable<String> _messages(Map<String, dynamic> arb) =>
    arb.keys.where((k) => !k.startsWith('@'));

/// The `{placeholders}` a message uses, leaving out ICU plural keywords.
Set<String> _placeholders(String message) =>
    RegExp(r'\{(\w+)[},]').allMatches(message).map((m) => m.group(1)!).toSet();

void main() {
  final english = _arb('en');

  test('the app offers English and every Indian language', () {
    expect(
      AppLocalizations.supportedLocales.map((l) => l.languageCode).toSet(),
      {'en', ...indianLanguages},
    );
  });

  for (final code in indianLanguages) {
    group(code, () {
      final arb = _arb(code);

      test('says which language it is', () {
        expect(arb['@@locale'], code);
      });

      // A string not translated yet is fine: the app shows the English one.
      test('has no strings English lacks', () {
        expect(
          _messages(arb).toSet().difference(_messages(english).toSet()),
          isEmpty,
        );
      });

      test('keeps the placeholders of each string', () {
        for (final key in _messages(arb)) {
          expect(
            _placeholders(arb[key] as String),
            _placeholders(english[key] as String),
            reason: key,
          );
        }
      });

      test('is translated, not a copy of English', () {
        final same = _messages(arb).where((k) => arb[k] == english[k]).toList();
        expect(same, isEmpty);
      });

      test('counts read for 0, 1, 2 and 25 people', () {
        final l10n = lookupAppLocalizations(Locale(code));
        for (final n in [0, 1, 2, 25]) {
          for (final text in [
            l10n.broadcastPeopleCount(n),
            l10n.broadcastSentTo(n),
            l10n.broadcastNotSentTo(n),
            l10n.broadcastSendTooltip(n),
          ]) {
            expect(text, isNotEmpty);
            expect(text, isNot(contains('{')), reason: text);
          }
        }
      });

      testWidgets('a screen in this language has Flutter\'s own texts too', (
        tester,
      ) async {
        late String title;
        late String back;
        await tester.pumpWidget(
          MaterialApp(
            locale: Locale(code),
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: Builder(
              builder: (context) {
                title = AppLocalizations.of(context).broadcastListsTitle;
                back = MaterialLocalizations.of(context).backButtonTooltip;
                return Text(title);
              },
            ),
          ),
        );
        expect(title, arb['broadcastListsTitle']);
        expect(back, isNot('Back'), reason: 'Material texts in $code');
        expect(tester.takeException(), isNull);
      });
    });
  }
}
