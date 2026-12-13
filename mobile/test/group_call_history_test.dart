import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile/services/calls/call_log.dart';
import 'package:mobile/themes/app_themes.dart';
import 'package:mobile/widgets/call_log_row.dart';
import 'package:mobile/widgets/group_call_bar.dart';

import 'group_call_fakes.dart';

Future<void> settle() => Future<void>.delayed(Duration.zero);

void main() {
  group('what a group call adds to the history', () {
    test(
      'a call we started and others joined is answered, with its length',
      () async {
        final h = GroupHarness();
        final id = await h.started(group: 'G1');
        await h.signal(id, 'bob', {'k': 'offer', 'sdp': 'O'});
        await h.call.leave();
        final e = h.log.entries.single;
        expect(e.group, isTrue);
        expect(e.chatId, 'g1');
        expect(e.id, id);
        expect(e.outgoing, isTrue);
        expect(e.outcome, CallOutcome.answered);
        expect(e.label, startsWith('Group call · '));
      },
    );

    test('a call nobody joined is "no answer"', () async {
      final h = GroupHarness();
      await h.started();
      await h.call.leave();
      expect(h.log.entries.single.outcome, CallOutcome.noAnswer);
      expect(h.log.entries.single.label, 'Group call · No answer');
    });

    test('leaving before the server answered is cancelled', () async {
      final h = GroupHarness();
      await h.call.start('g1', 'Trek');
      await h.call.leave();
      expect(h.log.entries.single.outcome, CallOutcome.cancelled);
    });

    test(
      'a call we were rung for and joined is incoming and answered',
      () async {
        final h = GroupHarness();
        await h.ring('c1');
        await h.call.join();
        await h.state('c1', ['bob', 'me']);
        await settle();
        await h.call.leave();
        final e = h.log.entries.single;
        expect(e.outgoing, isFalse);
        expect(e.outcome, CallOutcome.answered);
        expect(e.chatId, 'g1');
      },
    );

    test('joining from the chat is incoming too', () async {
      final h = GroupHarness();
      await h.ring('c1');
      h.call.decline();
      h.log.entries.clear();
      await h.call.joinIn('g1', 'Trek');
      await h.state('c1', ['bob', 'me']);
      await settle();
      await h.receive({
        'type': 'group_call_ended',
        'call_id': 'c1',
        'group_id': 'g1',
      });
      expect(h.log.entries.single.outgoing, isFalse);
      expect(h.log.entries.single.outcome, CallOutcome.answered);
    });

    test('turning down a ring is declined, once', () async {
      final h = GroupHarness();
      await h.ring('c1');
      h.call.decline();
      await h.ring('c1'); // the server rings again on reconnect
      await h.receive({
        'type': 'group_call_ended',
        'call_id': 'c1',
        'group_id': 'g1',
      });
      expect(h.log.entries.map((e) => e.outcome), [CallOutcome.declined]);
      expect(h.log.entries.single.label, 'Declined group call');
    });

    test('a ring that ended before we answered is missed', () async {
      final h = GroupHarness();
      await h.ring('c1');
      await h.receive({
        'type': 'group_call_ended',
        'call_id': 'c1',
        'group_id': 'g1',
      });
      final e = h.log.entries.single;
      expect(e.outcome, CallOutcome.missed);
      expect(e.isMissed, isTrue);
      expect(e.label, 'Missed group call');
    });

    test(
      'the call ending while we are in it still counts as answered',
      () async {
        final h = GroupHarness();
        final id = await h.started();
        await h.signal(id, 'bob', {'k': 'offer', 'sdp': 'O'});
        await h.receive({
          'type': 'group_call_ended',
          'call_id': id,
          'group_id': 'g1',
        });
        expect(h.log.entries.single.outcome, CallOutcome.answered);
      },
    );

    test('a refused join is a failed call', () async {
      final h = GroupHarness();
      await h.call.start('g1', 'Trek');
      await h.receive({
        'type': 'group_call_hangup',
        'call_id': h.call.callId,
        'reason': 'full',
      });
      expect(h.log.entries.single.outcome, CallOutcome.failed);
    });

    test('is not added when nothing happened', () async {
      final h = GroupHarness();
      h.call.decline();
      await h.call.leave();
      expect(h.log.entries, isEmpty);
    });

    test('signing out adds nothing', () async {
      final h = GroupHarness();
      await h.started();
      await h.call.hangUp();
      expect(h.log.entries, isEmpty);
    });
  });

  group('a group call entry', () {
    CallLogEntry entry(CallOutcome o, {bool out = false, int secs = 0}) =>
        CallLogEntry(
          id: 'x',
          chatId: 'g1',
          outgoing: out,
          outcome: o,
          startedAt: DateTime(2026),
          duration: Duration(seconds: secs),
          group: true,
        );

    test('reads as a group call', () {
      expect(entry(CallOutcome.answered, secs: 192).label, 'Group call · 3:12');
      expect(
        entry(CallOutcome.declined, out: true).label,
        'Group call declined',
      );
      expect(entry(CallOutcome.cancelled).label, 'Cancelled group call');
      expect(entry(CallOutcome.failed).label, "Group call · Couldn't connect");
    });

    test('is kept in the database row and read back', () {
      final row = entry(CallOutcome.answered, secs: 5).toRow();
      expect(row['group_call'], 1);
      expect(CallLogEntry.fromRow(row).group, isTrue);
      row['group_call'] = 0;
      expect(CallLogEntry.fromRow(row).group, isFalse);
    });

    test('a direct call is still not a group call', () {
      final e = CallLogEntry(
        id: 'y',
        chatId: 'u',
        outgoing: true,
        outcome: CallOutcome.answered,
        startedAt: DateTime(2026),
        video: true,
      );
      expect(e.group, isFalse);
      expect(e.label, startsWith('Video call'));
    });

    testWidgets('shows in a chat like any call', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: AppThemes.getTheme(ThemeType.nebula),
          home: Scaffold(body: CallLogRow(entry: entry(CallOutcome.missed))),
        ),
      );
      expect(find.text('Missed group call'), findsOneWidget);
    });
  });

  group('the join bar', () {
    Future<void> show(
      WidgetTester tester,
      GroupHarness h,
      List<String> joined,
    ) => tester.pumpWidget(
      MaterialApp(
        theme: AppThemes.getTheme(ThemeType.nebula),
        home: Scaffold(
          body: GroupCallBar(
            groupId: 'G1',
            calls: h.call,
            onJoin: () => joined.add('join'),
          ),
        ),
      ),
    );

    testWidgets('is empty when no call is going', (tester) async {
      final h = GroupHarness();
      await show(tester, h, []);
      expect(find.text('A group call is going'), findsNothing);
    });

    testWidgets('offers to join a call going in the group', (tester) async {
      final h = GroupHarness();
      final joined = <String>[];
      await show(tester, h, joined);
      await tester.runAsync(() => h.ring('c1', group: 'g1'));
      await tester.pump();
      expect(find.text('A group call is going'), findsOneWidget);
      expect(
        find.bySemanticsLabel('A group call is going. Join'),
        findsOneWidget,
      );
      await tester.tap(find.text('Join'));
      expect(joined, ['join']);
    });

    testWidgets('is not shown for a call in another group', (tester) async {
      final h = GroupHarness();
      await show(tester, h, []);
      await tester.runAsync(() => h.ring('c1', group: 'other'));
      await tester.pump();
      expect(find.text('A group call is going'), findsNothing);
    });

    testWidgets('is gone once we are in the call, and when it ends', (
      tester,
    ) async {
      final h = GroupHarness();
      await show(tester, h, []);
      await tester.runAsync(() => h.ring('c1', group: 'g1'));
      await tester.pump();
      expect(find.text('A group call is going'), findsOneWidget);
      h.call.decline();
      await tester.pump();
      expect(
        find.text('A group call is going'),
        findsOneWidget,
        reason: 'still going',
      );

      await tester.runAsync(() => h.call.joinIn('g1', 'Trek'));
      await tester.pump();
      expect(find.text('A group call is going'), findsNothing);

      await tester.runAsync(() => h.call.leave());
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 120)),
      );
      await tester.pump();
      expect(find.text('A group call is going'), findsOneWidget);
      await tester.runAsync(
        () => h.receive({
          'type': 'group_call_ended',
          'call_id': 'c1',
          'group_id': 'g1',
        }),
      );
      await tester.pump();
      expect(find.text('A group call is going'), findsNothing);
    });
  });
}
