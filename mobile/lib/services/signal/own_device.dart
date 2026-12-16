import 'package:shared_preferences/shared_preferences.dart';

import 'device_address.dart';

/// Which device of the account this phone is. Every account has had one
/// device, number 1, and a phone that was never linked stays that. A phone
/// linked to an existing account is given its number when it is approved.
class OwnDevice {
  static const _pref = 'device_number';

  int? _number;

  Future<int> number() async {
    final cached = _number;
    if (cached != null) return cached;
    final saved = (await SharedPreferences.getInstance()).getInt(_pref);
    return _number = saved != null && saved >= 1 && saved <= 255 ? saved : 1;
  }

  /// The id the server knows this device by.
  Future<String> id() async => deviceIdFor(await number());

  Future<void> set(int number) async {
    _number = number;
    await (await SharedPreferences.getInstance()).setInt(_pref, number);
  }

  /// Back to being the first device, as after signing out.
  Future<void> reset() async {
    _number = 1;
    await (await SharedPreferences.getInstance()).remove(_pref);
  }
}
