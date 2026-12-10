import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// The steps of a panic wipe. A class so a test can stand in for them.
abstract class Wiper {
  /// Signs out every other device on the server.
  Future<void> signOutOtherDevices();

  /// Erases the chats, the encryption keys and the remembered account on this
  /// phone.
  Future<void> eraseThisDevice();

  /// The usual sign out.
  Future<void> signOutThisDevice();
}

/// Erases this phone's chats and keys in one step, for when there is no time
/// to delete them one by one. Off until the person turns it on.
class PanicWipe extends ChangeNotifier {
  /// [serverWait] is for tests; the app uses the default.
  PanicWipe({this.serverWait = const Duration(seconds: 4)});

  /// The app's setting. Not final so a test can swap in its own.
  static PanicWipe instance = PanicWipe();

  static const _enabledKey = 'panic_wipe';
  static const _askFirstKey = 'panic_wipe_ask_first';
  static const _otherDevicesKey = 'panic_wipe_other_devices';

  /// How long the wipe waits for the server before it erases this phone
  /// anyway.
  final Duration serverWait;

  bool _enabled = false;
  bool _askFirst = true;
  bool _otherDevices = false;
  bool _wiping = false;

  bool get enabled => _enabled;

  /// Whether the person is asked to confirm before the wipe.
  bool get askFirst => _askFirst;

  /// Whether the wipe also signs out the person's other devices.
  bool get otherDevices => _otherDevices;

  /// True while a wipe runs.
  bool get wiping => _wiping;

  /// Reads the settings. Call it once at startup.
  Future<void> load() async {
    final prefs = await SharedPreferences.getInstance();
    _enabled = prefs.getBool(_enabledKey) ?? false;
    _askFirst = prefs.getBool(_askFirstKey) ?? true;
    _otherDevices = prefs.getBool(_otherDevicesKey) ?? false;
    notifyListeners();
  }

  Future<void> setEnabled(bool on) async {
    _enabled = on;
    await (await SharedPreferences.getInstance()).setBool(_enabledKey, on);
    notifyListeners();
  }

  Future<void> setAskFirst(bool on) async {
    _askFirst = on;
    await (await SharedPreferences.getInstance()).setBool(_askFirstKey, on);
    notifyListeners();
  }

  Future<void> setOtherDevices(bool on) async {
    _otherDevices = on;
    await (await SharedPreferences.getInstance()).setBool(_otherDevicesKey, on);
    notifyListeners();
  }

  /// Signs out the other devices if the person asked for it, then erases this
  /// phone and signs out. The server goes first because it needs this
  /// phone's sign-in. If it can't be reached in [serverWait], that step is
  /// skipped: the phone is erased either way.
  Future<void> wipe(Wiper wiper) async {
    if (_wiping) return;
    _wiping = true;
    notifyListeners();
    try {
      if (_otherDevices) {
        try {
          await wiper.signOutOtherDevices().timeout(serverWait);
        } catch (e) {
          debugPrint("Couldn't sign out the other devices: $e");
        }
      }
      try {
        await wiper.eraseThisDevice();
      } finally {
        await wiper.signOutThisDevice();
      }
    } finally {
      _wiping = false;
      notifyListeners();
    }
  }
}
