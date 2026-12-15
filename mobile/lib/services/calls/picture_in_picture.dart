import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// A small floating window for a video call, when the person leaves the app
/// during one. Android only; elsewhere nothing happens.
///
/// The call screen says when it is up with a video call ([allow]), and the
/// phone says when the window opens or closes ([active]).
class PictureInPicture extends ChangeNotifier {
  PictureInPicture({MethodChannel? channel})
    : _channel = channel ?? const MethodChannel('elephant/pip') {
    _channel.setMethodCallHandler(_onCall);
  }

  /// The app's own.
  static final PictureInPicture instance = PictureInPicture();

  final MethodChannel _channel;
  bool _active = false;

  /// Whether the app is in its floating window now.
  bool get active => _active;

  /// Lets leaving the app open the floating window, or stops it.
  Future<void> allow(bool on) async {
    try {
      await _channel.invokeMethod<void>('allow', {'on': on});
    } on MissingPluginException {
      // Not on Android, or an older build.
    } on PlatformException catch (e) {
      debugPrint("Couldn't change picture-in-picture: $e");
    }
  }

  Future<void> _onCall(MethodCall call) async {
    if (call.method != 'changed') return;
    final args = call.arguments;
    final on = args is Map && args['on'] == true;
    if (on == _active) return;
    _active = on;
    notifyListeners();
  }
}
