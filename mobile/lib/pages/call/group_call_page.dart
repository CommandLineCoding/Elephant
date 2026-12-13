import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../controllers/call/group_call_controller.dart';
import '../../services/app_lock.dart';
import '../../services/calls/call_log.dart';
import '../../themes/app_themes.dart';
import '../../widgets/ui/avatar.dart';

/// The screen for a group voice call: ringing, then everyone in it with
/// mute and leave. It closes itself once the call is over.
class GroupCallPage extends StatefulWidget {
  final GroupCallController controller;

  const GroupCallPage({super.key, required this.controller});

  static Route<void> route(GroupCallController controller) => MaterialPageRoute(
    settings: const RouteSettings(name: routeName),
    builder: (_) => GroupCallPage(controller: controller),
  );

  static const routeName = '/group-call';

  @override
  State<GroupCallPage> createState() => _GroupCallPageState();
}

class _GroupCallPageState extends State<GroupCallPage> {
  Timer? _ticker;
  bool _closing = false;

  GroupCallController get _call => widget.controller;

  @override
  void initState() {
    super.initState();
    _call.addListener(_onChange);
    // Joining shouldn't need unlocking the phone, or the app lock.
    _call.sounds.overLockScreen(true);
    AppLock.instance.callScreenOpen.value = true;
    WidgetsBinding.instance.addPostFrameCallback((_) => _onChange());
    _ticker = Timer.periodic(const Duration(seconds: 1), (_) {
      if (_call.phase == GroupCallPhase.inCall && mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _ticker?.cancel();
    _call.removeListener(_onChange);
    _call.sounds.overLockScreen(false);
    Future.microtask(() => AppLock.instance.callScreenOpen.value = false);
    super.dispose();
  }

  void _onChange() {
    if (!mounted) return;
    if (_call.phase == GroupCallPhase.idle && !_closing) {
      _closing = true;
      Navigator.of(context).maybePop();
      return;
    }
    setState(() {});
  }

  String get _title => _call.groupName.isNotEmpty
      ? _call.groupName
      : (_call.starterName.isEmpty ? 'Group call' : _call.starterName);

  String get _status {
    switch (_call.phase) {
      case GroupCallPhase.incoming:
        final who = _call.starterName.isEmpty ? 'Someone' : _call.starterName;
        return '$who started a group call';
      case GroupCallPhase.joining:
        return 'Connecting…';
      case GroupCallPhase.inCall:
        return _call.peers.isEmpty
            ? 'Waiting for others…'
            : formatCallDuration(_call.elapsed);
      case GroupCallPhase.ended:
        return _call.endedText ?? 'Call ended';
      case GroupCallPhase.idle:
        return '';
    }
  }

  @override
  Widget build(BuildContext context) {
    final phase = _call.phase;
    return PopScope(
      // Leaving the screen doesn't leave the call.
      child: AnnotatedRegion<SystemUiOverlayStyle>(
        value: SystemUiOverlayStyle.light,
        child: Scaffold(
          backgroundColor: const Color(0xFF101318),
          body: SafeArea(
            // Scrolls when the text is large or the phone is on its side, and
            // otherwise keeps the buttons at the bottom.
            child: LayoutBuilder(
              builder: (context, box) => SingleChildScrollView(
                child: ConstrainedBox(
                  constraints: BoxConstraints(minHeight: box.maxHeight),
                  child: IntrinsicHeight(
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: Insets.xl,
                      ),
                      child: Column(
                        children: [
                          Align(
                            alignment: Alignment.centerLeft,
                            child: IconButton(
                              tooltip: 'Back to chat',
                              icon: const Icon(
                                Icons.keyboard_arrow_down_rounded,
                              ),
                              color: Colors.white70,
                              onPressed: () => Navigator.of(context).maybePop(),
                            ),
                          ),
                          const SizedBox(height: Insets.md),
                          Text(
                            _title,
                            textAlign: TextAlign.center,
                            style: context.text.headlineSmall?.copyWith(
                              color: Colors.white,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          const SizedBox(height: Insets.sm),
                          Semantics(
                            liveRegion: true,
                            child: Text(
                              _status,
                              textAlign: TextAlign.center,
                              style: context.text.bodyLarge?.copyWith(
                                color: Colors.white70,
                                fontFeatures: const [
                                  FontFeature.tabularFigures(),
                                ],
                              ),
                            ),
                          ),
                          const SizedBox(height: Insets.sm),
                          Row(
                            mainAxisAlignment: MainAxisAlignment.center,
                            children: [
                              const Icon(
                                Icons.lock_outline_rounded,
                                size: 14,
                                color: Colors.white60,
                              ),
                              const SizedBox(width: Insets.xs),
                              Flexible(
                                child: Text(
                                  'End-to-end encrypted',
                                  textAlign: TextAlign.center,
                                  style: context.text.bodySmall?.copyWith(
                                    color: Colors.white60,
                                  ),
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: Insets.xl),
                          Expanded(child: _people(context)),
                          if (phase == GroupCallPhase.incoming)
                            _IncomingActions(call: _call)
                          else if (phase != GroupCallPhase.ended)
                            _InCallActions(call: _call),
                          const SizedBox(height: Insets.xxl),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// Everyone in the call, you first.
  Widget _people(BuildContext context) {
    if (_call.phase == GroupCallPhase.incoming ||
        _call.phase == GroupCallPhase.ended) {
      return const SizedBox.shrink();
    }
    final tiles = <Widget>[
      _PersonTile(
        name: 'You',
        seed: 'me',
        note: _call.muted ? 'Muted' : null,
        speaking: _call.speaking,
      ),
      for (final peer in _call.peers.values)
        _PersonTile(
          name: peer.name.isEmpty ? 'Someone' : peer.name,
          seed: peer.id,
          note: switch (peer.link) {
            PeerLink.connecting => 'Connecting…',
            PeerLink.connected => null,
            PeerLink.failed => "Couldn't connect",
          },
          failed: peer.link == PeerLink.failed,
          speaking: peer.speaking,
        ),
    ];
    return Center(
      child: Wrap(
        alignment: WrapAlignment.center,
        spacing: Insets.xl,
        runSpacing: Insets.xl,
        children: tiles,
      ),
    );
  }
}

class _PersonTile extends StatelessWidget {
  final String name;
  final String seed;
  final String? note;
  final bool failed;
  final bool speaking;

  const _PersonTile({
    required this.name,
    required this.seed,
    this.note,
    this.failed = false,
    this.speaking = false,
  });

  @override
  Widget build(BuildContext context) {
    return Semantics(
      label: [name, if (speaking) 'speaking', ?note].join(', '),
      excludeSemantics: true,
      child: SizedBox(
        width: 120,
        child: Column(
          children: [
            // A ring while they talk. It doesn't animate, so it also suits
            // people who turned motion off.
            Container(
              padding: const EdgeInsets.all(4),
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                border: Border.all(
                  color: speaking
                      ? const Color(0xFF4ADE80)
                      : Colors.transparent,
                  width: 3,
                ),
              ),
              child: ElephantAvatar(name: name, seed: seed, size: 84),
            ),
            const SizedBox(height: Insets.sm),
            Text(
              name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: context.text.bodyLarge?.copyWith(color: Colors.white),
            ),
            if (note != null)
              Text(
                note!,
                style: context.text.bodySmall?.copyWith(
                  color: failed ? const Color(0xFFFF8A8A) : Colors.white60,
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _IncomingActions extends StatelessWidget {
  final GroupCallController call;

  const _IncomingActions({required this.call});

  @override
  Widget build(BuildContext context) {
    return Wrap(
      alignment: WrapAlignment.spaceEvenly,
      crossAxisAlignment: WrapCrossAlignment.start,
      spacing: Insets.lg,
      runSpacing: Insets.lg,
      children: [
        _RoundButton(
          icon: Icons.call_end_rounded,
          label: 'Decline',
          background: _red,
          onPressed: call.decline,
        ),
        _RoundButton(
          icon: Icons.call_rounded,
          label: 'Join',
          background: const Color(0xFF2E9D5B),
          onPressed: () async {
            final error = await call.join();
            if (error != null && context.mounted) {
              ScaffoldMessenger.of(
                context,
              ).showSnackBar(SnackBar(content: Text(error)));
            }
          },
        ),
      ],
    );
  }
}

class _InCallActions extends StatelessWidget {
  final GroupCallController call;

  const _InCallActions({required this.call});

  @override
  Widget build(BuildContext context) {
    return Wrap(
      alignment: WrapAlignment.spaceEvenly,
      crossAxisAlignment: WrapCrossAlignment.start,
      spacing: Insets.lg,
      runSpacing: Insets.lg,
      children: [
        _RoundButton(
          icon: call.muted ? Icons.mic_off_rounded : Icons.mic_none_rounded,
          label: call.muted ? 'Unmute' : 'Mute',
          selected: call.muted,
          onPressed: call.toggleMute,
        ),
        _RoundButton(
          icon: Icons.call_end_rounded,
          label: 'Leave',
          background: _red,
          onPressed: call.leave,
        ),
        _RoundButton(
          icon: Icons.volume_up_rounded,
          label: call.speaker ? 'Speaker on' : 'Speaker',
          selected: call.speaker,
          onPressed: call.toggleSpeaker,
        ),
      ],
    );
  }
}

const _red = Color(0xFFD64545);

class _RoundButton extends StatelessWidget {
  final IconData icon;
  final String label;
  final VoidCallback onPressed;
  final Color? background;
  final bool selected;

  const _RoundButton({
    required this.icon,
    required this.label,
    required this.onPressed,
    this.background,
    this.selected = false,
  });

  @override
  Widget build(BuildContext context) {
    final fill =
        background ?? (selected ? Colors.white : Colors.white.withAlpha(30));
    final iconColor = background != null
        ? Colors.white
        : (selected ? const Color(0xFF101318) : Colors.white);
    return Semantics(
      button: true,
      toggled: background == null ? selected : null,
      label: label,
      excludeSemantics: true,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Material(
            color: fill,
            shape: const CircleBorder(),
            child: InkWell(
              customBorder: const CircleBorder(),
              onTap: onPressed,
              child: SizedBox(
                width: 68,
                height: 68,
                child: Icon(icon, color: iconColor, size: 30),
              ),
            ),
          ),
          const SizedBox(height: Insets.sm),
          Text(
            label,
            style: context.text.bodySmall?.copyWith(color: Colors.white70),
          ),
        ],
      ),
    );
  }
}
