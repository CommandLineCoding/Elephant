import 'package:flutter/widgets.dart';
import 'package:mobile/l10n/app_localizations.dart';

export 'package:mobile/l10n/app_localizations.dart';

/// `context.l10n.someKey` reads a string from lib/l10n/app_en.arb.
extension AppLocalizationsContext on BuildContext {
  AppLocalizations get l10n => AppLocalizations.of(this);
}
