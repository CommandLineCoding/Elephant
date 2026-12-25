import 'package:flutter/material.dart';
import 'package:mobile/core/language_names.dart';
import 'package:mobile/l10n/l10n.dart';
import 'package:mobile/services/language_settings.dart';

/// The languages to offer, English first, then the rest by their English
/// name.
List<String> offeredLanguages() {
  final codes = AppLocalizations.supportedLocales
      .map((l) => l.languageCode)
      .toSet()
      .toList();
  String sortName(String code) =>
      code == 'en' ? '' : (languageNames[code]?.english ?? code);
  codes.sort((a, b) => sortName(a).compareTo(sortName(b)));
  return codes;
}

/// What the Language setting says it is set to.
String languageSubtitle(BuildContext context) {
  final code = LanguageSettings.instance.code;
  if (code == null) return context.l10n.languageFollowPhone;
  return languageNames[code]?.own ?? code;
}

/// Asks which language the app should show.
Future<void> chooseLanguage(BuildContext context) async {
  const phone = '';
  final current = LanguageSettings.instance.code ?? phone;
  final chosen = await showDialog<String>(
    context: context,
    builder: (dialogContext) => SimpleDialog(
      title: Text(dialogContext.l10n.languageTitle),
      children: [
        for (final code in [phone, ...offeredLanguages()])
          SimpleDialogOption(
            key: ValueKey('language-${code.isEmpty ? 'phone' : code}'),
            onPressed: () => Navigator.pop(dialogContext, code),
            child: Row(
              children: [
                Expanded(
                  child: code == phone
                      ? Text(dialogContext.l10n.languageFollowPhone)
                      : Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(languageNames[code]?.own ?? code),
                            if (code != 'en')
                              Text(
                                languageNames[code]?.english ?? code,
                                style: Theme.of(dialogContext)
                                    .textTheme
                                    .bodySmall,
                              ),
                          ],
                        ),
                ),
                if (code == current) const Icon(Icons.check_rounded),
              ],
            ),
          ),
      ],
    ),
  );
  if (chosen == null) return;
  await LanguageSettings.instance.set(chosen == phone ? null : chosen);
}
