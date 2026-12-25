import 'package:flutter/widgets.dart';
import 'package:mobile/l10n/app_localizations.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// The language the app shows. By default it follows the phone (and, on
/// Android 13 and later, the language picked for Elephant in the phone's
/// settings); this lets someone choose one for Elephant from inside the app.
/// Kept on the phone only.
class LanguageSettings extends ChangeNotifier {
  /// The one the app uses. Tests replace it.
  static LanguageSettings instance = LanguageSettings();

  static const _key = 'app_language';

  String? _code;

  /// The chosen language's code, or null to follow the phone.
  String? get code => _code;

  /// The locale to give the app, or null to follow the phone.
  Locale? get locale => _code == null ? null : Locale(_code!);

  /// Whether the app comes in [code].
  static bool offers(String? code) =>
      code != null &&
      AppLocalizations.supportedLocales.any((l) => l.languageCode == code);

  Future<void> load() async {
    final prefs = await SharedPreferences.getInstance();
    final saved = prefs.getString(_key);
    // A language a later version dropped falls back to the phone's.
    _code = offers(saved) ? saved : null;
    notifyListeners();
  }

  /// Chooses [code], or the phone's language when null.
  Future<void> set(String? code) async {
    if (code != null && !offers(code)) return;
    if (code == _code) return;
    _code = code;
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    if (code == null) {
      await prefs.remove(_key);
    } else {
      await prefs.setString(_key, code);
    }
  }
}
