import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';

import '../../controllers/call/call_controller.dart';
import '../../services/app_lock.dart';
import '../../services/calls/call_log.dart';
import '../../services/calls/call_media.dart';
import '../../services/calls/picture_in_picture.dart';
import '../../themes/app_themes.dart';
import '../../widgets/ui/avatar.dart';
import '../../widgets/ui/feedback.dart';

/// Draws a [renderer]'s picture, mirrored for our own front camera.
typedef VideoPictureBuilder =
    Widget Function(
      BuildContext context,
      RTCVideoRenderer renderer, {
      required bool mirror,
    });

/// The screen for a call: ringing, incoming (accept or decline) and in call
/// (mute, speaker, hang up). It closes itself once the call is over.
class CallPage extends StatefulWidget {
  final CallController controller;

  /// Draws one of the call's pictures. The app's own uses WebRTC; tests pass
  /// something that needs no camera.
  final VideoPictureBuilder videoPicture;

  /// The floating window for a video call. Tests pass their own.
  final PictureInPicture? pip;

  const CallPage({
    super.key,
    required this.controller,
    this.videoPicture = _webRtcPicture,
    this.pip,
  });

  static Route<void> route(CallController controller) => MaterialPageRoute(
    settings: const RouteSettings(name: routeName),
    builder: (_) => CallPage(controller: controller),
  );

  static const routeName = '/call';

  static Widget _webRtcPicture(
    BuildContext context,
    RTCVideoRenderer renderer, {
    required bool mirror,
  }) => RTCVideoView(
    renderer,
    mirror: mirror,
    objectFit: RTCVideoViewObjectFit.RTCVideoViewObjectFitCover,
  );

  @override
  State<CallPage> createState() => _CallPageState();
}

class _CallPageState extends State<CallPage> {
  Timer? _ticker;
  bool _closing = false;

  CallController get _call => widget.controller;
  PictureInPicture get _pip => widget.pip ?? PictureInPicture.instance;

  /// Whether the phone has been told it may shrink the app to a floating
  /// window: only while a video call is connected.
  bool _pipAllowed = false;

  void _syncPictureInPicture() {
    final want = _call.video && _call.phase == CallPhase.connected;
    if (want == _pipAllowed) return;
    _pipAllowed = want;
    unawaited(_pip.allow(want));
  }

  @override
  void initState() {
    super.initState();
    _call.addListener(_onChange);
    _pip.addListener(_onChange);
    // Answering shouldn't need unlocking the phone, or the app lock.
    _call.sounds.overLockScreen(true);
    AppLock.instance.callScreenOpen.value = true;
    // The call may already have failed to start.
    WidgetsBinding.instance.addPostFrameCallback((_) => _onChange());
    // Redraws the call timer.
    _ticker = Timer.periodic(const Duration(seconds: 1), (_) {
      if (_call.phase == CallPhase.connected && mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _ticker?.cancel();
    _call.removeListener(_onChange);
    _pip.removeListener(_onChange);
    if (_pipAllowed) unawaited(_pip.allow(false));
    // Leaving the call screen puts the app back behind the lock screen.
    _call.sounds.overLockScreen(false);
    // Not while the tree is being torn down: the lock redraws on this.
    Future.microtask(() => AppLock.instance.callScreenOpen.value = false);
    super.dispose();
  }

  void _onChange() {
    if (!mounted) return;
    if (_call.phase == CallPhase.idle && !_closing) {
      _closing = true;
      Navigator.of(context).maybePop();
      return;
    }
    _syncPictureInPicture();
    setState(() {});
  }

  String get _status {
    switch (_call.phase) {
      case CallPhase.calling:
        return 'Calling…';
      case CallPhase.ringing:
        return 'Ringing…';
      case CallPhase.incoming:
        return _call.video ? 'Incoming video call' : 'Incoming voice call';
      case CallPhase.connecting:
        return 'Connecting…';
      case CallPhase.connected:
        return formatCallDuration(_call.elapsed);
      case CallPhase.ended:
        return _call.endedText ?? 'Call ended';
      case CallPhase.idle:
        return '';
    }
  }

  @override
  Widget build(BuildContext context) {
    final phase = _call.phase;
    final name = _call.peerName.isEmpty
        ? (_call.video ? 'Video call' : 'Voice call')
        : _call.peerName;
    final feeds = _call.feeds;
    if (_call.video &&
        feeds != null &&
        phase != CallPhase.incoming &&
        phase != CallPhase.ended) {
      return _videoCall(context, feeds, name);
    }

    return PopScope(
      // Leaving the screen doesn't end the call; it goes on in the background.
      child: AnnotatedRegion<SystemUiOverlayStyle>(
        value: SystemUiOverlayStyle.light,
        child: Scaffold(
          backgroundColor: const Color(0xFF101318),
          body: SafeArea(
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: Insets.xl),
              child: Column(
                children: [
                  Align(
                    alignment: Alignment.centerLeft,
                    child: IconButton(
                      tooltip: 'Back to chat',
                      icon: const Icon(Icons.keyboard_arrow_down_rounded),
                      color: Colors.white70,
                      onPressed: () => Navigator.of(context).maybePop(),
                    ),
                  ),
                  const Spacer(flex: 2),
                  ElephantAvatar(
                    name: name,
                    seed: _call.peerId ?? name,
                    size: 112,
                  ),
                  const SizedBox(height: Insets.xl),
                  Text(
                    name,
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
                      style: context.text.bodyLarge?.copyWith(
                        color: Colors.white70,
                        fontFeatures: const [FontFeature.tabularFigures()],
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
                        color: Colors.white38,
                      ),
                      const SizedBox(width: Insets.xs),
                      Text(
                        'End-to-end encrypted',
                        style: context.text.bodySmall?.copyWith(
                          color: Colors.white38,
                        ),
                      ),
                    ],
                  ),
                  const Spacer(flex: 3),
                  if (phase == CallPhase.incoming)
                    _IncomingActions(call: _call)
                  else if (phase != CallPhase.ended)
                    _InCallActions(call: _call),
                  const SizedBox(height: Insets.xxl),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// The picture of a call: ours on a small window you can drag, theirs behind
/// it, or ours full screen while the call is still ringing.
extension on _CallPageState {
  Widget _videoCall(BuildContext context, VideoFeeds feeds, String name) {
    final connected = _call.phase == CallPhase.connected;
    final inCall = connected || _call.phase == CallPhase.connecting;
    final front = _call.frontCamera;
    // In the floating window there is room for their picture and nothing else.
    if (_pip.active && connected) {
      return ColoredBox(
        color: Colors.black,
        child: widget.videoPicture(context, feeds.remote, mirror: false),
      );
    }
    return PopScope(
      child: AnnotatedRegion<SystemUiOverlayStyle>(
        value: SystemUiOverlayStyle.light,
        child: Scaffold(
          backgroundColor: Colors.black,
          body: Stack(
            fit: StackFit.expand,
            children: [
              // Their picture; ours, full screen, until the call connects.
              Positioned.fill(
                child: inCall
                    ? widget.videoPicture(context, feeds.remote, mirror: false)
                    : (_call.cameraOn
                          ? widget.videoPicture(
                              context,
                              feeds.local,
                              mirror: front,
                            )
                          : const ColoredBox(color: Color(0xFF101318))),
              ),
              SafeArea(
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: Insets.lg),
                  child: Column(
                    children: [
                      Align(
                        alignment: Alignment.centerLeft,
                        child: IconButton(
                          tooltip: 'Back to chat',
                          icon: const Icon(Icons.keyboard_arrow_down_rounded),
                          color: Colors.white,
                          onPressed: () => Navigator.of(context).maybePop(),
                        ),
                      ),
                      Text(
                        name,
                        textAlign: TextAlign.center,
                        style: context.text.titleLarge?.copyWith(
                          color: Colors.white,
                          fontWeight: FontWeight.w600,
                          shadows: const [Shadow(blurRadius: 6)],
                        ),
                      ),
                      Semantics(
                        liveRegion: true,
                        child: Text(
                          _status,
                          style: context.text.bodyMedium?.copyWith(
                            color: Colors.white,
                            shadows: const [Shadow(blurRadius: 6)],
                            fontFeatures: const [FontFeature.tabularFigures()],
                          ),
                        ),
                      ),
                      if (_call.cameraUnavailable)
                        Padding(
                          padding: const EdgeInsets.only(top: Insets.sm),
                          child: Text(
                            "Your camera isn't available, so they can't see you.",
                            textAlign: TextAlign.center,
                            style: context.text.bodySmall?.copyWith(
                              color: Colors.white,
                              shadows: const [Shadow(blurRadius: 6)],
                            ),
                          ),
                        ),
                      const Spacer(),
                      if (connected)
                        Padding(
                          padding: const EdgeInsets.only(bottom: Insets.md),
                          child: TextButton.icon(
                            onPressed: _call.stopVideo,
                            icon: const Icon(Icons.phone_in_talk_outlined),
                            label: const Text('Switch to voice'),
                            style: TextButton.styleFrom(
                              foregroundColor: Colors.white,
                              backgroundColor: Colors.black38,
                            ),
                          ),
                        ),
                      _VideoActions(call: _call),
                      const SizedBox(height: Insets.xl),
                    ],
                  ),
                ),
              ),
              // Our own picture, in a corner, once theirs is the big one.
              if (inCall)
                _LocalPreview(
                  child: _call.cameraOn && !_call.cameraUnavailable
                      ? widget.videoPicture(context, feeds.local, mirror: front)
                      : const _CameraOffTile(),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Our own picture in a small window that can be dragged around the screen,
/// and that stays on screen.
class _LocalPreview extends StatefulWidget {
  final Widget child;

  const _LocalPreview({required this.child});

  @override
  State<_LocalPreview> createState() => _LocalPreviewState();
}

class _LocalPreviewState extends State<_LocalPreview> {
  static const double _width = 104;
  static const double _height = 148;

  /// Distance from the right and top edges, null until it is first dragged.
  Offset? _spot;

  @override
  Widget build(BuildContext context) {
    final size = MediaQuery.sizeOf(context);
    final padding = MediaQuery.paddingOf(context);
    final spot = _spot ?? Offset(Insets.lg, padding.top + 72);
    return Positioned(
      right: spot.dx,
      top: spot.dy,
      child: GestureDetector(
        onPanUpdate: (details) => setState(() {
          final next = Offset(
            spot.dx - details.delta.dx,
            spot.dy + details.delta.dy,
          );
          _spot = Offset(
            next.dx.clamp(0.0, size.width - _width),
            next.dy.clamp(padding.top, size.height - _height - padding.bottom),
          );
        }),
        child: Semantics(
          label: 'Your camera. Drag to move.',
          child: ClipRRect(
            borderRadius: BorderRadius.circular(Radii.lg),
            child: Container(
              width: _width,
              height: _height,
              decoration: BoxDecoration(
                border: Border.all(color: Colors.white54),
                borderRadius: BorderRadius.circular(Radii.lg),
              ),
              child: widget.child,
            ),
          ),
        ),
      ),
    );
  }
}

class _CameraOffTile extends StatelessWidget {
  const _CameraOffTile();

  @override
  Widget build(BuildContext context) => const ColoredBox(
    color: Color(0xFF1C2028),
    child: Center(
      child: Icon(Icons.videocam_off_rounded, color: Colors.white70, size: 32),
    ),
  );
}

/// Mute, camera, hang up, flip and the sound, in one row.
class _VideoActions extends StatelessWidget {
  final CallController call;

  const _VideoActions({required this.call});

  @override
  Widget build(BuildContext context) {
    final cameraOk = !call.cameraUnavailable;
    return Row(
      mainAxisAlignment: MainAxisAlignment.spaceEvenly,
      children: [
        _RoundButton(
          icon: call.muted ? Icons.mic_off_rounded : Icons.mic_none_rounded,
          label: call.muted ? 'Unmute' : 'Mute',
          selected: call.muted,
          size: 56,
          onPressed: call.toggleMute,
        ),
        _RoundButton(
          icon: call.cameraOn && cameraOk
              ? Icons.videocam_rounded
              : Icons.videocam_off_rounded,
          label: call.cameraOn && cameraOk ? 'Camera off' : 'Camera on',
          selected: !call.cameraOn || !cameraOk,
          size: 56,
          onPressed: cameraOk ? call.toggleCamera : () {},
        ),
        _RoundButton(
          icon: Icons.call_end_rounded,
          label: 'End call',
          background: _hangUpRed,
          size: 56,
          onPressed: call.hangUp,
        ),
        _RoundButton(
          icon: Icons.cameraswitch_rounded,
          label: 'Flip camera',
          size: 56,
          onPressed: call.cameraOn && cameraOk ? call.flipCamera : () {},
        ),
        _RoundButton(
          icon: call.hasHeadset
              ? _iconFor(call.output)
              : Icons.volume_up_rounded,
          label: call.hasHeadset
              ? _currentLabel(call)
              : (call.speaker ? 'Speaker on' : 'Speaker'),
          selected: call.hasHeadset
              ? call.output != AudioOutputKind.earpiece
              : call.speaker,
          size: 56,
          onPressed: call.hasHeadset
              ? () => _chooseOutput(context, call)
              : call.toggleSpeaker,
        ),
      ],
    );
  }
}

class _IncomingActions extends StatelessWidget {
  final CallController call;

  const _IncomingActions({required this.call});

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisAlignment: MainAxisAlignment.spaceEvenly,
      children: [
        _RoundButton(
          icon: Icons.call_end_rounded,
          label: 'Decline',
          background: _hangUpRed,
          onPressed: call.decline,
        ),
        _RoundButton(
          icon: Icons.call_rounded,
          label: 'Accept',
          background: const Color(0xFF2E9D5B),
          onPressed: call.accept,
        ),
      ],
    );
  }
}

class _InCallActions extends StatelessWidget {
  final CallController call;

  const _InCallActions({required this.call});

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisAlignment: MainAxisAlignment.spaceEvenly,
      children: [
        _RoundButton(
          icon: call.muted ? Icons.mic_off_rounded : Icons.mic_none_rounded,
          label: call.muted ? 'Unmute' : 'Mute',
          selected: call.muted,
          onPressed: call.toggleMute,
        ),
        _RoundButton(
          icon: Icons.call_end_rounded,
          label: 'End call',
          background: _hangUpRed,
          onPressed: call.hangUp,
        ),
        // Switches the call to video; the other person sees our camera, and
        // is free to turn theirs on or not.
        if (call.canSwitch)
          _RoundButton(
            icon: Icons.videocam_outlined,
            label: 'Video',
            onPressed: () async {
              final error = await call.startVideo();
              if (error != null && context.mounted) {
                showSnack(context, error, isError: true);
              }
            },
          ),
        if (call.hasHeadset)
          _RoundButton(
            icon: _iconFor(call.output),
            label: _currentLabel(call),
            selected: call.output != AudioOutputKind.earpiece,
            onPressed: () => _chooseOutput(context, call),
          )
        else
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

const _hangUpRed = Color(0xFFD64545);

IconData _iconFor(AudioOutputKind kind) => switch (kind) {
  AudioOutputKind.earpiece => Icons.phone_in_talk_outlined,
  AudioOutputKind.speaker => Icons.volume_up_rounded,
  AudioOutputKind.bluetooth => Icons.bluetooth_audio_rounded,
  AudioOutputKind.wired => Icons.headphones_rounded,
};

/// Where the sound is playing, as the button says it.
String _currentLabel(CallController call) {
  for (final o in call.outputs) {
    if (o.kind == call.output) return o.label;
  }
  return call.output.label;
}

/// Lets the person pick the phone, the speaker or a connected headset.
Future<void> _chooseOutput(BuildContext context, CallController call) async {
  unawaited(call.refreshOutputs());
  await showSheet<void>(
    context,
    title: 'Play call audio on',
    builder: (sheetContext) => ListenableBuilder(
      listenable: call,
      builder: (context, _) => Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          for (final o in call.outputs)
            ListTile(
              leading: Icon(_iconFor(o.kind)),
              title: Text(o.label),
              trailing: o.kind == call.output
                  ? const Icon(Icons.check_rounded)
                  : null,
              onTap: () {
                call.selectOutput(o.kind);
                Navigator.pop(sheetContext);
              },
            ),
          const SizedBox(height: Insets.md),
        ],
      ),
    ),
  );
}

class _RoundButton extends StatelessWidget {
  final IconData icon;
  final String label;
  final VoidCallback onPressed;
  final Color? background;
  final bool selected;
  final double size;

  const _RoundButton({
    required this.icon,
    required this.label,
    required this.onPressed,
    this.background,
    this.selected = false,
    this.size = 68,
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
                width: size,
                height: size,
                child: Icon(icon, color: iconColor, size: size * 0.44),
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
