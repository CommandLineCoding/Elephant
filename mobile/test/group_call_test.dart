
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile/controllers/call/group_call_controller.dart';
import 'package:mobile/services/calls/call_media.dart';

import 'call_fakes.dart';
import 'group_call_fakes.dart';

void main() {
  group('starting a call', () {
    test('asks the server and waits to hear who is there', () async {
      final h = GroupHarness();
      expect(await h.call.start('G1', 'Trek'), isNull);
      expect(h.call.phase, GroupCallPhase.joining);
      final start = h.sentOf('group_call_start').single;
      expect(start['group_id'], 'G1');
      expect(start['call_id'], h.call.callId);
      expect(h.call.groupId, 'g1');
      expect(h.sounds.calls, contains('inCall true'));
    });

    test(
      'once the server answers, we are in the call and wait for others',
      () async {
        final h = GroupHarness();
        final id = await h.started();
        expect(h.call.phase, GroupCallPhase.inCall);
        expect(h.call.peers, isEmpty);
        expect(
          h.medias,
          isEmpty,
          reason: 'the starter waits for people to offer',
        );
        expect(h.call.activeCallIn('g1'), id);
      },
    );

    test('says when it is offline', () async {
      final h = GroupHarness()..online = false;
      expect(await h.call.start('g1', 'Trek'), "You're offline");
      expect(h.call.phase, GroupCallPhase.idle);
    });

    test('says when the server has no calls', () async {
      final h = GroupHarness()..servers = null;
      expect(
        await h.call.start('g1', 'Trek'),
        contains("doesn't support calls"),
      );
      expect(h.call.phase, GroupCallPhase.idle);
      expect(h.sentOf('group_call_start'), isEmpty);
    });

    test('is refused while we are in another call', () async {
      final h = GroupHarness()..inOtherCall = true;
      expect(await h.call.start('g1', 'Trek'), "You're already in a call");
      expect(h.sent, isEmpty);

      final g = GroupHarness();
      await g.started();
      expect(await g.call.start('g2', 'Other'), "You're already in a call");
    });
  });

  group('joining a call', () {
    test('sends an offer to each person already there', () async {
      final h = GroupHarness();
      await h.ring('c1');
      expect(await h.call.join(), isNull);
      expect(h.sentOf('group_call_join').single['call_id'], 'c1');
      expect(h.call.phase, GroupCallPhase.joining);

      await h.state('c1', ['bob', 'me', 'carol']);
      await settle();
      expect(h.call.phase, GroupCallPhase.inCall);
      expect(h.call.peers.keys, ['bob', 'carol']);
      expect(h.medias.length, 2);
      for (final peer in ['bob', 'carol']) {
        final offers = h.signalsTo(peer).where((m) => m['k'] == 'offer');
        expect(offers.length, 1, reason: peer);
        expect(offers.single['sdp'], 'OFFER');
      }
      // Each offer went to its own person, encrypted for them.
      expect(
        h
            .sentOf('group_call_signal')
            .every(
              (e) => (e['content'] as String).startsWith(
                'enc(${e['receiver_id']}):',
              ),
            ),
        isTrue,
      );
    });

    test('can join the call going in a group from its chat', () async {
      final h = GroupHarness();
      await h.ring('c1', group: 'G7');
      h.call.decline();
      expect(await h.call.joinIn('G7', 'Trek'), isNull);
      expect(h.sentOf('group_call_join').single['call_id'], 'c1');
      expect(h.call.groupName, 'Trek');
    });

    test('there is nothing to join once the call has ended', () async {
      final h = GroupHarness();
      expect(await h.call.joinIn('g1', 'Trek'), 'That call has ended');
    });

    test('a join with no connection says so', () async {
      final h = GroupHarness();
      await h.ring('c1');
      h.online = false;
      expect(await h.call.join(), "You're offline");
      expect(h.call.phase, GroupCallPhase.idle);
    });

    test('a state heard a second time does not offer again', () async {
      final h = GroupHarness();
      await h.ring('c1');
      await h.call.join();
      await h.state('c1', ['bob', 'me']);
      await settle();
      await h.state('c1', ['bob', 'me']);
      await settle();
      expect(h.signalsTo('bob').where((m) => m['k'] == 'offer').length, 1);
    });
  });

  group('someone joins while we are in the call', () {
    test('we wait for their offer, then answer it', () async {
      final h = GroupHarness();
      final id = await h.started();
      await h.receive({
        'type': 'group_call_joined',
        'call_id': id,
        'sender_id': 'bob',
      });
      expect(h.call.peers.keys, ['bob']);
      expect(
        h.medias,
        isEmpty,
        reason: 'they offer to us, not the other way round',
      );

      await h.signal(id, 'bob', {'k': 'offer', 'sdp': 'BOB-OFFER'});
      expect(h.medias.length, 1);
      expect(h.medias.single.log, contains('answer to BOB-OFFER'));
      final answers = h.signalsTo('bob').where((m) => m['k'] == 'answer');
      expect(answers.single['sdp'], 'ANSWER');
    });

    test('three people each offer to us and get an answer', () async {
      final h = GroupHarness();
      final id = await h.started();
      for (final p in ['bob', 'carol', 'dave']) {
        await h.receive({
          'type': 'group_call_joined',
          'call_id': id,
          'sender_id': p,
        });
        await h.signal(id, p, {'k': 'offer', 'sdp': '$p-OFFER'});
      }
      expect(h.call.peers.keys, ['bob', 'carol', 'dave']);
      expect(h.call.isFull, isTrue);
      expect(h.medias.length, 3);
      for (final p in ['bob', 'carol', 'dave']) {
        expect(
          h.signalsTo(p).where((m) => m['k'] == 'answer').length,
          1,
          reason: p,
        );
      }
    });

    test('a second offer from the same person is ignored', () async {
      final h = GroupHarness();
      final id = await h.started();
      await h.signal(id, 'bob', {'k': 'offer', 'sdp': 'ONE'});
      await h.signal(id, 'bob', {'k': 'offer', 'sdp': 'TWO'});
      expect(h.medias.length, 1);
      expect(h.signalsTo('bob').where((m) => m['k'] == 'answer').length, 1);
    });
  });

  group('connection setup between two phones', () {
    test('candidates that arrive before the offer are used after it', () async {
      final h = GroupHarness();
      final id = await h.started();
      await h.signal(id, 'bob', {'k': 'ice', 'c': 'early-1'});
      await h.signal(id, 'bob', {'k': 'ice', 'c': 'early-2'});
      expect(h.medias, isEmpty);

      await h.signal(id, 'bob', {'k': 'offer', 'sdp': 'O'});
      expect(h.medias.single.added, ['early-1', 'early-2']);
      await h.signal(id, 'bob', {'k': 'ice', 'c': 'late'});
      expect(h.medias.single.added, ['early-1', 'early-2', 'late']);
    });

    test('candidates before an answer wait for it', () async {
      final h = GroupHarness();
      await h.ring('c1');
      await h.call.join();
      await h.state('c1', ['bob', 'me']);
      await settle();
      await h.signal('c1', 'bob', {'k': 'ice', 'c': 'x1'});
      expect(h.medias.single.added, isEmpty);
      await h.signal('c1', 'bob', {'k': 'answer', 'sdp': 'BOB-ANSWER'});
      expect(h.medias.single.log, contains('accept BOB-ANSWER'));
      expect(h.medias.single.added, ['x1']);
    });

    test('our own candidates go to the right person, encrypted', () async {
      final h = GroupHarness();
      await h.ring('c1');
      await h.call.join();
      await h.state('c1', ['bob', 'carol', 'me']);
      await settle();
      await settle();
      for (final p in ['bob', 'carol']) {
        expect(
          h.signalsTo(p).where((m) => m['k'] == 'ice').map((m) => m['c']),
          ['cand-early'],
          reason: p,
        );
      }
    });

    test(
      'things from people we cannot read or that make no sense are ignored',
      () async {
        final h = GroupHarness();
        final id = await h.started();
        await h.receive({
          'type': 'group_call_signal',
          'call_id': id,
          'sender_id': 'bob',
          'content': 'plain-text',
        });
        await h.signal(id, 'bob', {'k': 'nonsense'});
        await h.receive({
          'type': 'group_call_signal',
          'call_id': id,
          'sender_id': 'bob',
          'content': 'enc(me):not json',
        });
        await h.receive({
          'type': 'group_call_signal',
          'call_id': id,
          'sender_id': 'bob',
          'content': 'enc(me):[1,2]',
        });
        await h.signal(id, 'bob', {'k': 'offer', 'sdp': 5});
        await h.signal(id, 'me', {'k': 'offer', 'sdp': 'from myself'});
        await h.signal('other-call', 'bob', {'k': 'offer', 'sdp': 'O'});
        expect(h.medias, isEmpty);
        expect(h.call.peers.containsKey('me'), isFalse);
      },
    );

    test('setup is ignored when we are not in the call', () async {
      final h = GroupHarness();
      await h.ring('c1'); // ringing, not joined
      await h.signal('c1', 'bob', {'k': 'offer', 'sdp': 'O'});
      expect(h.medias, isEmpty);
      expect(h.sent, isEmpty);
    });

    test('a failed offer marks that person and the others go on', () async {
      final h = GroupHarness();
      await h.ring('c1');
      await h.call.join();
      h.nextMedia = FakeMedia()..openError = StateError('no microphone');
      await h.state('c1', ['bob', 'carol', 'me']);
      await settle();
      await settle();
      expect(h.call.peers['bob']!.link, PeerLink.failed);
      expect(h.call.peers['carol']!.link, PeerLink.connecting);
      expect(h.call.phase, GroupCallPhase.inCall);
    });
  });

  group('how each connection is going', () {
    test('shows connecting, connected and failed per person', () async {
      final h = GroupHarness();
      final id = await h.started();
      await h.signal(id, 'bob', {'k': 'offer', 'sdp': 'O'});
      await h.signal(id, 'carol', {'k': 'offer', 'sdp': 'O'});
      expect(h.call.peers['bob']!.link, PeerLink.connecting);

      h.medias[0].onState!(MediaState.connected);
      expect(h.call.peers['bob']!.link, PeerLink.connected);
      expect(h.call.peers['carol']!.link, PeerLink.connecting);
      expect(h.sounds.calls, contains('stop'));

      h.medias[1].onState!(MediaState.failed);
      expect(h.call.peers['carol']!.link, PeerLink.failed);
      h.medias[0].onState!(MediaState.disconnected);
      expect(h.call.peers['bob']!.link, PeerLink.connecting);
    });

    test('a connection that never comes up is marked failed', () async {
      final h = GroupHarness(connectTimeout: const Duration(milliseconds: 60));
      final id = await h.started();
      await h.signal(id, 'bob', {'k': 'offer', 'sdp': 'O'});
      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(h.call.peers['bob']!.link, PeerLink.failed);
    });

    test(
      'a connection that came up is not marked failed by the timeout',
      () async {
        final h = GroupHarness(
          connectTimeout: const Duration(milliseconds: 60),
        );
        final id = await h.started();
        await h.signal(id, 'bob', {'k': 'offer', 'sdp': 'O'});
        h.medias.single.onState!(MediaState.connected);
        await Future<void>.delayed(const Duration(milliseconds: 150));
        expect(h.call.peers['bob']!.link, PeerLink.connected);
      },
    );

    test('people are named', () async {
      final h = GroupHarness();
      final id = await h.started();
      await h.receive({
        'type': 'group_call_joined',
        'call_id': id,
        'sender_id': 'bob',
      });
      await settle();
      expect(h.call.peers['bob']!.name, 'Name of bob');
    });
  });

  group('people leaving, and the call ending', () {
    test('someone leaving closes only their connection', () async {
      final h = GroupHarness();
      final id = await h.started();
      await h.signal(id, 'bob', {'k': 'offer', 'sdp': 'O'});
      await h.signal(id, 'carol', {'k': 'offer', 'sdp': 'O'});
      await h.receive({
        'type': 'group_call_left',
        'call_id': id,
        'sender_id': 'bob',
      });
      expect(h.call.peers.keys, ['carol']);
      expect(h.medias[0].closed, isTrue);
      expect(h.medias[1].closed, isFalse);
    });

    test('someone who comes back is set up again', () async {
      final h = GroupHarness();
      final id = await h.started();
      await h.signal(id, 'bob', {'k': 'offer', 'sdp': 'O'});
      await h.receive({
        'type': 'group_call_left',
        'call_id': id,
        'sender_id': 'bob',
      });
      await h.receive({
        'type': 'group_call_joined',
        'call_id': id,
        'sender_id': 'bob',
      });
      await h.signal(id, 'bob', {'k': 'offer', 'sdp': 'O2'});
      expect(h.medias.length, 2);
      expect(h.medias[1].log, contains('answer to O2'));
    });

    test('the call ending closes everything and then clears', () async {
      final h = GroupHarness();
      final id = await h.started();
      await h.signal(id, 'bob', {'k': 'offer', 'sdp': 'O'});
      await h.receive({
        'type': 'group_call_ended',
        'call_id': id,
        'group_id': 'g1',
      });
      expect(h.call.phase, GroupCallPhase.ended);
      expect(h.call.endedText, 'Call ended');
      expect(h.medias.single.closed, isTrue);
      expect(h.call.activeCallIn('g1'), isNull);
      expect(h.sounds.calls, contains('inCall false'));
      await Future<void>.delayed(const Duration(milliseconds: 120));
      expect(h.call.phase, GroupCallPhase.idle);
      expect(h.call.peers, isEmpty);
    });

    test('events for another call are ignored', () async {
      final h = GroupHarness();
      final id = await h.started();
      await h.signal(id, 'bob', {'k': 'offer', 'sdp': 'O'});
      await h.receive({
        'type': 'group_call_left',
        'call_id': 'other',
        'sender_id': 'bob',
      });
      await h.receive({
        'type': 'group_call_ended',
        'call_id': 'other',
        'group_id': 'g9',
      });
      await h.receive({
        'type': 'group_call_joined',
        'call_id': 'other',
        'sender_id': 'carol',
      });
      expect(h.call.phase, GroupCallPhase.inCall);
      expect(h.call.peers.keys, ['bob']);
    });

    test('leaving tells the server and closes everything', () async {
      final h = GroupHarness();
      final id = await h.started();
      await h.signal(id, 'bob', {'k': 'offer', 'sdp': 'O'});
      await h.call.leave();
      expect(h.sentOf('group_call_leave').single['call_id'], id);
      expect(h.medias.single.closed, isTrue);
      expect(h.call.phase, GroupCallPhase.ended);
      expect(h.call.endedText, 'You left the call');
      await Future<void>.delayed(const Duration(milliseconds: 120));
      expect(h.call.phase, GroupCallPhase.idle);
    });

    test('a refusal ends the attempt with the reason', () async {
      for (final (reason, text) in [
        ('full', 'This call is full (4 people)'),
        ('busy', "You're already in a call, or this group has one"),
        ('unavailable', "Couldn't join the call"),
      ]) {
        final h = GroupHarness();
        await h.call.start('g1', 'Trek');
        await h.receive({
          'type': 'group_call_hangup',
          'call_id': h.call.callId,
          'reason': reason,
        });
        expect(h.call.phase, GroupCallPhase.ended, reason: reason);
        expect(h.call.endedText, text);
      }
    });
  });

  group('a call ringing for us', () {
    test('shows the call screen and rings', () async {
      final h = GroupHarness();
      await h.ring('c1', from: 'BOB');
      expect(h.call.phase, GroupCallPhase.incoming);
      expect(h.call.starterId, 'bob');
      expect(h.incomingShown, 1);
      expect(h.sounds.calls, contains('ring'));
      await settle();
      expect(h.call.starterName, 'Name of bob');
      expect(h.call.activeCallIn('g1'), 'c1');
    });

    test(
      'is not shown while we are in a call, but the chat can offer it',
      () async {
        final h = GroupHarness();
        await h.started();
        await h.ring('c2', group: 'g2');
        expect(h.call.phase, GroupCallPhase.inCall);
        expect(h.incomingShown, 0);
        expect(h.call.activeCallIn('g2'), 'c2');

        final other = GroupHarness()..inOtherCall = true;
        await other.ring('c3');
        expect(other.call.phase, GroupCallPhase.idle);
      },
    );

    test('turning it down stops the ring, and it is not shown again', () async {
      final h = GroupHarness();
      await h.ring('c1');
      h.call.decline();
      expect(h.call.phase, GroupCallPhase.idle);
      expect(h.sounds.calls.last, 'stop');
      expect(h.sentOf('group_call_join'), isEmpty);
      await h.ring('c1'); // the server rings again when we reconnect
      expect(h.call.phase, GroupCallPhase.idle);
      expect(h.incomingShown, 1);
      await h.ring('c2');
      expect(
        h.call.phase,
        GroupCallPhase.incoming,
        reason: 'another call does ring',
      );
    });

    test('the call ending stops the ring', () async {
      final h = GroupHarness();
      await h.ring('c1');
      await h.receive({
        'type': 'group_call_ended',
        'call_id': 'c1',
        'group_id': 'g1',
      });
      expect(h.call.phase, GroupCallPhase.idle);
      expect(h.sounds.calls.last, 'stop');
      expect(h.call.activeCallIn('g1'), isNull);
    });

    test('joining while busy says so and drops the ring', () async {
      final h = GroupHarness();
      await h.ring('c1');
      h.inOtherCall = true;
      expect(await h.call.join(), "You're already in a call");
      expect(h.call.phase, GroupCallPhase.idle);
    });

    test('a ring with no group or no sender is ignored', () async {
      final h = GroupHarness();
      await h.receive({
        'type': 'group_call_ring',
        'call_id': 'c1',
        'sender_id': 'bob',
      });
      await h.receive({
        'type': 'group_call_ring',
        'call_id': 'c1',
        'group_id': 'g1',
      });
      await h.receive({
        'type': 'group_call_ring',
        'group_id': 'g1',
        'sender_id': 'bob',
      });
      expect(h.call.phase, GroupCallPhase.idle);
    });
  });

  group('the sound', () {
    test('muting applies to every connection, including later ones', () async {
      final h = GroupHarness();
      final id = await h.started();
      await h.signal(id, 'bob', {'k': 'offer', 'sdp': 'O'});
      h.call.toggleMute();
      expect(h.medias[0].muted, isTrue);
      await h.signal(id, 'carol', {'k': 'offer', 'sdp': 'O'});
      expect(h.medias[1].muted, isTrue);
      h.call.toggleMute();
      expect(h.medias.every((m) => !m.muted), isTrue);
    });

    test(
      'a group call starts on the speaker, which can be turned off',
      () async {
        final h = GroupHarness();
        final id = await h.started();
        expect(h.call.speaker, isTrue);
        await h.signal(id, 'bob', {'k': 'offer', 'sdp': 'O'});
        expect(h.medias.single.speaker, isTrue);
        await h.call.toggleSpeaker();
        expect(h.call.speaker, isFalse);
        expect(h.medias.single.speaker, isFalse);
      },
    );

    test('a headset is used instead of the speaker', () async {
      final h = GroupHarness();
      h.nextMedia = FakeMedia()
        ..available = [
          const AudioOutput(AudioOutputKind.earpiece, 'Earpiece'),
          const AudioOutput(AudioOutputKind.speaker, 'Speakerphone'),
          const AudioOutput(AudioOutputKind.bluetooth, 'Pixel Buds'),
        ];
      final id = await h.started();
      await h.signal(id, 'bob', {'k': 'offer', 'sdp': 'O'});
      expect(h.medias.single.selected, AudioOutputKind.bluetooth);
      expect(h.call.speaker, isFalse);
    });

    test(
      'a headset that shows up on a later connection does not change the choice',
      () async {
        final h = GroupHarness();
        final id = await h.started();
        await h.signal(id, 'bob', {'k': 'offer', 'sdp': 'O'});
        h.nextMedia = FakeMedia()
          ..available = [
            const AudioOutput(AudioOutputKind.speaker, 'Speakerphone'),
            const AudioOutput(AudioOutputKind.bluetooth, 'Pixel Buds'),
          ];
        await h.signal(id, 'carol', {'k': 'offer', 'sdp': 'O'});
        expect(
          h.medias[1].selected,
          isNull,
          reason: 'the first connection decided',
        );
      },
    );

    test('the output is chosen once, not for every connection', () async {
      final h = GroupHarness();
      final id = await h.started();
      await h.signal(id, 'bob', {'k': 'offer', 'sdp': 'O'});
      await h.call.toggleSpeaker();
      await h.signal(id, 'carol', {'k': 'offer', 'sdp': 'O'});
      expect(
        h.call.speaker,
        isFalse,
        reason: 'a later connection does not reset it',
      );
      expect(h.medias[1].speaker, isFalse);
    });
  });

  group('the next call and signing out', () {
    test('a new call starts fresh', () async {
      final h = GroupHarness();
      final id = await h.started();
      await h.signal(id, 'bob', {'k': 'offer', 'sdp': 'O'});
      h.call.toggleMute();
      await h.call.toggleSpeaker();
      await h.call.leave();
      await Future<void>.delayed(const Duration(milliseconds: 120));

      expect(await h.call.start('g1', 'Trek'), isNull);
      expect(h.call.muted, isFalse);
      expect(h.call.speaker, isTrue);
      expect(h.call.peers, isEmpty);
    });

    test(
      'signing out leaves the call and forgets the calls we knew of',
      () async {
        final h = GroupHarness();
        final id = await h.started();
        await h.ring('c9', group: 'g9');
        await h.call.hangUp();
        expect(h.sentOf('group_call_leave').single['call_id'], id);
        expect(h.call.phase, GroupCallPhase.idle);
        expect(h.call.activeCalls, isEmpty);
      },
    );

    test('the four-person limit is known', () async {
      final h = GroupHarness();
      final id = await h.started();
      expect(h.call.isFull, isFalse);
      for (final p in ['bob', 'carol']) {
        await h.receive({
          'type': 'group_call_joined',
          'call_id': id,
          'sender_id': p,
        });
      }
      expect(h.call.isFull, isFalse);
      await h.receive({
        'type': 'group_call_joined',
        'call_id': id,
        'sender_id': 'dave',
      });
      expect(h.call.isFull, isTrue);
      expect(GroupCallController.maxParticipants, 4);
    });
  });
}
