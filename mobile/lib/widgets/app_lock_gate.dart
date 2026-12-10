import 'package:flutter/material.dart';
import 'package:mobile/services/app_lock.dart';
import 'package:mobile/services/panic_wipe.dart';
import 'package:mobile/themes/app_themes.dart';

/// Covers the app with the lock screen while [AppLock] says it is locked, and
/// tells it when the app leaves and returns. With [PanicWipe] on, holding
/// Unlock runs [onPanicWipe].
class AppLockGate extends StatefulWidget {
  final Widget child;
  final AppLock lock;
  final PanicWipe panic;
  final Future<void> Function()? onPanicWipe;

  AppLockGate({
    super.key,
    required this.child,
    AppLock? lock,
    PanicWipe? panic,
    this.onPanicWipe,
  }) : lock = lock ?? AppLock.instance,
       panic = panic ?? PanicWipe.instance;

  @override
  State<AppLockGate> createState() => _AppLockGateState();
}

class _AppLockGateState extends State<AppLockGate> with WidgetsBindingObserver {
  bool _autoAsked = false;
  bool _failed = false;
  bool _confirmingWipe = false;
  bool? _wiped;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    widget.lock.addListener(_onChange);
    _onChange();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    widget.lock.removeListener(_onChange);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused) widget.lock.didLeave();
    if (state == AppLifecycleState.resumed) widget.lock.didReturn();
  }

  /// Asks for the fingerprint as soon as the lock shows, once. If the person
  /// cancels, they tap Unlock to try again instead of being asked in a loop.
  void _onChange() {
    if (!widget.lock.locked) {
      _autoAsked = false;
      _failed = false;
      _confirmingWipe = false;
      _wiped = null;
      return;
    }
    if (_autoAsked) return;
    _autoAsked = true;
    WidgetsBinding.instance.addPostFrameCallback((_) => _unlock());
  }

  Future<void> _unlock() async {
    if (!mounted || !widget.lock.locked) return;
    setState(() => _failed = false);
    final ok = await widget.lock.unlock();
    if (mounted && !ok) setState(() => _failed = true);
  }

  /// Holding Unlock asks first, unless the person turned that off.
  void _holdUnlock() {
    if (widget.panic.askFirst) {
      setState(() => _confirmingWipe = true);
    } else {
      _wipe();
    }
  }

  Future<void> _wipe() async {
    setState(() => _confirmingWipe = false);
    var done = true;
    try {
      await widget.onPanicWipe!();
    } catch (e) {
      debugPrint("Panic wipe failed: $e");
      done = false;
    }
    if (mounted) setState(() => _wiped = done);
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge([
        widget.lock,
        widget.lock.callScreenOpen,
        widget.panic,
      ]),
      builder: (context, _) {
        final covered = widget.lock.locked && !widget.lock.callScreenOpen.value;
        return Stack(
          children: [
            // The app is kept in the tree, but nothing in it can be seen,
            // reached or read out while it is covered.
            ExcludeSemantics(
              excluding: covered,
              child: IgnorePointer(ignoring: covered, child: widget.child),
            ),
            if (covered)
              Positioned.fill(
                child: _LockScreen(
                  failed: _failed,
                  onUnlock: widget.panic.wiping ? null : _unlock,
                  onHoldUnlock:
                      widget.panic.enabled &&
                          widget.onPanicWipe != null &&
                          !widget.panic.wiping
                      ? _holdUnlock
                      : null,
                  confirmingWipe: _confirmingWipe,
                  onConfirmWipe: _wipe,
                  onCancelWipe: () => setState(() => _confirmingWipe = false),
                  wiped: _wiped,
                ),
              ),
          ],
        );
      },
    );
  }
}

class _LockScreen extends StatelessWidget {
  final bool failed;
  final VoidCallback? onUnlock;

  /// Null when holding Unlock does nothing more.
  final VoidCallback? onHoldUnlock;
  final bool confirmingWipe;
  final VoidCallback onConfirmWipe;
  final VoidCallback onCancelWipe;

  /// Whether a wipe from this screen worked. Null if there was none.
  final bool? wiped;

  const _LockScreen({
    required this.failed,
    required this.onUnlock,
    required this.onHoldUnlock,
    required this.confirmingWipe,
    required this.onConfirmWipe,
    required this.onCancelWipe,
    required this.wiped,
  });

  bool get _isError =>
      !confirmingWipe && (wiped == false || (wiped == null && failed));

  String get _message => switch (wiped) {
    true => 'The chats and keys on this phone were erased.',
    false => 'Couldn\'t erase everything. Hold Unlock to try again.',
    null =>
      failed
          ? 'That didn\'t work. Try again.'
          : 'Use your fingerprint, face or screen lock to open it.',
  };

  @override
  Widget build(BuildContext context) {
    return Material(
      color: context.colors.surface,
      child: SafeArea(
        child: Center(
          child: Padding(
            padding: const EdgeInsets.all(Insets.xl),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Image.asset(
                  'assets/launcher/elephant.png',
                  width: 88,
                  height: 88,
                ),
                const SizedBox(height: Insets.lg),
                Text(
                  confirmingWipe ? 'Wipe this phone?' : 'Elephant is locked',
                  style: context.text.headlineSmall,
                  textAlign: TextAlign.center,
                ),
                const SizedBox(height: Insets.sm),
                Text(
                  confirmingWipe
                      ? 'This erases your chats and encryption keys on this '
                            'phone and signs you out. It can\'t be undone.'
                      : _message,
                  style: context.text.bodyMedium?.copyWith(
                    color: _isError
                        ? context.colors.error
                        : context.colors.onSurfaceVariant,
                  ),
                  textAlign: TextAlign.center,
                ),
                const SizedBox(height: Insets.xl),
                if (confirmingWipe)
                  Wrap(
                    alignment: WrapAlignment.center,
                    spacing: Insets.sm,
                    runSpacing: Insets.sm,
                    children: [
                      TextButton(
                        onPressed: onCancelWipe,
                        child: const Text('Cancel'),
                      ),
                      FilledButton(
                        style: FilledButton.styleFrom(
                          backgroundColor: context.colors.error,
                          foregroundColor: context.colors.onError,
                        ),
                        onPressed: onConfirmWipe,
                        child: const Text('Wipe'),
                      ),
                    ],
                  )
                else
                  FilledButton.icon(
                    onPressed: onUnlock,
                    onLongPress: onHoldUnlock,
                    icon: const Icon(Icons.lock_open_rounded),
                    label: const Text('Unlock'),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
