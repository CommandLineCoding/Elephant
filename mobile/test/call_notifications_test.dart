import 'package:flutter_test/flutter_test.dart';
import 'package:mobile/controllers/call/call_controller.dart';
import 'package:mobile/services/push/call_notifications.dart';
import 'package:mobile/services/push/push_prefs.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'call_fakes.dart';

MissedCallNotice missed(String id, DateTime at, {String name = 'Ava'}) =>
    MissedCallNotice(id: id, callerId: 'u-$id', callerName: name, at: at);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    AnswerRequest.instance = AnswerRequest();
  });

  group('the call a notification is about', () {
    test('is read from its payload', () {
      expect(callIdFromPayload('{"call":"c1"}'), 'c1');
    });

    test('is nothing for anything else', () {
      for (final payload in [
        null,
        '',
        'not json',
        '{"call":""}',
        '{"call":5}',
        '{"id":"chat-1","group":false}',
        '[1]',
      ]) {
        expect(callIdFromPayload(payload), isNull, reason: '$payload');
      }
    });
  });

  group('missed calls from the server', () {
    test('are read, and ones that are not well formed are left out', () {
      final list = missedCallsFromResponse({
        'data': [
          {
            'call_id': 'm1',
            'caller_id': 'a1',
            'caller_display_name': 'Ava',
            'at': '2026-12-11T10:37:12Z',
          },
          {'call_id': '', 'caller_id': 'a2'},
          {'call_id': 'm3'},
          'nonsense',
          {'call_id': 'm4', 'caller_id': 'a4', 'at': 'yesterday-ish'},
        ],
      });
      expect(list.map((m) => m.id), ['m1', 'm4']);
      expect(list.first.callerName, 'Ava');
      expect(list.first.at, DateTime.utc(2026, 12, 11, 10, 37, 12));
      expect(list.last.callerName, '');
    });

    test('are none when the reply has no list', () {
      expect(missedCallsFromResponse(null), isEmpty);
      expect(missedCallsFromResponse({'success': true}), isEmpty);
      expect(missedCallsFromResponse({'data': {}}), isEmpty);
    });
  });

  group('which missed calls get a notification', () {
    final t = DateTime(2026, 12, 11, 12);

    test('only the ones not announced yet, oldest first', () {
      final due = missedCallsToNotify(
        [
          missed('c', t.add(const Duration(minutes: 2))),
          missed('a', t),
          missed('b', t.add(const Duration(minutes: 1))),
        ],
        {'a'},
      );
      expect(due.map((m) => m.id), ['b', 'c']);
    });

    test('are none when all were announced', () {
      expect(missedCallsToNotify([missed('a', t)], {'a'}), isEmpty);
      expect(missedCallsToNotify(const [], {}), isEmpty);
    });

    test('are the newest few after a long absence', () {
      final many = [
        for (var i = 0; i < 9; i++) missed('c$i', t.add(Duration(minutes: i))),
      ];
      final due = missedCallsToNotify(many, {}, limit: 3);
      expect(due.map((m) => m.id), ['c6', 'c7', 'c8']);
    });
  });

  group('the words on a missed call notification', () {
    test('name the caller', () {
      expect(missedCallText('Ava', showName: true), (
        title: 'Ava',
        body: 'Missed voice call',
      ));
    });

    test('do not say who when names are hidden, or unknown', () {
      expect(missedCallText('Ava', showName: false), (
        title: 'Elephant',
        body: 'Missed voice call',
      ));
      expect(missedCallText('', showName: true).title, 'Elephant');
    });
  });

  group('remembering which were announced', () {
    test('keeps them between runs', () async {
      await PushPrefs.addNotifiedMissedCalls(['a', 'b']);
      await PushPrefs.addNotifiedMissedCalls(['c']);
      expect(await PushPrefs.notifiedMissedCalls(), {'a', 'b', 'c'});
    });

    test('forgets the oldest past fifty', () async {
      await PushPrefs.addNotifiedMissedCalls([
        for (var i = 0; i < 60; i++) 'c$i',
      ]);
      final kept = await PushPrefs.notifiedMissedCalls();
      expect(kept.length, 50);
      expect(kept, contains('c59'));
      expect(kept, isNot(contains('c9')));
      expect(kept, contains('c10'));
    });
  });

  group('the Decline button', () {
    test('turns the call down on the server', () async {
      final declined = <String>[];
      final handled = await handleCallAction(
        actionId: declineCallAction,
        payload: '{"call":"c7"}',
        decline: (id) async => declined.add(id),
      );
      expect(handled, isTrue);
      expect(declined, ['c7']);
    });

    test('does nothing for other buttons or taps', () async {
      final declined = <String>[];
      Future<void> decline(String id) async => declined.add(id);
      expect(
        await handleCallAction(
          actionId: answerCallAction,
          payload: '{"call":"c7"}',
          decline: decline,
        ),
        isFalse,
      );
      expect(
        await handleCallAction(
          actionId: null,
          payload: '{"call":"c7"}',
          decline: decline,
        ),
        isFalse,
      );
      expect(declined, isEmpty);
    });

    test('does nothing without a call to decline', () async {
      var called = false;
      final handled = await handleCallAction(
        actionId: declineCallAction,
        payload: '{"id":"chat"}',
        decline: (_) async => called = true,
      );
      expect(handled, isFalse);
      expect(called, isFalse);
    });
  });

  group('a tap on Answer', () {
    final t = DateTime(2026, 12, 11, 12);

    test('is good for the call it was made for, once', () {
      final r = AnswerRequest()..request('c1', now: t);
      expect(r.take('c1', now: t.add(const Duration(seconds: 5))), isTrue);
      expect(r.take('c1', now: t.add(const Duration(seconds: 6))), isFalse);
    });

    test('does nothing for another call, and is kept for its own', () {
      final r = AnswerRequest()..request('c1', now: t);
      expect(r.take('c2', now: t), isFalse);
      expect(r.take('c1', now: t), isTrue);
    });

    test('goes stale after the minute a call rings for', () {
      final r = AnswerRequest()..request('c1', now: t);
      expect(r.take('c1', now: t.add(const Duration(seconds: 61))), isFalse);
      final fresh = AnswerRequest()..request('c1', now: t);
      expect(fresh.take('c1', now: t.add(const Duration(seconds: 60))), isTrue);
    });

    test('is nothing before it is made', () {
      expect(AnswerRequest().take('c1'), isFalse);
    });
  });

  group('an incoming call', () {
    test('rings as usual when Answer was not tapped', () async {
      final h = Harness();
      await h.incoming('c1');
      expect(h.call.phase, CallPhase.incoming);
      expect(h.sounds.calls, contains('ring'));
    });

    test('is answered at once when Answer was tapped for it', () async {
      final h = Harness();
      AnswerRequest.instance.request('c1');
      await h.incoming('c1');
      await settle();
      await settle();
      expect(h.call.phase, CallPhase.connecting);
      expect(h.sounds.calls, isNot(contains('ring')));
      expect(h.lastOf('call_answer')['call_id'], 'c1');
    });

    test('rings when Answer was tapped for a different call', () async {
      final h = Harness();
      AnswerRequest.instance.request('other');
      await h.incoming('c1');
      expect(h.call.phase, CallPhase.incoming);
      expect(h.sounds.calls, contains('ring'));
    });

    test('rings when the tap on Answer is out of date', () async {
      final h = Harness();
      AnswerRequest.instance = AnswerRequest(life: Duration.zero)
        ..request('c1', now: DateTime(2020));
      await h.incoming('c1');
      expect(h.call.phase, CallPhase.incoming);
    });

    test('answers only the first time', () async {
      final h = Harness();
      AnswerRequest.instance.request('c1');
      await h.incoming('c1');
      await settle();
      await settle();
      h.call.hangUp();
      await Future<void>.delayed(const Duration(milliseconds: 150));
      await h.incoming('c1');
      expect(h.call.phase, CallPhase.incoming, reason: 'the tap was used up');
    });
  });
}
