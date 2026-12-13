import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:uuid/uuid.dart';

import '../../services/calls/call_log.dart';
import '../../services/calls/call_media.dart';
import '../../services/calls/call_sounds.dart';

/// Where a group call stands for this phone.
enum GroupCallPhase {
  idle,

  /// A call in one of our groups is ringing; we haven't joined.
  incoming,

  /// We asked to start or join, and are waiting to hear who is there.
  joining,

  /// We're in the call.
  inCall,

  /// The call is over. Shown briefly.
  ended,
}

/// How the connection to one other person in a group call is going.
enum PeerLink { connecting, connected, failed }

/// Someone else in a group call.
class GroupCallPeer {
  final String id;
  String name;
  PeerLink link = PeerLink.connecting;

  /// Whether they are talking now.
  bool speaking = false;

  GroupCallPeer(this.id, this.name);
}

/// A group voice call: up to four people, each phone connected to each of the
/// others, so the audio never goes through the server. The server only relays
/// the setup and says who is in the call. Every offer, answer and ICE
/// candidate is encrypted with the Signal session between the two phones, as
/// in a one-to-one call. See docs/API_CONTRACTS.md, *Group calls*.
///
/// Whoever joins sends an offer to each person already there, and the others
/// answer, so two people never offer to each other at once.
class GroupCallController extends ChangeNotifier {
  /// The app's controller, used to route WebSocket events.
  static GroupCallController? instance;

  final CallMedia Function() createMedia;
  final CallSounds sounds;
  final bool Function(Map<String, dynamic> event) send;
  final Future<String> Function(String peerId, String text) encrypt;
  final Future<String?> Function(String peerId, String content) decrypt;
  final Future<List<Map<String, dynamic>>?> Function() iceServers;
  final Future<String> Function(String userId) nameOf;

  /// Our own user ID.
  final String Function() myId;

  /// Called when a call comes in, to show the call screen.
  VoidCallback? onIncoming;

  /// Whether a one-to-one call is going, which makes us busy.
  final bool Function() inOtherCall;

  final Duration connectTimeout;
  final Duration endedFor;

  /// How often the loudness is read, to show who is speaking.
  final Duration levelEvery;

  /// Where the calls are kept for the chat and the list of calls.
  final CallLog log;

  GroupCallController({
    required this.createMedia,
    required this.sounds,
    required this.send,
    required this.encrypt,
    required this.decrypt,
    required this.iceServers,
    required this.nameOf,
    required this.myId,
    this.inOtherCall = _never,
    this.onIncoming,
    this.connectTimeout = const Duration(seconds: 30),
    this.endedFor = const Duration(seconds: 2),
    this.levelEvery = const Duration(milliseconds: 400),
    CallLog? log,
  }) : log = log ?? CallLog.instance;

  static bool _never() => false;

  GroupCallPhase phase = GroupCallPhase.idle;
  String? callId;
  String? groupId;
  String groupName = '';

  /// Who started the call we are rung for.
  String? starterId;
  String starterName = '';
  bool muted = false;

  /// Whether the sound plays on the loudspeaker. A group call starts there,
  /// unless a headset is connected: the phone isn't held to the ear.
  bool speaker = true;
  DateTime? connectedAt;

  /// Why the call ended, e.g. "The call is full". Set in [GroupCallPhase.ended].
  String? endedText;

  /// The people we are in the call with, in the order they joined.
  final Map<String, GroupCallPeer> peers = {};

  /// The calls going in our groups, by group, so a chat can offer to join one.
  final Map<String, String> activeCalls = {};

  final Map<String, CallMedia> _media = {};
  final Map<String, bool> _remoteReady = {};
  final Map<String, List<String>> _pendingIce = {};
  final Map<String, Timer> _timers = {};
  final Set<String> _declined = {};
  List<Map<String, dynamic>> _servers = const [];

  // What the call history needs to know about the call we are in or rung for.
  bool _outgoing = false;
  bool _sawOthers = false;
  bool _recorded = false;
  DateTime? _startedAt;
  Timer? _endedTimer;

  bool get isActive =>
      phase == GroupCallPhase.joining || phase == GroupCallPhase.inCall;

  /// Whether the screen should be up: ringing, in a call, or just ended.
  bool get isShowing => phase != GroupCallPhase.idle;

  bool get isFull => peers.length + 1 >= maxParticipants;

  /// Whether we are talking now. Never while muted.
  bool speaking = false;

  /// Quieter than this is not speech: the line's own noise.
  static const speechLevel = 0.02;

  /// Polls that stay quiet before someone stops showing as speaking, so a
  /// pause between words doesn't make the ring flicker.
  static const _quietPolls = 2;

  Timer? _levelTimer;
  final Map<String, int> _quiet = {};
  bool _reading = false;

  /// The most people in one call.
  static const maxParticipants = 4;

  Duration get elapsed => connectedAt == null
      ? Duration.zero
      : DateTime.now().difference(connectedAt!);

  /// The call going in [group], if we know of one.
  String? activeCallIn(String group) => activeCalls[group.toLowerCase()];

  // --- Starting, joining and leaving ---

  /// Starts a call in [group]. Returns a message to show if it couldn't start.
  Future<String?> start(String group, String name) async {
    final busy = _busyMessage();
    if (busy != null) return busy;
    _reset();
    _outgoing = true;
    _startedAt = DateTime.now();
    final id = const Uuid().v4();
    callId = id;
    groupId = group.toLowerCase();
    groupName = name;
    phase = GroupCallPhase.joining;
    notifyListeners();

    final error = await _loadServers(id);
    if (error != null) return error;
    if (!send({'type': 'group_call_start', 'call_id': id, 'group_id': group})) {
      return _abort(id, "You're offline");
    }
    unawaited(sounds.inCall(true, name: name));
    return null;
  }

  /// Joins the call going in [group].
  Future<String?> joinIn(String group, String name) async {
    final id = activeCallIn(group);
    if (id == null) return 'That call has ended';
    final busy = _busyMessage();
    if (busy != null) return busy;
    _reset();
    _startedAt = DateTime.now();
    callId = id;
    groupId = group.toLowerCase();
    groupName = name;
    phase = GroupCallPhase.joining;
    notifyListeners();
    return _join(id);
  }

  /// Joins the call that is ringing.
  Future<String?> join() async {
    final id = callId;
    if (phase != GroupCallPhase.incoming || id == null) return null;
    final busy = _busyMessage();
    if (busy != null) {
      _dismissRing(id);
      return busy;
    }
    phase = GroupCallPhase.joining;
    unawaited(sounds.stop());
    notifyListeners();
    return _join(id);
  }

  Future<String?> _join(String id) async {
    final error = await _loadServers(id);
    if (error != null) return error;
    if (!send({'type': 'group_call_join', 'call_id': id})) {
      return _abort(id, "You're offline");
    }
    unawaited(sounds.inCall(true, name: groupName));
    return null;
  }

  /// Turns down the ring. The call goes on for the others.
  void decline() {
    final id = callId;
    if (phase != GroupCallPhase.incoming || id == null) return;
    _logCall(CallOutcome.declined);
    _dismissRing(id);
  }

  void _dismissRing(String id) {
    _declined.add(id);
    unawaited(sounds.stop());
    _resetState();
    phase = GroupCallPhase.idle;
    notifyListeners();
  }

  /// Leaves the call. It goes on for the others.
  Future<void> leave() async {
    final id = callId;
    if (id != null && isActive) {
      send({'type': 'group_call_leave', 'call_id': id});
    }
    await _finish(
      'You left the call',
      outcome: connectedAt == null ? CallOutcome.cancelled : null,
    );
  }

  String? _busyMessage() {
    if (isActive) return "You're already in a call";
    if (inOtherCall()) return "You're already in a call";
    return null;
  }

  Future<String?> _loadServers(String id) async {
    try {
      final servers = await iceServers();
      if (callId != id) return null;
      if (servers == null) {
        return _abort(id, "This server doesn't support calls yet");
      }
      _servers = servers;
    } catch (e) {
      debugPrint("Couldn't get call servers: $e");
      return _abort(id, "Couldn't reach the server");
    }
    return null;
  }

  String _abort(String id, String message) {
    if (callId == id) {
      _stopAll();
      _resetState();
      phase = GroupCallPhase.idle;
      notifyListeners();
    }
    return message;
  }

  // --- Muting ---

  void toggleMute() {
    muted = !muted;
    for (final m in _media.values) {
      m.setMuted(muted);
    }
    notifyListeners();
  }

  /// Plays the call on the loudspeaker, or on the phone's earpiece.
  Future<void> toggleSpeaker() async {
    speaker = !speaker;
    notifyListeners();
    await _media.values.firstOrNull?.setSpeaker(speaker);
  }

  /// The audio side, for choosing where the sound plays. The choice is the
  /// phone's, not one connection's, so any connection will do.
  CallMedia? get audio => _media.values.isEmpty ? null : _media.values.first;

  // --- Events from the server ---

  Future<void> handleEvent(Map<String, dynamic> data) async {
    final id = data['call_id']?.toString();
    if (id == null || id.isEmpty) return;
    switch (data['type']) {
      case 'group_call_ring':
        await _onRing(id, data);
      case 'group_call_state':
        await _onState(id, data);
      case 'group_call_joined':
        await _onJoined(id, data);
      case 'group_call_left':
        _onLeft(id, data);
      case 'group_call_signal':
        await _onSignal(id, data);
      case 'group_call_ended':
        await _onEnded(id, data);
      case 'group_call_hangup':
        await _onRefused(id, data);
    }
  }

  Future<void> _onRing(String id, Map<String, dynamic> data) async {
    final group = data['group_id']?.toString().toLowerCase();
    final from = data['sender_id']?.toString().toLowerCase();
    if (group == null || group.isEmpty || from == null || from.isEmpty) return;
    activeCalls[group] = id;
    notifyListeners();
    // Not while we're busy or showing something, and not one we turned down.
    if (isShowing || inOtherCall() || _declined.contains(id)) return;

    _reset();
    _startedAt = DateTime.now();
    callId = id;
    groupId = group;
    starterId = from;
    phase = GroupCallPhase.incoming;
    notifyListeners();
    unawaited(sounds.ring());
    onIncoming?.call();

    final name = await nameOf(
      from,
    ).timeout(const Duration(seconds: 3), onTimeout: () => 'Someone');
    if (callId == id && phase == GroupCallPhase.incoming) {
      starterName = name;
      notifyListeners();
    }
  }

  Future<void> _onState(String id, Map<String, dynamic> data) async {
    if (callId != id || !(phase == GroupCallPhase.joining || isActive)) return;
    final group = data['group_id']?.toString().toLowerCase();
    if (group != null && group.isNotEmpty) {
      groupId = group;
      activeCalls[group] = id;
    }
    final me = myId().toLowerCase();
    final present = [
      for (final p in (data['participants'] as List? ?? const []))
        if (p.toString().toLowerCase() != me) p.toString().toLowerCase(),
    ];
    final wasJoining = phase == GroupCallPhase.joining;
    if (wasJoining) {
      phase = GroupCallPhase.inCall;
      connectedAt ??= DateTime.now();
    }
    for (final p in present) {
      _addPeer(p);
    }
    notifyListeners();

    // We have just come in: offer to each person already here.
    if (wasJoining) {
      for (final p in present) {
        unawaited(_offerTo(p, id));
      }
    }
  }

  Future<void> _onJoined(String id, Map<String, dynamic> data) async {
    if (callId != id || !isActive) return;
    final who = data['sender_id']?.toString().toLowerCase();
    if (who == null || who.isEmpty || who == myId().toLowerCase()) return;
    _addPeer(who);
    notifyListeners();
  }

  void _onLeft(String id, Map<String, dynamic> data) {
    if (callId != id) return;
    final who = data['sender_id']?.toString().toLowerCase();
    if (who == null) return;
    _closePeer(who);
    peers.remove(who);
    notifyListeners();
  }

  Future<void> _onEnded(String id, Map<String, dynamic> data) async {
    final group = data['group_id']?.toString().toLowerCase();
    if (group != null) activeCalls.remove(group);
    _declined.remove(id);
    if (callId != id) {
      notifyListeners();
      return;
    }
    if (phase == GroupCallPhase.incoming) {
      _logCall(CallOutcome.missed);
      unawaited(sounds.stop());
      _resetState();
      phase = GroupCallPhase.idle;
      notifyListeners();
      return;
    }
    if (isActive) await _finish('Call ended');
  }

  Future<void> _onRefused(String id, Map<String, dynamic> data) async {
    if (callId != id) return;
    final text = switch (data['reason']) {
      'full' => 'This call is full (4 people)',
      'busy' => "You're already in a call, or this group has one",
      _ => "Couldn't join the call",
    };
    await _finish(text, outcome: CallOutcome.failed);
  }

  // --- Setting up the connection to each person ---

  void _addPeer(String id) {
    if (peers.containsKey(id)) return;
    _sawOthers = true;
    final peer = GroupCallPeer(id, '');
    peers[id] = peer;
    unawaited(
      nameOf(id)
          .then((name) {
            peer.name = name;
            notifyListeners();
          })
          .catchError((_) {}),
    );
  }

  /// Opens the audio to [peerId] and sends them an offer.
  Future<void> _offerTo(String peerId, String id) async {
    try {
      final media = await _openMedia(peerId, id);
      if (media == null) return;
      final offer = await media.createOffer();
      if (callId != id) return;
      await _signal(peerId, {'k': 'offer', 'sdp': offer});
    } catch (e) {
      debugPrint('Group call: could not offer to $peerId: $e');
      _peerFailed(peerId);
    }
  }

  Future<CallMedia?> _openMedia(String peerId, String id) async {
    final existing = _media[peerId];
    if (existing != null) return existing;
    final media = createMedia();
    _media[peerId] = media;
    _levelTimer ??= Timer.periodic(levelEvery, (_) => unawaited(readLevels()));
    _timers[peerId] = Timer(connectTimeout, () => _peerFailed(peerId));
    await media.open(
      iceServers: _servers,
      onCandidate: (c) {
        if (callId == id) unawaited(_signal(peerId, {'k': 'ice', 'c': c}));
      },
      onState: (s) => _onPeerState(peerId, id, s),
    );
    if (callId != id) {
      await media.close();
      _media.remove(peerId);
      return null;
    }
    media.setMuted(muted);
    if (_media.length == 1) await _chooseOutput(media);
    return media;
  }

  /// Puts the sound on a connected headset, else on the speaker or the phone as
  /// [speaker] says. The choice is the phone's, so it is made once.
  Future<void> _chooseOutput(CallMedia media) async {
    try {
      final headset = (await media.outputs())
          .where((o) => o.kind.isHeadset)
          .firstOrNull;
      if (headset != null) {
        speaker = false;
        await media.selectOutput(headset.kind);
      } else {
        await media.setSpeaker(speaker);
      }
    } catch (e) {
      debugPrint("Couldn't choose the group call's audio output: $e");
    }
  }

  Future<void> _signal(String peerId, Map<String, dynamic> message) async {
    final id = callId;
    if (id == null) return;
    try {
      final content = await encrypt(peerId, jsonEncode(message));
      send({
        'type': 'group_call_signal',
        'call_id': id,
        'receiver_id': peerId,
        'content': content,
      });
    } catch (e) {
      debugPrint("Group call: couldn't send setup to $peerId: $e");
      _peerFailed(peerId);
    }
  }

  Future<void> _onSignal(String id, Map<String, dynamic> data) async {
    if (callId != id || !isActive) return;
    final from = data['sender_id']?.toString().toLowerCase();
    if (from == null || from.isEmpty || from == myId().toLowerCase()) return;
    // Only a Signal message from them is accepted: the server must not be able
    // to set up, and so listen in on, a connection.
    final text = await decrypt(from, data['content']?.toString() ?? '');
    if (text == null || callId != id) return;
    final Map<String, dynamic> message;
    try {
      final decoded = jsonDecode(text);
      if (decoded is! Map<String, dynamic>) return;
      message = decoded;
    } catch (_) {
      return;
    }
    _addPeer(from);

    switch (message['k']) {
      case 'offer':
        final sdp = message['sdp'];
        if (sdp is! String || _media.containsKey(from)) return;
        try {
          final media = await _openMedia(from, id);
          if (media == null) return;
          final answer = await media.answer(sdp);
          _remoteReady[from] = true;
          await _flushIce(from);
          await _signal(from, {'k': 'answer', 'sdp': answer});
        } catch (e) {
          debugPrint('Group call: could not answer $from: $e');
          _peerFailed(from);
        }
      case 'answer':
        final sdp = message['sdp'];
        final media = _media[from];
        if (sdp is! String || media == null || _remoteReady[from] == true) {
          return;
        }
        try {
          await media.acceptAnswer(sdp);
          _remoteReady[from] = true;
          await _flushIce(from);
        } catch (e) {
          debugPrint('Group call: bad answer from $from: $e');
          _peerFailed(from);
        }
      case 'ice':
        final candidate = message['c'];
        if (candidate is! String) return;
        if (_remoteReady[from] == true) {
          await _media[from]?.addCandidate(candidate);
        } else {
          // Before their offer or answer has been applied.
          (_pendingIce[from] ??= []).add(candidate);
        }
    }
  }

  Future<void> _flushIce(String peerId) async {
    final pending = _pendingIce.remove(peerId) ?? const [];
    for (final c in pending) {
      await _media[peerId]?.addCandidate(c);
    }
  }

  void _onPeerState(String peerId, String id, MediaState state) {
    if (callId != id) return;
    final peer = peers[peerId];
    if (peer == null) return;
    switch (state) {
      case MediaState.connected:
        _timers.remove(peerId)?.cancel();
        peer.link = PeerLink.connected;
        unawaited(sounds.stop());
      case MediaState.failed:
        peer.link = PeerLink.failed;
      case MediaState.connecting:
      case MediaState.disconnected:
        if (peer.link == PeerLink.connected) peer.link = PeerLink.connecting;
    }
    notifyListeners();
  }

  void _peerFailed(String peerId) {
    final peer = peers[peerId];
    if (peer == null || peer.link == PeerLink.connected) return;
    peer.link = PeerLink.failed;
    notifyListeners();
  }

  void _closePeer(String peerId) {
    _timers.remove(peerId)?.cancel();
    _remoteReady.remove(peerId);
    _pendingIce.remove(peerId);
    final media = _media.remove(peerId);
    if (media != null) unawaited(media.close());
  }

  // --- Ending ---

  /// Reads how loud each connection is and updates who shows as speaking.
  /// The call does it on a timer; a test calls it to read once.
  @visibleForTesting
  Future<void> readLevels() async {
    if (_reading || !isActive) return;
    _reading = true;
    try {
      var changed = false;
      var mine = 0.0;
      for (final entry in _media.entries.toList()) {
        final levels = await entry.value.levels();
        if (!isActive) return;
        mine = math.max(mine, levels.sent);
        final peer = peers[entry.key];
        if (peer == null) continue;
        final now = _holds(peer.speaking, levels.heard, entry.key);
        if (now != peer.speaking) {
          peer.speaking = now;
          changed = true;
        }
      }
      final me = _holds(speaking, muted ? 0 : mine, 'me');
      if (me != speaking) {
        speaking = me;
        changed = true;
      }
      if (changed) notifyListeners();
    } finally {
      _reading = false;
    }
  }

  /// Whether someone shows as speaking: while it is loud, and for a moment
  /// after.
  bool _holds(bool speakingNow, double level, String who) {
    if (level >= speechLevel) {
      _quiet[who] = 0;
      return true;
    }
    if (!speakingNow) return false;
    final quiet = (_quiet[who] ?? 0) + 1;
    _quiet[who] = quiet;
    return quiet < _quietPolls;
  }

  void _stopAll() {
    _levelTimer?.cancel();
    _levelTimer = null;
    _quiet.clear();
    speaking = false;
    for (final peer in peers.values) {
      peer.speaking = false;
    }
    for (final id in _media.keys.toList()) {
      _closePeer(id);
    }
    for (final t in _timers.values) {
      t.cancel();
    }
    _timers.clear();
    unawaited(sounds.stop());
    unawaited(sounds.inCall(false));
  }

  Future<void> _finish(String text, {CallOutcome? outcome}) async {
    if (!isActive) return;
    _logCall(
      outcome ??
          (connectedAt == null
              ? CallOutcome.failed
              : _outgoing && !_sawOthers
              ? CallOutcome.noAnswer
              : CallOutcome.answered),
    );
    _stopAll();
    phase = GroupCallPhase.ended;
    endedText = text;
    notifyListeners();
    _endedTimer?.cancel();
    _endedTimer = Timer(endedFor, () {
      if (phase == GroupCallPhase.ended) {
        _resetState();
        phase = GroupCallPhase.idle;
        notifyListeners();
      }
    });
  }

  void _resetState() {
    _servers = const [];
    callId = null;
    groupId = null;
    groupName = '';
    starterId = null;
    starterName = '';
    muted = false;
    speaker = true;
    connectedAt = null;
    endedText = null;
    _outgoing = false;
    _sawOthers = false;
    _recorded = false;
    _startedAt = null;
    peers.clear();
    _media.clear();
    _remoteReady.clear();
    _pendingIce.clear();
  }

  /// Adds this call to the history, once.
  void _logCall(CallOutcome outcome) {
    final id = callId;
    final group = groupId;
    if (id == null || group == null || _recorded) return;
    _recorded = true;
    final now = DateTime.now();
    unawaited(
      log.add(
        CallLogEntry(
          id: id,
          chatId: group,
          outgoing: _outgoing,
          outcome: outcome,
          startedAt: _startedAt ?? now,
          duration: outcome == CallOutcome.answered && connectedAt != null
              ? now.difference(connectedAt!)
              : Duration.zero,
          group: true,
        ),
      ),
    );
  }

  void _reset() {
    _endedTimer?.cancel();
    _stopAll();
    _resetState();
  }

  /// Forgets everything, at sign-out.
  Future<void> hangUp() async {
    final id = callId;
    if (id != null && isActive) {
      send({'type': 'group_call_leave', 'call_id': id});
    }
    _endedTimer?.cancel();
    _stopAll();
    _resetState();
    activeCalls.clear();
    _declined.clear();
    phase = GroupCallPhase.idle;
    notifyListeners();
  }

  @override
  void dispose() {
    _endedTimer?.cancel();
    for (final t in _timers.values) {
      t.cancel();
    }
    super.dispose();
  }
}
