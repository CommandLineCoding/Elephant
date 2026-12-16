import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

/// Which devices each person has, as this phone last learned it, so a message
/// can be encrypted for every one of them without asking the server each time.
/// A list can be out of date: the server says so when a message is sent with
/// one (`devices_changed`), and the list is replaced then.
class DeviceDirectory {
  static const _pref = 'device_directory';

  Map<String, List<int>>? _cache;

  Future<Map<String, List<int>>> _load() async {
    final cached = _cache;
    if (cached != null) return cached;
    Map<String, List<int>> loaded = {};
    try {
      final raw = (await SharedPreferences.getInstance()).getString(_pref);
      if (raw != null) {
        final decoded = jsonDecode(raw) as Map<String, dynamic>;
        loaded = {
          for (final e in decoded.entries)
            e.key: [for (final n in e.value as List) n as int],
        };
      }
    } catch (_) {
      loaded = {}; // unreadable: ask the server again
    }
    return _cache = loaded;
  }

  Future<void> _save() async {
    final map = _cache ?? {};
    await (await SharedPreferences.getInstance()).setString(
      _pref,
      jsonEncode(map),
    );
  }

  static String _key(String userId) => userId.trim().toLowerCase();

  /// The person's devices, lowest first, or null if this phone doesn't know.
  Future<List<int>?> devicesOf(String userId) async =>
      (await _load())[_key(userId)];

  Future<void> remember(String userId, Iterable<int> devices) async {
    final list = devices.toSet().toList()..sort();
    (await _load())[_key(userId)] = list;
    await _save();
  }

  Future<void> forget(String userId) async {
    (await _load()).remove(_key(userId));
    await _save();
  }

  Future<void> clear() async {
    _cache = {};
    await (await SharedPreferences.getInstance()).remove(_pref);
  }
}
