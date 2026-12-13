import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';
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

/// Runs every step, even after one of them fails, then throws the first
/// error. A wipe should erase as much as it can.
Future<void> runEveryStep(List<Future<void> Function()> steps) async {
  Object? first;
  StackTrace? firstTrace;
  for (final step in steps) {
    try {
      await step();
    } catch (e, trace) {
      debugPrint("A wipe step failed: $e");
      first ??= e;
      firstTrace ??= trace;
    }
  }
  if (first != null) Error.throwWithStackTrace(first, firstTrace!);
}

/// The saved settings a wipe keeps: how this phone is set up, nothing about
/// the account or its chats. Every other key is removed, so a setting added
/// later is erased unless it is listed here.
const phoneSettings = {
  'app_theme',
  'reduce_motion',
  'message_text_size',
  'chat_wallpaper',
  'link_previews',
  'unarchive_on_message',
  'app_lock',
  'app_lock_after_seconds',
  'screen_security',
  'incognito_keyboard',
  'asked_bluetooth_connect',
  'push_enabled',
  'push_enabled_at',
  'push_show_names',
  // Signing out uses it to take this phone off the server's push list, and
  // then forgets it.
  'push_endpoint',
  'panic_wipe',
  'panic_wipe_ask_first',
  'panic_wipe_other_devices',
};

/// Removes every saved setting except [phoneSettings].
Future<void> forgetAccountSettings() async {
  final prefs = await SharedPreferences.getInstance();
  for (final key in prefs.getKeys().difference(phoneSettings)) {
    await prefs.remove(key);
  }
}

/// The app's cache folder. Not final so a test can point it elsewhere.
@visibleForTesting
Future<Directory> Function() cacheFolder = getTemporaryDirectory;

/// Empties the cache folder. An export handed to the share sheet is written
/// there, and stays until the system needs the space.
Future<void> emptyCache() async {
  final folder = await cacheFolder();
  if (!await folder.exists()) return;
  await runEveryStep([
    for (final entry in await folder.list().toList())
      () => entry.delete(recursive: true),
  ]);
}

/// A [Wiper] made of the app's own calls.
class AppWiper implements Wiper {
  final Future<void> Function() otherDevices;

  /// Stops new messages from arriving. Runs before anything is erased, so
  /// nothing is written back afterwards.
  final void Function() disconnect;
  final Future<void> Function() erase;
  final Future<void> Function() signOut;

  AppWiper({
    required this.otherDevices,
    required this.disconnect,
    required this.erase,
    required this.signOut,
  });

  @override
  Future<void> signOutOtherDevices() => otherDevices();

  @override
  Future<void> eraseThisDevice() =>
      runEveryStep([() async => disconnect(), erase]);

  @override
  Future<void> signOutThisDevice() => signOut();
}

/// Erases this phone's chats and keys in one step, for when there is no time
/// to delete them one by one. Off until the person turns it on.
class PanicWipe extends ChangeNotifier {
  /// [serverWait] and [eraseWait] are for tests; the app uses the defaults.
  PanicWipe({
    this.serverWait = const Duration(seconds: 2),
    this.eraseWait = const Duration(seconds: 15),
  });

  /// The app's setting. Not final so a test can swap in its own.
  static PanicWipe instance = PanicWipe();

  static const _enabledKey = 'panic_wipe';
  static const _askFirstKey = 'panic_wipe_ask_first';
  static const _otherDevicesKey = 'panic_wipe_other_devices';

  /// The question before a wipe, the same in settings and on the lock screen.
  static const confirmTitle = 'Wipe this phone?';
  static const confirmMessage =
      'This can\'t be undone. Your chats, encryption keys and saved account '
      'on this phone are erased, and you\'re signed out.';
  static const confirmLabel = 'Wipe this phone';

  /// How long the wipe waits for the server before it erases this phone
  /// anyway.
  final Duration serverWait;

  /// How long erasing this phone may take before the wipe gives up on it and
  /// signs out anyway.
  final Duration eraseWait;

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
  /// phone to still be signed in. If it can't be reached in [serverWait],
  /// that step is skipped: the phone is erased either way. Signing out runs
  /// even if erasing fails or takes longer than [eraseWait].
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
        await wiper.eraseThisDevice().timeout(eraseWait);
      } finally {
        await wiper.signOutThisDevice();
      }
    } finally {
      _wiping = false;
      notifyListeners();
    }
  }
}
