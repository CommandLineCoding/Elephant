import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Whether the app keeps its movement to a minimum.
enum ReduceMotion {
  system('Follow my phone'),
  on('On'),
  off('Off');

  final String label;
  const ReduceMotion(this.label);

  static ReduceMotion byName(String? name) => values.firstWhere(
    (m) => m.name == name,
    orElse: () => ReduceMotion.system,
  );
}

/// The reduce-motion choice. By default the app follows the phone's own
/// setting ("Remove animations"); this lets someone turn it on or off for
/// Elephant alone. Kept on the phone only.
class MotionSettings extends ChangeNotifier {
  /// The one the app uses. Tests replace it.
  static MotionSettings instance = MotionSettings();

  static const _key = 'reduce_motion';

  ReduceMotion _choice = ReduceMotion.system;

  ReduceMotion get choice => _choice;

  Future<void> load() async {
    final prefs = await SharedPreferences.getInstance();
    _choice = ReduceMotion.byName(prefs.getString(_key));
    notifyListeners();
  }

  Future<void> set(ReduceMotion choice) async {
    if (choice == _choice) return;
    _choice = choice;
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_key, choice.name);
  }

  /// Whether motion is reduced, given whether the phone asks for it.
  bool reduced({required bool phoneAsks}) => switch (_choice) {
    ReduceMotion.system => phoneAsks,
    ReduceMotion.on => true,
    ReduceMotion.off => false,
  };
}

extension ReducedMotionX on BuildContext {
  /// [normal], or no time at all when motion is reduced. For decorative
  /// movement: a screen changing size, a button growing, a fade.
  Duration motion(Duration normal) =>
      MediaQuery.disableAnimationsOf(this) ? Duration.zero : normal;
}

/// A screen change with no slide or fade.
class _NoTransitions extends PageTransitionsBuilder {
  const _NoTransitions();

  @override
  Widget buildTransitions<T>(
    PageRoute<T> route,
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) => child;
}

const noMotionTransitions = PageTransitionsTheme(
  builders: {
    TargetPlatform.android: _NoTransitions(),
    TargetPlatform.iOS: _NoTransitions(),
    TargetPlatform.linux: _NoTransitions(),
    TargetPlatform.macOS: _NoTransitions(),
    TargetPlatform.windows: _NoTransitions(),
  },
);
