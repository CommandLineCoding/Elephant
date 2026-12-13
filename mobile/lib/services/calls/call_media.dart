import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';

import 'bluetooth_access.dart';

/// Where the audio connection stands.
enum MediaState { connecting, connected, disconnected, failed }

/// How loud the call is right now, from 0 (silence) to 1: what we hear from
/// the other person and what our microphone picks up.
class AudioLevels {
  final double heard;
  final double sent;

  const AudioLevels(this.heard, this.sent);

  static const silent = AudioLevels(0, 0);
}

/// Where a call's sound can play.
enum AudioOutputKind {
  /// The phone's earpiece, held to the ear.
  earpiece('Phone'),

  /// The loudspeaker.
  speaker('Speaker'),

  /// Bluetooth earbuds or a headset.
  bluetooth('Bluetooth'),

  /// A headset on a cable.
  wired('Wired headset');

  final String label;
  const AudioOutputKind(this.label);

  bool get isHeadset => this == bluetooth || this == wired;
}

/// One place the call's sound can go, as the phone offers it right now.
class AudioOutput {
  final AudioOutputKind kind;

  /// What the phone calls it, such as the earbuds' name. May be empty.
  final String name;

  const AudioOutput(this.kind, this.name);

  /// What the person sees: the headset's own name if it has one.
  String get label => name.isNotEmpty && kind.isHeadset ? name : kind.label;
}

/// The outputs among [devices], from the ids and names WebRTC reports, once
/// each, the phone first and headsets after. Anything it doesn't know is left
/// out.
List<AudioOutput> audioOutputsFrom(
  Iterable<({String id, String name})> devices,
) {
  const byId = {
    'earpiece': AudioOutputKind.earpiece,
    'speaker': AudioOutputKind.speaker,
    'bluetooth': AudioOutputKind.bluetooth,
    'wired-headset': AudioOutputKind.wired,
  };
  final found = <AudioOutputKind, AudioOutput>{};
  for (final d in devices) {
    final kind = byId[d.id];
    if (kind != null) found.putIfAbsent(kind, () => AudioOutput(kind, d.name));
  }
  return [
    for (final kind in AudioOutputKind.values)
      if (found[kind] != null) found[kind]!,
  ];
}

/// The id WebRTC uses for [kind].
String audioOutputId(AudioOutputKind kind) => switch (kind) {
  AudioOutputKind.earpiece => 'earpiece',
  AudioOutputKind.speaker => 'speaker',
  AudioOutputKind.bluetooth => 'bluetooth',
  AudioOutputKind.wired => 'wired-headset',
};

/// Whether an SDP offer or answer (as JSON, or the SDP itself) includes video.
/// A video section with port 0 is one that was turned down.
bool sdpHasVideo(String description) {
  var sdp = description;
  try {
    final decoded = jsonDecode(description);
    if (decoded is Map && decoded['sdp'] is String) {
      sdp = decoded['sdp'] as String;
    }
  } catch (_) {
    // Not JSON: it may be the SDP itself.
  }
  return RegExp(r'^m=video [1-9]', multiLine: true).hasMatch(sdp);
}

/// The pictures of a video call, for the call screen to draw.
class VideoFeeds {
  /// What our camera sees.
  final RTCVideoRenderer local;

  /// What the other person's camera sends.
  final RTCVideoRenderer remote;

  const VideoFeeds(this.local, this.remote);
}

/// The audio and video side of a call. [CallController] drives it; tests use
/// a fake.
abstract class CallMedia {
  /// Opens the microphone, and the camera for a video call, and prepares a
  /// connection. Throws if the microphone can't be used (e.g. permission
  /// denied). If only the camera can't be opened, the call goes on without it
  /// and [hasCamera] is false.
  Future<void> open({
    required List<Map<String, dynamic>> iceServers,
    required void Function(String candidate) onCandidate,
    required void Function(MediaState state) onState,
    bool video = false,
  });

  /// Whether our camera is open and being sent.
  bool get hasCamera;

  /// Turns our camera's picture on or off. The call goes on either way.
  Future<void> setCamera(bool on);

  /// Switches between the front and the back camera.
  Future<void> flipCamera();

  /// Whether the front camera is the one in use.
  bool get frontCamera;

  /// The pictures to draw, for a video call; null for a voice call.
  VideoFeeds? get feeds;

  /// The SDP offer, as JSON.
  Future<String> createOffer();

  /// Takes the caller's offer and returns the SDP answer, as JSON.
  Future<String> answer(String offer);

  Future<void> acceptAnswer(String answer);

  /// Adds one of the other phone's ICE candidates, as JSON.
  Future<void> addCandidate(String candidate);

  void setMuted(bool muted);

  Future<void> setSpeaker(bool on);

  /// How loud the sound is now. Quiet (both 0) when it can't be read.
  Future<AudioLevels> levels();

  /// The places the sound can play now: the phone, the speaker, and any
  /// headset that is connected.
  Future<List<AudioOutput>> outputs();

  Future<void> selectOutput(AudioOutputKind kind);

  Future<void> close();
}

/// [CallMedia] on WebRTC. The other person's audio plays as soon as it
/// arrives; the microphone track is the only thing sent.
class WebRtcCallMedia implements CallMedia {
  RTCPeerConnection? _pc;
  MediaStream? _mic;
  VideoFeeds? _feeds;
  bool _wantsVideo = false;
  bool _front = true;

  /// A modest picture: it goes over mobile data, and a TURN relay carries
  /// about 1 GB an hour of video.
  static const _camera = {
    'facingMode': 'user',
    'width': {'ideal': 640},
    'height': {'ideal': 480},
    'frameRate': {'ideal': 24, 'max': 30},
  };

  static const _microphone = {
    'echoCancellation': true,
    'noiseSuppression': true,
    'autoGainControl': true,
  };

  @override
  bool get hasCamera => _mic?.getVideoTracks().isNotEmpty ?? false;

  @override
  bool get frontCamera => _front;

  @override
  VideoFeeds? get feeds => _feeds;

  @override
  Future<void> open({
    required List<Map<String, dynamic>> iceServers,
    required void Function(String candidate) onCandidate,
    required void Function(MediaState state) onState,
    bool video = false,
  }) async {
    _wantsVideo = video;
    // Before the microphone opens, so Android can offer the headset.
    await BluetoothAccess.instance.askIfUseful();
    _mic = await _openDevices(video);
    final pc = await createPeerConnection({
      'iceServers': iceServers,
      'sdpSemantics': 'unified-plan',
    });
    _pc = pc;
    for (final track in _mic!.getTracks()) {
      await pc.addTrack(track, _mic!);
    }
    if (video) await _openFeeds(pc);
    pc.onIceCandidate = (c) {
      if (c.candidate != null && c.candidate!.isNotEmpty) {
        onCandidate(jsonEncode(c.toMap()));
      }
    };
    pc.onConnectionState = (state) {
      switch (state) {
        case RTCPeerConnectionState.RTCPeerConnectionStateConnected:
          onState(MediaState.connected);
        case RTCPeerConnectionState.RTCPeerConnectionStateDisconnected:
          onState(MediaState.disconnected);
        case RTCPeerConnectionState.RTCPeerConnectionStateFailed:
          onState(MediaState.failed);
        case RTCPeerConnectionState.RTCPeerConnectionStateConnecting:
          onState(MediaState.connecting);
        default:
          break;
      }
    };
    // A voice call starts on the earpiece, like a phone call.
    await Helper.setSpeakerphoneOn(false);
  }

  /// The microphone, and the camera for a video call. A call whose camera
  /// can't be opened (no permission, or none) still goes ahead with voice.
  Future<MediaStream> _openDevices(bool video) async {
    final devices = navigator.mediaDevices;
    if (!video) {
      return devices.getUserMedia({'audio': _microphone, 'video': false});
    }
    try {
      return await devices.getUserMedia({
        'audio': _microphone,
        'video': _camera,
      });
    } catch (e) {
      debugPrint("Call camera unavailable: $e");
      return devices.getUserMedia({'audio': _microphone, 'video': false});
    }
  }

  /// Sets up what the screen draws: our own picture, and the other person's
  /// as soon as it arrives.
  Future<void> _openFeeds(RTCPeerConnection pc) async {
    final local = RTCVideoRenderer();
    final remote = RTCVideoRenderer();
    await local.initialize();
    await remote.initialize();
    local.srcObject = _mic;
    _feeds = VideoFeeds(local, remote);
    pc.onTrack = (event) {
      if (event.track.kind == 'video' && event.streams.isNotEmpty) {
        remote.srcObject = event.streams.first;
      }
    };
  }

  @override
  Future<void> setCamera(bool on) async {
    for (final track in _mic?.getVideoTracks() ?? const <MediaStreamTrack>[]) {
      track.enabled = on;
    }
  }

  @override
  Future<void> flipCamera() async {
    final tracks = _mic?.getVideoTracks() ?? const <MediaStreamTrack>[];
    if (tracks.isEmpty) return;
    await Helper.switchCamera(tracks.first);
    _front = !_front;
  }

  @override
  Future<String> createOffer() async {
    final offer = await _pc!.createOffer({
      'offerToReceiveAudio': true,
      'offerToReceiveVideo': _wantsVideo,
    });
    await _pc!.setLocalDescription(offer);
    return jsonEncode(offer.toMap());
  }

  @override
  Future<String> answer(String offer) async {
    final o = jsonDecode(offer) as Map<String, dynamic>;
    await _pc!.setRemoteDescription(RTCSessionDescription(o['sdp'], o['type']));
    final answer = await _pc!.createAnswer();
    await _pc!.setLocalDescription(answer);
    return jsonEncode(answer.toMap());
  }

  @override
  Future<void> acceptAnswer(String answer) async {
    final a = jsonDecode(answer) as Map<String, dynamic>;
    await _pc!.setRemoteDescription(RTCSessionDescription(a['sdp'], a['type']));
  }

  @override
  Future<void> addCandidate(String candidate) async {
    final c = jsonDecode(candidate) as Map<String, dynamic>;
    await _pc?.addCandidate(
      RTCIceCandidate(c['candidate'], c['sdpMid'], c['sdpMLineIndex']),
    );
  }

  @override
  void setMuted(bool muted) {
    for (final track in _mic?.getAudioTracks() ?? const <MediaStreamTrack>[]) {
      track.enabled = !muted;
    }
  }

  @override
  Future<void> setSpeaker(bool on) => Helper.setSpeakerphoneOn(on);

  @override
  Future<AudioLevels> levels() async {
    final pc = _pc;
    if (pc == null) return AudioLevels.silent;
    try {
      var heard = 0.0;
      var sent = 0.0;
      for (final report in await pc.getStats()) {
        final values = report.values;
        if ((values['kind'] ?? values['mediaType']) != 'audio') continue;
        final level = values['audioLevel'];
        if (level is! num) continue;
        if (report.type == 'inbound-rtp') {
          heard = level.toDouble() > heard ? level.toDouble() : heard;
        } else if (report.type == 'media-source') {
          sent = level.toDouble() > sent ? level.toDouble() : sent;
        }
      }
      return AudioLevels(heard, sent);
    } catch (e) {
      debugPrint("Couldn't read the call's sound level: $e");
      return AudioLevels.silent;
    }
  }

  @override
  Future<List<AudioOutput>> outputs() async => audioOutputsFrom([
    for (final d in await Helper.audiooutputs) (id: d.deviceId, name: d.label),
  ]);

  @override
  Future<void> selectOutput(AudioOutputKind kind) =>
      Helper.selectAudioOutput(audioOutputId(kind));

  @override
  Future<void> close() async {
    try {
      for (final track in _mic?.getTracks() ?? const <MediaStreamTrack>[]) {
        await track.stop();
      }
      await _mic?.dispose();
      await _pc?.close();
      await _pc?.dispose();
      final feeds = _feeds;
      if (feeds != null) {
        feeds.local.srcObject = null;
        feeds.remote.srcObject = null;
        await feeds.local.dispose();
        await feeds.remote.dispose();
      }
    } catch (e) {
      debugPrint('Call media close: $e');
    }
    _mic = null;
    _pc = null;
    _feeds = null;
  }
}
