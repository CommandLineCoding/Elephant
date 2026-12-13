import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:mobile/controllers/call/group_call_controller.dart';

import 'call_fakes.dart';

/// A group call controller wired to stand-ins, with three other people who may
/// be in the call: bob, carol and dave. We are "me".
class GroupHarness {
  final sent = <Map<String, dynamic>>[];
  final medias = <FakeMedia>[];
  final sounds = FakeSounds();
  final log = MemoryLog();
  List<Map<String, dynamic>>? servers = [
    {
      'urls': ['stun:stun.example.org'],
    },
  ];
  bool online = true;
  bool inOtherCall = false;
  int incomingShown = 0;
  late final GroupCallController call;
  FakeMedia? nextMedia;

  GroupHarness({
    Duration connectTimeout = const Duration(seconds: 30),
    Duration levelEvery = const Duration(seconds: 30),
  }) {
    call = GroupCallController(
      createMedia: () {
        final m = nextMedia ?? FakeMedia();
        nextMedia = null;
        medias.add(m);
        return m;
      },
      sounds: sounds,
      send: (e) {
        if (!online) return false;
        sent.add(Map.of(e));
        return true;
      },
      encrypt: (peer, text) async => 'enc($peer):$text',
      decrypt: (peer, content) async {
        const prefix = 'enc(me):';
        return content.startsWith(prefix)
            ? content.substring(prefix.length)
            : null;
      },
      iceServers: () async => servers,
      nameOf: (id) async => 'Name of $id',
      myId: () => 'me',
      inOtherCall: () => inOtherCall,
      onIncoming: () => incomingShown++,
      log: log,
      levelEvery: levelEvery,
      connectTimeout: connectTimeout,
      endedFor: const Duration(milliseconds: 50),
    );
  }

  List<Map<String, dynamic>> sentOf(String type) =>
      sent.where((e) => e['type'] == type).toList();

  /// The setup messages sent to [peer], decoded.
  List<Map<String, dynamic>> signalsTo(String peer) => [
    for (final e in sentOf('group_call_signal'))
      if (e['receiver_id'] == peer)
        jsonDecode((e['content'] as String).substring('enc($peer):'.length))
            as Map<String, dynamic>,
  ];

  Future<void> receive(Map<String, dynamic> e) => call.handleEvent(e);

  Future<void> state(String id, List<String> who, {String group = 'g1'}) =>
      receive({
        'type': 'group_call_state',
        'call_id': id,
        'group_id': group,
        'participants': who,
      });

  Future<void> signal(String id, String from, Map<String, dynamic> message) =>
      receive({
        'type': 'group_call_signal',
        'call_id': id,
        'sender_id': from,
        'content': 'enc(me):${jsonEncode(message)}',
      });

  Future<void> ring(String id, {String group = 'g1', String from = 'bob'}) =>
      receive({
        'type': 'group_call_ring',
        'call_id': id,
        'group_id': group,
        'sender_id': from,
      });

  /// We started a call and the server has confirmed it.
  Future<String> started({String group = 'g1'}) async {
    expect(await call.start(group, 'Trek'), isNull);
    final id = call.callId!;
    await state(id, ['me'], group: group);
    return id;
  }
}
