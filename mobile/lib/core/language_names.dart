/// Each language the app comes in, by code: its name in its own script, so
/// people can find their language whatever the app is showing, and in
/// English. A language added as `lib/l10n/app_<code>.arb` needs a line here
/// and in `android/app/src/main/res/xml/locales_config.xml`;
/// `test/language_setting_test.dart` checks both.
const languageNames = <String, ({String own, String english})>{
  'en': (own: 'English', english: 'English'),
  'as': (own: 'অসমীয়া', english: 'Assamese'),
  'bn': (own: 'বাংলা', english: 'Bengali'),
  'gu': (own: 'ગુજરાતી', english: 'Gujarati'),
  'hi': (own: 'हिन्दी', english: 'Hindi'),
  'kn': (own: 'ಕನ್ನಡ', english: 'Kannada'),
  'ml': (own: 'മലയാളം', english: 'Malayalam'),
  'mr': (own: 'मराठी', english: 'Marathi'),
  'ne': (own: 'नेपाली', english: 'Nepali'),
  'or': (own: 'ଓଡ଼ିଆ', english: 'Odia'),
  'pa': (own: 'ਪੰਜਾਬੀ', english: 'Punjabi'),
  'ta': (own: 'தமிழ்', english: 'Tamil'),
  'te': (own: 'తెలుగు', english: 'Telugu'),
  'ur': (own: 'اردو', english: 'Urdu'),
};
