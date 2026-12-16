import 'package:flutter_test/flutter_test.dart';
import 'package:mobile/controllers/call/call_controller.dart';
import 'package:mobile/services/calls/call_log.dart';
import 'package:mobile/services/calls/call_media.dart';

import 'call_fakes.dart';

/// Seals the offer for two devices of bob.
Future<OfferSeal> twoDevices(String peer, String text) async =>
    OfferSeal.copies([
      for (final d in [1, 2])
        {'user_id': peer, 'device': d, 'content': 'enc($peer/$d):$text'},
    ]);

Future<void> incomingFrom(Harness h, {Object? device, String id = 'c1'}) =>
    h.receive({
      'type': 'call_offer',
      'call_id': id,
      'sender_id': 'BOB',
      if (device != null) 'sender_device': device,
      'content': 'enc(me):OFFER-FROM-BOB',
    });

void main() {
  group('calling a person with several devices', () {
    test('sends an offer for each device, not one for all', () async {
      final h = Harness()..sealHook = twoDevices;
      await h.call.call('BOB', 'Bob');

      final offer = h.lastOf('call_offer');
      expect(offer.containsKey('content'), isFalse);
      expect(offer['receiver_id'], 'bob');
      expect(
        (offer['copies'] as List).map((c) => '${c['device']}:${c['content']}'),
        ['1:enc(bob/1):OFFER', '2:enc(bob/2):OFFER'],
      );
    });

    test('holds the candidates until someone answers', () async {
      final h = Harness()..sealHook = twoDevices;
      await h.call.call('bob', 'Bob');
      final id = h.call.callId!;
      await settle();
      // The candidate found with the offer isn't sent: there is no one yet to
      // seal it for.
      expect(h.sentTypes(), ['call_offer']);
      h.media.onCandidate!('later');
      await settle();
      expect(h.sentTypes(), ['call_offer']);

      await h.receive({'type': 'call_ring', 'call_id': id});
      await settle();
      expect(h.sentTypes(), ['call_offer']);

      await h.receive({
        'type': 'call_answer',
        'call_id': id,
        'sender_device': 2,
        'content': 'enc(me):ANSWER',
      });
      await settle();
      final ice = h.sent.where((e) => e['type'] == 'call_ice').toList();
      expect(ice.map((e) => e['content']), [
        'enc(bob):cand-early',
        'enc(bob):later',
      ]);
      // Sealed for the device that answered.
      expect(h.encryptedFor.where((d) => d == 2), hasLength(2));
    });

    test('opens the answer as coming from the device that sent it', () async {
      final h = Harness()..sealHook = twoDevices;
      await h.call.call('bob', 'Bob');
      await h.receive({
        'type': 'call_answer',
        'call_id': h.call.callId,
        'sender_device': 3,
        'content': 'enc(me):ANSWER',
      });
      expect(h.decryptedFrom, [3]);
      expect(h.call.phase, CallPhase.connecting);
      expect(h.media.log, contains('accept ANSWER'));
    });

    test('what follows is sealed for the device that answered', () async {
      final h = Harness()..sealHook = twoDevices;
      await h.call.call('bob', 'Bob');
      await h.receive({
        'type': 'call_answer',
        'call_id': h.call.callId,
        'sender_device': 2,
        'content': 'enc(me):ANSWER',
      });
      h.media.onState!(MediaState.connected);
      h.encryptedFor.clear();
      h.decryptedFrom.clear();

      h.media.onCandidate!('now');
      await settle();
      expect(h.encryptedFor, [2]);

      await h.receive({
        'type': 'call_ice',
        'call_id': h.call.callId,
        'sender_device': 2,
        'content': 'enc(me):theirs',
      });
      expect(h.decryptedFrom, [2]);
    });

    test(
      'a person with one device still gets one offer and early candidates',
      () async {
        final h = Harness();
        await h.call.call('bob', 'Bob');
        expect(h.lastOf('call_offer')['content'], 'enc(bob):OFFER');
        expect(h.lastOf('call_offer').containsKey('copies'), isFalse);
        await settle();
        expect(h.sentTypes(), ['call_offer', 'call_ice']);
      },
    );

    test('a second call does not keep the first one\'s device', () async {
      final h = Harness()..sealHook = twoDevices;
      await h.call.call('bob', 'Bob');
      await h.receive({
        'type': 'call_answer',
        'call_id': h.call.callId,
        'sender_device': 3,
        'content': 'enc(me):ANSWER',
      });
      h.call.hangUp();
      await Future<void>.delayed(const Duration(milliseconds: 80));

      h.sealHook = null;
      await h.call.call('bob', 'Bob');
      await h.receive({
        'type': 'call_answer',
        'call_id': h.call.callId,
        'content': 'enc(me):ANSWER',
      });
      expect(h.decryptedFrom.last, 1);
    });
  });

  test('a device from an earlier call is not used for the next one', () async {
    final h = Harness();
    await incomingFrom(h, device: 3);
    h.call.decline();
    await Future<void>.delayed(const Duration(milliseconds: 80));

    h.encryptedFor.clear();
    await h.call.call('bob', 'Bob');
    await settle();
    // The candidate sent with a one-device offer is sealed for no device in
    // particular: the first.
    expect(h.encryptedFor.where((d) => d == 3), isEmpty);
  });

  group('a call coming in from one of several devices', () {
    test('is opened as coming from the device that placed it', () async {
      final h = Harness();
      await incomingFrom(h, device: 3);
      expect(h.decryptedFrom, [3]);
      expect(h.call.phase, CallPhase.incoming);
    });

    test('is answered for that device', () async {
      final h = Harness();
      await incomingFrom(h, device: 3);
      h.encryptedFor.clear();
      await h.call.accept();
      expect(h.encryptedFor, [3]);
      expect(h.lastOf('call_answer')['content'], 'enc(bob):ANSWER');
    });

    test('candidates and updates both ways use that device', () async {
      final h = Harness();
      await incomingFrom(h, device: 3);
      await h.receive({
        'type': 'call_ice',
        'call_id': 'c1',
        'sender_device': 3,
        'content': 'enc(me):early',
      });
      expect(h.decryptedFrom, [3, 3]);

      await h.call.accept();
      h.encryptedFor.clear();
      h.media.onCandidate!('mine');
      await settle();
      expect(h.encryptedFor, [3]);
    });

    test('from a server that names no device is from the first', () async {
      final h = Harness();
      await incomingFrom(h);
      expect(h.decryptedFrom, [1]);
    });

    test('a device number that makes no sense is the first', () async {
      for (final bad in ['x', 0, 256, -1, null]) {
        final h = Harness();
        await incomingFrom(h, device: bad);
        expect(h.decryptedFrom, [1], reason: '$bad');
      }
    });
  });

  group('when another of our devices takes the call', () {
    test('a ringing call stops, and is not a missed call', () async {
      final h = Harness();
      await incomingFrom(h, device: 1);
      await h.receive({
        'type': 'call_hangup',
        'call_id': 'c1',
        'reason': 'answered_elsewhere',
      });
      expect(h.call.phase, CallPhase.ended);
      expect(h.call.endedText, 'Answered on another device');
      expect(h.log.entries, isEmpty);
      expect(h.sounds.calls, contains('stop'));
      expect(h.sentTypes(), isNot(contains('call_hangup')));
    });

    test('a call turned down on another device is not missed either', () async {
      final h = Harness();
      await incomingFrom(h, device: 1);
      await h.receive({
        'type': 'call_hangup',
        'call_id': 'c1',
        'reason': 'declined_elsewhere',
      });
      expect(h.call.endedText, 'Declined on another device');
      expect(h.log.entries, isEmpty);
    });

    test('a call being answered here stops too', () async {
      final h = Harness();
      await incomingFrom(h, device: 1);
      await h.call.accept();
      expect(h.call.phase, CallPhase.connecting);
      await h.receive({
        'type': 'call_hangup',
        'call_id': 'c1',
        'reason': 'answered_elsewhere',
      });
      expect(h.call.phase, CallPhase.ended);
      expect(h.log.entries, isEmpty);
    });

    test(
      'an ordinary hang-up of a ringing call is still a missed call',
      () async {
        final h = Harness();
        await incomingFrom(h, device: 1);
        await h.receive({
          'type': 'call_hangup',
          'call_id': 'c1',
          'reason': 'ended',
        });
        expect(h.log.entries.single.outcome, CallOutcome.missed);
      },
    );

    test('a call that is connected is not cut by the words', () async {
      final h = Harness();
      await incomingFrom(h, device: 1);
      await h.call.accept();
      h.media.onState!(MediaState.connected);
      await h.receive({
        'type': 'call_hangup',
        'call_id': 'c1',
        'reason': 'answered_elsewhere',
      });
      // Only the ringing devices are told this; a connected call ending for
      // this reason is an ordinary end.
      expect(h.call.phase, CallPhase.ended);
      expect(h.log.entries.single.outcome, isNot(CallOutcome.missed));
    });
  });
}
