import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:uuid/uuid.dart';

import '../../services/calls/call_log.dart';
import '../../services/calls/call_media.dart';
import '../../services/calls/call_sounds.dart';
import '../../services/push/call_notifications.dart';
import 'group_call_controller.dart';

/// Where a call is, from this phone's side.
enum CallPhase {
  idle,

  /// Calling out; the other phone isn't ringing yet.
  calling,

  /// Calling out, and the other phone is ringing.
  ringing,

  /// Someone is calling us.
  incoming,

  /// Answered; the audio is connecting.
  connecting,

  connected,

  /// The call just ended. Shown briefly, then back to [idle].
  ended,
}

/// An offer sealed for the devices that should ring: one `content` for a person
/// with one device, or an entry in `copies` for each of their devices.
class OfferSeal {
  final String? content;
  final List<Map<String, Object>>? copies;

  const OfferSeal.single(String this.content) : copies = null;
  const OfferSeal.copies(List<Map<String, Object>> this.copies)
    : content = null;
}

/// One-to-one voice calls (see "Calls" in docs/API_CONTRACTS.md).
///
/// The server relays the call setup; the SDP and ICE candidates are
/// encrypted with the Signal session so the server can't read them or swap
/// the keys that protect the audio. Everything the controller talks to is
/// passed in, so tests can run it without WebRTC, a server or Signal.
class CallController extends ChangeNotifier {
  /// The app's controller, used to route WebSocket events and to keep the
  /// connection open during a call.
  static CallController? instance;

  final CallMedia Function() createMedia;
  final CallSounds sounds;
  final CallLog log;

  /// Sends a WebSocket event. Returns false when it couldn't be sent.
  final bool Function(Map<String, dynamic> event) send;

  /// Encrypts text for one of a contact's devices (the first one they have,
  /// if none is named), and decrypts what one of their devices sent (null if it
  /// can't be read). A call is between two devices, and each has a session of
  /// its own.
  final Future<String> Function(String peerId, String text, {int? device})
  encrypt;
  final Future<String?> Function(String peerId, String content, {int device})
  decrypt;

  /// Seals the offer for every device of the contact. Without it, the offer is
  /// sealed once, for their first device.
  final Future<OfferSeal> Function(String peerId, String text)? sealOffer;

  /// The servers for a call, or null if the server doesn't support calls.
  final Future<List<Map<String, dynamic>>?> Function() iceServers;

  /// A contact's display name, for an incoming call.
  final Future<String> Function(String userId) nameOf;

  /// Called when a call comes in, to show the call screen.
  VoidCallback? onIncoming;

  /// How long an answered call may take to connect, and how long a dropped
  /// connection may take to recover, before the call ends.
  final Duration connectTimeout;
  final Duration reconnectTimeout;

  /// How long the "call ended" state is shown.
  final Duration endedFor;

  CallController({
    required this.createMedia,
    required this.sounds,
    required this.log,
    required this.send,
    required this.encrypt,
    required this.decrypt,
    this.sealOffer,
    required this.iceServers,
    required this.nameOf,
    this.onIncoming,
    this.connectTimeout = const Duration(seconds: 30),
    this.reconnectTimeout = const Duration(seconds: 15),
    this.endedFor = const Duration(seconds: 2),
  });

  CallPhase phase = CallPhase.idle;
  String? callId;
  String? peerId;
  String peerName = '';
  bool outgoing = false;
  bool muted = false;
  bool speaker = false;

  /// Whether this is a video call. Known to the callee from the offer, which
  /// only they can read: the server can't tell a video call from a voice one.
  bool video = false;

  /// Whether our camera's picture is being sent.
  bool cameraOn = true;

  /// Set when a video call started without our camera (no permission, or no
  /// camera): the call goes on, and the screen says so.
  bool cameraUnavailable = false;

  /// What the screen draws for a video call.
  VideoFeeds? get feeds => _media?.feeds;

  /// Whether the front camera is the one in use.
  bool get frontCamera => _media?.frontCamera ?? true;

  /// Where the call's sound can play right now (phone, speaker, headset) and
  /// where it is playing.
  List<AudioOutput> outputs = const [];
  AudioOutputKind output = AudioOutputKind.earpiece;

  /// Whether a headset is connected, so the call screen offers a choice
  /// rather than just the speaker.
  bool get hasHeadset => outputs.any((o) => o.kind.isHeadset);
  DateTime? startedAt;
  DateTime? connectedAt;

  /// Why the call ended, e.g. "No answer". Set in [CallPhase.ended].
  String? endedText;

  CallMedia? _media;
  String? _offer;
  bool _remoteReady = false;
  bool _signalOpen = false;

  /// The other person's device this call is with: the caller's device that
  /// placed it, or the callee's that answered. Null until it is known.
  int? _peerDevice;
  final List<String> _remoteCandidates = [];
  final List<String> _localCandidates = [];
  Timer? _connectTimer;
  Timer? _reconnectTimer;
  Timer? _endedTimer;

  /// True while a call is ringing, connecting or connected.
  bool get isActive => phase != CallPhase.idle && phase != CallPhase.ended;

  Duration get elapsed => connectedAt == null
      ? Duration.zero
      : DateTime.now().difference(connectedAt!);

  // --- Starting and answering ---

  /// Calls [userId], with video if [video]. Returns a message to show if the
  /// call couldn't start.
  Future<String?> call(String userId, String name, {bool video = false}) async {
    if (isActive || (GroupCallController.instance?.isActive ?? false)) {
      return "You're already in a call";
    }

    _reset();
    this.video = video;
    final id = const Uuid().v4();
    callId = id;
    peerId = userId.toLowerCase();
    peerName = name;
    outgoing = true;
    startedAt = DateTime.now();
    phase = CallPhase.calling;
    notifyListeners();

    final List<Map<String, dynamic>>? servers;
    try {
      servers = await iceServers();
    } catch (e) {
      debugPrint("Couldn't get call servers: $e");
      return _abort(id, "Couldn't reach the server");
    }
    if (!_isCurrent(id)) return null;
    if (servers == null) {
      return _abort(id, "This server doesn't support calls yet");
    }

    final media = createMedia();
    _media = media;
    try {
      await media.open(
        iceServers: servers,
        onCandidate: (c) => _onLocalCandidate(id, c),
        onState: (s) => _onMediaState(id, s),
        video: video,
      );
      if (!_isCurrent(id)) return _discard(media);
      cameraUnavailable = video && !media.hasCamera;
      if (cameraUnavailable) cameraOn = false;
      await _refreshOutputs(id, useHeadset: true);
      final offer = await media.createOffer();
      if (!_isCurrent(id)) return _discard(media);
      final seal =
          await (sealOffer ??
              (peer, text) async =>
                  OfferSeal.single(await encrypt(peer, text)))(peerId!, offer);
      if (!_isCurrent(id)) return _discard(media);
      final sent = send({
        'type': 'call_offer',
        'call_id': id,
        'receiver_id': peerId,
        if (seal.copies != null)
          'copies': seal.copies
        else
          'content': seal.content,
      });
      if (!sent) return _abort(id, "You're offline");
      // With an offer for several devices, we don't yet know which will
      // answer, so the candidates wait for the answer.
      _signalOpen = seal.copies == null;
    } catch (e) {
      debugPrint('Call setup failed: $e');
      return _abort(id, _setupError(e));
    }

    if (_signalOpen) _flushLocalCandidates(id);
    unawaited(sounds.inCall(true, name: peerName));
    return null;
  }

  /// Answers the incoming call.
  Future<void> accept() async {
    final id = callId;
    final offer = _offer;
    if (phase != CallPhase.incoming || id == null || offer == null) return;

    phase = CallPhase.connecting;
    unawaited(sounds.stop());
    notifyListeners();

    try {
      final servers = await iceServers() ?? const [];
      if (!_isCurrent(id)) return;
      final media = createMedia();
      _media = media;
      await media.open(
        iceServers: servers,
        onCandidate: (c) => _onLocalCandidate(id, c),
        onState: (s) => _onMediaState(id, s),
        video: video,
      );
      if (!_isCurrent(id)) return _discard(media);
      cameraUnavailable = video && !media.hasCamera;
      if (cameraUnavailable) cameraOn = false;
      await _refreshOutputs(id, useHeadset: true);
      final answer = await media.answer(offer);
      if (!_isCurrent(id)) return _discard(media);
      _remoteReady = true;
      await _flushRemoteCandidates();
      final content = await encrypt(peerId!, answer, device: _peerDevice);
      if (!_isCurrent(id)) return;
      send({'type': 'call_answer', 'call_id': id, 'content': content});
    } catch (e) {
      debugPrint('Answering failed: $e');
      if (_isCurrent(id)) {
        _finish(_setupError(e), CallOutcome.failed, hangup: 'ended');
      }
      return;
    }

    _signalOpen = true;
    _flushLocalCandidates(id);
    unawaited(sounds.inCall(true, name: peerName));
    _startConnectTimer(id);
  }

  /// Declines the incoming call.
  void decline() {
    if (phase != CallPhase.incoming) return;
    _finish('Declined', CallOutcome.declined, hangup: 'declined');
  }

  /// Ends the call, or cancels it if it hasn't been answered.
  void hangUp() {
    switch (phase) {
      case CallPhase.idle:
      case CallPhase.ended:
        return;
      case CallPhase.incoming:
        decline();
      case CallPhase.calling:
      case CallPhase.ringing:
        _finish('Cancelled', CallOutcome.cancelled, hangup: 'ended');
      case CallPhase.connecting:
      case CallPhase.connected:
        _finish('Call ended', _answeredOrFailed(), hangup: 'ended');
    }
  }

  void toggleMute() {
    muted = !muted;
    _media?.setMuted(muted);
    notifyListeners();
  }

  Future<void> toggleSpeaker() async {
    speaker = !speaker;
    output = speaker ? AudioOutputKind.speaker : AudioOutputKind.earpiece;
    notifyListeners();
    await _media?.setSpeaker(speaker);
  }

  /// Whether a change to the call, which the other person hasn't answered, is
  /// in flight. See [startVideo].
  bool _changing = false;

  /// Whether the call is connected, so it can be switched between voice and
  /// video.
  bool get canSwitch => phase == CallPhase.connected && _media != null;

  /// Switches a voice call to video, or turns our camera on when only the other
  /// person's is. The other person is told with an update to the call, sealed
  /// like the offer. Returns a message to show if it couldn't.
  Future<String?> startVideo() async {
    final id = callId;
    final media = _media;
    if (!canSwitch || id == null || media == null) return null;
    if (video && media.hasCamera) return null;
    _changing = true;
    String? offer;
    try {
      offer = await media.startVideo();
    } catch (e) {
      debugPrint("Couldn't switch the call to video: $e");
    }
    if (!_isCurrent(id)) return null;
    if (offer == null) {
      _changing = false;
      return "Couldn't turn on your camera";
    }
    video = true;
    cameraOn = true;
    cameraUnavailable = false;
    notifyListeners();
    await _putVideoOnTheSpeaker();
    await _sendUpdate(id, offer);
    return null;
  }

  /// Switches a video call back to voice: our camera goes off and so does the
  /// video both ways.
  Future<void> stopVideo() async {
    final id = callId;
    final media = _media;
    if (!canSwitch || !video || id == null || media == null) return;
    _changing = true;
    final String offer;
    try {
      offer = await media.stopVideo();
    } catch (e) {
      debugPrint("Couldn't switch the call to voice: $e");
      _changing = false;
      return;
    }
    if (!_isCurrent(id)) return;
    video = false;
    cameraOn = true;
    cameraUnavailable = false;
    notifyListeners();
    await _sendUpdate(id, offer);
  }

  Future<void> _sendUpdate(String id, String description) async {
    try {
      final content = await encrypt(peerId!, description, device: _peerDevice);
      if (!_isCurrent(id)) return;
      if (!send({'type': 'call_update', 'call_id': id, 'content': content})) {
        debugPrint("Couldn't send the change to the call");
        _changing = false;
      }
    } catch (e) {
      debugPrint("Couldn't send the change to the call: $e");
      _changing = false;
    }
  }

  /// A video call is held in front of you, not at your ear: unless a headset
  /// is in use, play it on the speaker.
  Future<void> _putVideoOnTheSpeaker() async {
    if (output != AudioOutputKind.earpiece) return;
    output = AudioOutputKind.speaker;
    speaker = true;
    notifyListeners();
    await _media?.selectOutput(AudioOutputKind.speaker);
  }

  /// The other person changed the call: switched it to video, or back to
  /// voice, as an offer; or answered a change of ours.
  Future<void> _onUpdate(String id, Map<String, dynamic> data) async {
    if (!_isCurrent(id) || phase != CallPhase.connected) return;
    final media = _media;
    final text = await decrypt(
      peerId!,
      data['content']?.toString() ?? '',
      device: _peerDevice ?? 1,
    );
    if (text == null || media == null || !_isCurrent(id)) return;
    final String? type;
    try {
      type = (jsonDecode(text) as Map<String, dynamic>)['type']?.toString();
    } catch (_) {
      return;
    }
    debugPrint(
      'Call update: $type, video in it=${sdpVideoActive(text)}, '
      'changing=$_changing, outgoing=$outgoing, '
      'sections=${sdpDirections(text)}',
    );
    if (type == 'answer') {
      if (!_changing) return;
      _changing = false;
      try {
        await media.acceptAnswer(text);
      } catch (e) {
        debugPrint("Couldn't use the answer to our change: $e");
      }
      return;
    }
    if (type != 'offer') return;
    // Both of us changed the call at once: the caller's change stands and the
    // callee gives theirs up, so one of the two is answered.
    if (_changing && outgoing) return;
    _changing = false;

    final nowVideo = sdpVideoActive(text);
    final String answer;
    try {
      answer = await media.answer(text);
    } catch (e) {
      debugPrint("Couldn't take the other person's change to the call: $e");
      return;
    }
    if (!_isCurrent(id)) return;
    final wasVideo = video;
    video = nowVideo;
    if (nowVideo && !wasVideo) {
      // Their picture arrives; ours stays off until we turn it on.
      cameraOn = false;
      cameraUnavailable = false;
    }
    if (!nowVideo) {
      cameraOn = true;
      cameraUnavailable = false;
    }
    notifyListeners();
    if (nowVideo && !wasVideo) await _putVideoOnTheSpeaker();
    await _sendUpdate(id, answer);
  }

  /// Turns our camera's picture on or off. The call goes on either way. When
  /// video is on but our camera isn't being sent (the other person switched
  /// the call, or it couldn't be opened at first), this tries to turn it on.
  Future<void> toggleCamera() async {
    if (video && !(_media?.hasCamera ?? true)) {
      await startVideo();
      return;
    }
    if (!video || cameraUnavailable) return;
    cameraOn = !cameraOn;
    notifyListeners();
    await _media?.setCamera(cameraOn);
  }

  /// Switches between the front and the back camera.
  Future<void> flipCamera() async {
    if (!video || !cameraOn || cameraUnavailable) return;
    await _media?.flipCamera();
    notifyListeners();
  }

  /// Plays the call on [kind]: the phone, the speaker or a headset.
  Future<void> selectOutput(AudioOutputKind kind) async {
    output = kind;
    speaker = kind == AudioOutputKind.speaker;
    notifyListeners();
    await _media?.selectOutput(kind);
  }

  /// Looks again at what is connected, e.g. when the person opens the choice.
  Future<void> refreshOutputs() async {
    final id = callId;
    if (id != null) await _refreshOutputs(id);
  }

  /// Reads the outputs the phone offers. With [useHeadset] a connected
  /// headset is used, as on an ordinary phone call. If the headset that was
  /// playing has gone, the call goes back to the phone.
  Future<void> _refreshOutputs(String id, {bool useHeadset = false}) async {
    final media = _media;
    if (media == null) return;
    try {
      final found = await media.outputs();
      if (!_isCurrent(id)) return;
      outputs = found;
      if (found.isEmpty) {
        notifyListeners();
        return;
      }
      final headset = found.where((o) => o.kind.isHeadset).firstOrNull;
      if (useHeadset && headset != null) {
        output = headset.kind;
        speaker = false;
        await media.selectOutput(headset.kind);
      } else if (useHeadset &&
          video &&
          found.any((o) => o.kind == AudioOutputKind.speaker)) {
        // A video call is held in front of you, not at your ear: the speaker.
        output = AudioOutputKind.speaker;
        speaker = true;
        await media.selectOutput(AudioOutputKind.speaker);
      } else if (!found.any((o) => o.kind == output)) {
        output = AudioOutputKind.earpiece;
        speaker = false;
        await media.selectOutput(AudioOutputKind.earpiece);
      }
      notifyListeners();
    } catch (e) {
      debugPrint("Couldn't read the call's audio outputs: $e");
    }
  }

  // --- Events from the server ---

  /// Handles a `call_*` WebSocket event.
  Future<void> handleEvent(Map<String, dynamic> data) async {
    final id = data['call_id']?.toString();
    if (id == null || id.isEmpty) return;

    switch (data['type']) {
      case 'call_offer':
        await _onOffer(id, data);
      case 'call_ring':
        if (_isCurrent(id) && phase == CallPhase.calling) {
          phase = CallPhase.ringing;
          unawaited(sounds.ringback());
          notifyListeners();
        }
      case 'call_answer':
        await _onAnswer(id, data);
      case 'call_update':
        await _onUpdate(id, data);
      case 'call_ice':
        await _onRemoteCandidate(id, data);
      case 'call_busy':
        if (_isCurrent(id) && outgoing) _finish('Busy', CallOutcome.busy);
      case 'call_hangup':
        if (_isCurrent(id)) _onRemoteHangup(data['reason']?.toString());
      case 'call_missed':
        await _onMissed(id, data);
    }
  }

  /// A call that rang out, or was given up, while this app wasn't connected.
  Future<void> _onMissed(String id, Map<String, dynamic> data) async {
    final from = data['sender_id']?.toString().toLowerCase();
    if (from == null || from.isEmpty) return;
    final at = DateTime.tryParse(data['at']?.toString() ?? '')?.toLocal();
    await log.add(
      CallLogEntry(
        id: id,
        chatId: from,
        outgoing: false,
        outcome: CallOutcome.missed,
        startedAt: at ?? DateTime.now(),
      ),
    );
  }

  Future<void> _onOffer(String id, Map<String, dynamic> data) async {
    final from = data['sender_id']?.toString().toLowerCase();
    if (from == null || from.isEmpty || isActive) return;

    final callerDevice = _deviceOf(data);
    final offer = await decrypt(
      from,
      data['content']?.toString() ?? '',
      device: callerDevice,
    );
    if (offer == null) {
      // We can't read it, so we can't answer. Let the caller know at once.
      send({'type': 'call_hangup', 'call_id': id, 'reason': 'ended'});
      await log.add(
        CallLogEntry(
          id: id,
          chatId: from,
          outgoing: false,
          outcome: CallOutcome.failed,
          startedAt: DateTime.now(),
        ),
      );
      return;
    }
    if (isActive) return;

    _reset();
    callId = id;
    peerId = from;
    _peerDevice = callerDevice;
    outgoing = false;
    video = sdpHasVideo(offer);
    startedAt = DateTime.now();
    _offer = offer;
    peerName = '';
    phase = CallPhase.incoming;
    notifyListeners();

    // "Answer" was tapped on this call's notification, which started the app:
    // there is nothing to ring for, so answer as soon as the screen is up.
    final answerNow = AnswerRequest.instance.take(id);

    send({'type': 'call_ring', 'call_id': id});
    if (!answerNow) unawaited(sounds.ring());
    onIncoming?.call();
    if (answerNow) unawaited(accept());

    // Ring straight away; the name follows when it's known.
    final name = await nameOf(
      from,
    ).timeout(const Duration(seconds: 3), onTimeout: () => 'Someone');
    if (_isCurrent(id)) {
      peerName = name;
      notifyListeners();
    }
  }

  Future<void> _onAnswer(String id, Map<String, dynamic> data) async {
    if (!_isCurrent(id) || !outgoing) return;
    if (phase != CallPhase.calling && phase != CallPhase.ringing) return;

    // The first of the callee's devices to answer takes the call: from here it
    // is with that device.
    final answeringDevice = _deviceOf(data);
    final answer = await decrypt(
      peerId!,
      data['content']?.toString() ?? '',
      device: answeringDevice,
    );
    if (!_isCurrent(id)) return;
    if (answer == null) {
      _finish("Couldn't connect", CallOutcome.failed, hangup: 'ended');
      return;
    }
    phase = CallPhase.connecting;
    unawaited(sounds.stop());
    notifyListeners();
    try {
      await _media?.acceptAnswer(answer);
      _peerDevice = answeringDevice;
      // Candidates held back until we knew which device to seal them for.
      _signalOpen = true;
      _flushLocalCandidates(id);
      _remoteReady = true;
      await _flushRemoteCandidates();
    } catch (e) {
      debugPrint('Applying the answer failed: $e');
      if (_isCurrent(id)) {
        _finish("Couldn't connect", CallOutcome.failed, hangup: 'ended');
      }
      return;
    }
    _startConnectTimer(id);
  }

  Future<void> _onRemoteCandidate(String id, Map<String, dynamic> data) async {
    if (!_isCurrent(id)) return;
    final candidate = await decrypt(
      peerId!,
      data['content']?.toString() ?? '',
      device: _peerDevice ?? 1,
    );
    if (candidate == null || !_isCurrent(id)) return;
    if (!_remoteReady) {
      // Candidates can arrive before the offer is answered or the answer is
      // applied. They're added once the other side's description is set.
      _remoteCandidates.add(candidate);
      return;
    }
    try {
      await _media?.addCandidate(candidate);
    } catch (e) {
      debugPrint('Adding a candidate failed: $e');
    }
  }

  /// The number of the other person's device an event came from. Servers that
  /// don't know about devices leave it out: their first device.
  static int _deviceOf(Map<String, dynamic> data) {
    final n = data['sender_device'];
    return n is num && n >= 1 && n <= 255 ? n.toInt() : 1;
  }

  void _onRemoteHangup(String? reason) {
    // One of our other devices took the call, or turned it down: this one
    // stops ringing, and it is not a missed call.
    if (!outgoing &&
        (phase == CallPhase.incoming || phase == CallPhase.connecting) &&
        (reason == 'answered_elsewhere' || reason == 'declined_elsewhere')) {
      _finish(
        reason == 'answered_elsewhere'
            ? 'Answered on another device'
            : 'Declined on another device',
        CallOutcome.missed,
        log: false,
      );
      return;
    }
    switch (phase) {
      case CallPhase.incoming:
        _finish('Missed call', CallOutcome.missed);
      case CallPhase.calling:
      case CallPhase.ringing:
        switch (reason) {
          case 'declined':
            _finish('Declined', CallOutcome.declined);
          case 'timeout':
            _finish('No answer', CallOutcome.noAnswer);
          case 'unavailable':
            _finish('Unavailable', CallOutcome.unavailable);
          default:
            _finish('Call ended', CallOutcome.noAnswer);
        }
      case CallPhase.connecting:
      case CallPhase.connected:
        _finish(
          reason == 'disconnected' ? 'Connection lost' : 'Call ended',
          _answeredOrFailed(),
        );
      case CallPhase.idle:
      case CallPhase.ended:
        break;
    }
  }

  // --- Media ---

  void _onLocalCandidate(String id, String candidate) {
    if (!_isCurrent(id)) return;
    _localCandidates.add(candidate);
    // The server only relays candidates for a call it knows about, so they
    // wait until the offer (or answer) has gone.
    if (_signalOpen) _flushLocalCandidates(id);
  }

  void _flushLocalCandidates(String id) {
    final pending = List.of(_localCandidates);
    _localCandidates.clear();
    for (final c in pending) {
      encrypt(peerId!, c, device: _peerDevice).then((content) {
        if (_isCurrent(id)) {
          send({'type': 'call_ice', 'call_id': id, 'content': content});
        }
      });
    }
  }

  Future<void> _flushRemoteCandidates() async {
    final pending = List.of(_remoteCandidates);
    _remoteCandidates.clear();
    for (final c in pending) {
      try {
        await _media?.addCandidate(c);
      } catch (e) {
        debugPrint('Adding a candidate failed: $e');
      }
    }
  }

  void _onMediaState(String id, MediaState state) {
    if (!_isCurrent(id)) return;
    switch (state) {
      case MediaState.connected:
        _reconnectTimer?.cancel();
        _connectTimer?.cancel();
        if (phase != CallPhase.connected) {
          phase = CallPhase.connected;
          connectedAt ??= DateTime.now();
          unawaited(sounds.stop());
          unawaited(_refreshOutputs(id));
          notifyListeners();
        }
      case MediaState.disconnected:
        // Often recovers on its own, e.g. when switching networks.
        _reconnectTimer?.cancel();
        _reconnectTimer = Timer(reconnectTimeout, () {
          if (_isCurrent(id) && isActive) {
            _finish('Connection lost', _answeredOrFailed(), hangup: 'ended');
          }
        });
      case MediaState.failed:
        if (phase == CallPhase.connecting || phase == CallPhase.connected) {
          _finish(
            connectedAt == null ? "Couldn't connect" : 'Connection lost',
            _answeredOrFailed(),
            hangup: 'ended',
          );
        }
      case MediaState.connecting:
        break;
    }
  }

  void _startConnectTimer(String id) {
    _connectTimer?.cancel();
    _connectTimer = Timer(connectTimeout, () {
      if (_isCurrent(id) && phase == CallPhase.connecting) {
        _finish("Couldn't connect", CallOutcome.failed, hangup: 'ended');
      }
    });
  }

  // --- Ending ---

  CallOutcome _answeredOrFailed() =>
      connectedAt == null ? CallOutcome.failed : CallOutcome.answered;

  /// Ends the call: tells the other side if [hangup] is set, stops the audio,
  /// records it in the chat, and shows [text] briefly.
  void _finish(
    String text,
    CallOutcome outcome, {
    String? hangup,
    bool log = true,
  }) {
    final id = callId;
    final peer = peerId;
    if (id == null || peer == null || !isActive) return;

    if (hangup != null) {
      send({'type': 'call_hangup', 'call_id': id, 'reason': hangup});
    }
    final duration = connectedAt == null
        ? Duration.zero
        : DateTime.now().difference(connectedAt!);
    _stop();

    if (log) {
      unawaited(
        this.log.add(
          CallLogEntry(
            id: id,
            chatId: peer,
            outgoing: outgoing,
            outcome: outcome,
            startedAt: startedAt ?? DateTime.now(),
            duration: duration,
            video: video,
          ),
        ),
      );
    }

    phase = CallPhase.ended;
    endedText = text;
    notifyListeners();
    _endedTimer = Timer(endedFor, () {
      if (phase == CallPhase.ended && callId == id) {
        phase = CallPhase.idle;
        notifyListeners();
      }
    });
  }

  /// Ends a call that never reached the server. Nothing is logged.
  String _abort(String id, String message) {
    if (_isCurrent(id)) {
      _stop();
      phase = CallPhase.idle;
      notifyListeners();
    }
    return message;
  }

  /// Closes media opened for a call that ended while it was being set up.
  Null _discard(CallMedia media) {
    if (!identical(media, _media)) unawaited(media.close());
    return null;
  }

  void _stop() {
    _connectTimer?.cancel();
    _reconnectTimer?.cancel();
    unawaited(sounds.stop());
    unawaited(sounds.inCall(false));
    final media = _media;
    _media = null;
    unawaited(media?.close());
  }

  void _reset() {
    _endedTimer?.cancel();
    _offer = null;
    _remoteReady = false;
    _signalOpen = false;
    _peerDevice = null;
    _changing = false;
    _remoteCandidates.clear();
    _localCandidates.clear();
    muted = false;
    speaker = false;
    video = false;
    cameraOn = true;
    cameraUnavailable = false;
    outputs = const [];
    output = AudioOutputKind.earpiece;
    connectedAt = null;
    endedText = null;
  }

  /// Whether [id] is the call in progress. An async step that finds it isn't
  /// (the call ended, or another began) stops.
  bool _isCurrent(String id) => callId == id && isActive;

  String _setupError(Object e) {
    final text = e.toString().toLowerCase();
    if (text.contains('permission') || text.contains('notallowed')) {
      return 'Elephant needs the microphone for calls. Allow it in Settings.';
    }
    return "Couldn't start the call";
  }

  @override
  void dispose() {
    _endedTimer?.cancel();
    _stop();
    super.dispose();
  }
}
