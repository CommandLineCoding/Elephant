import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// What the phone says about Bluetooth. A class so tests can stand in for it.
abstract class BluetoothPlatform {
  /// Whether a Bluetooth headset or earbuds are connected right now. Android
  /// reports this without any permission.
  Future<bool> headsetConnected();

  /// Whether the app may connect to Bluetooth devices (always true before
  /// Android 12).
  Future<bool> permissionGranted();

  /// Asks the person. Answers whether they allowed it.
  Future<bool> requestPermission();
}

class ChannelBluetoothPlatform implements BluetoothPlatform {
  const ChannelBluetoothPlatform();

  static const _channel = MethodChannel('elephant/call');

  @override
  Future<bool> headsetConnected() async =>
      await _channel.invokeMethod<bool>('bluetoothHeadsetConnected') ?? false;

  @override
  Future<bool> permissionGranted() async =>
      await _channel.invokeMethod<bool>('bluetoothPermissionGranted') ?? true;

  @override
  Future<bool> requestPermission() async =>
      await _channel.invokeMethod<bool>('requestBluetoothPermission') ?? false;
}

/// Asks to use Bluetooth the first time a call starts with a headset
/// connected, and never otherwise: without the permission Android keeps the
/// call's sound on the phone, but nobody who has no headset needs to be asked.
class BluetoothAccess {
  BluetoothAccess({BluetoothPlatform? platform})
    : _platform = platform ?? const ChannelBluetoothPlatform();

  /// The app's own. Tests replace it.
  static BluetoothAccess instance = BluetoothAccess();

  static const _askedKey = 'asked_bluetooth_connect';

  final BluetoothPlatform _platform;

  /// Asks if a headset is connected, the permission is missing and the person
  /// hasn't been asked before. Never throws: a call goes on without it.
  Future<void> askIfUseful() async {
    try {
      if (!await _platform.headsetConnected()) return;
      if (await _platform.permissionGranted()) return;
      final prefs = await SharedPreferences.getInstance();
      if (prefs.getBool(_askedKey) ?? false) return;
      await prefs.setBool(_askedKey, true);
      await _platform.requestPermission();
    } catch (e) {
      debugPrint("Couldn't ask to use Bluetooth: $e");
    }
  }
}
