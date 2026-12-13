import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile/controllers/call/group_call_controller.dart';
import 'package:mobile/controllers/chat/inbox_controller.dart';
import 'package:mobile/models/inbox_item.dart';
import 'package:mobile/pages/call/call_history_page.dart';
import 'package:mobile/services/calls/call_log.dart';
import 'package:mobile/themes/app_themes.dart';
import 'package:provider/provider.dart';

import 'chat_harness.dart';
import 'group_call_fakes.dart';

CallLogEntry call(
  String id,
  String chat,
  DateTime at, {
  bool outgoing = true,
  CallOutcome outcome = CallOutcome.answered,
  int seconds = 0,
}) => CallLogEntry(
  id: id,
  chatId: chat,
  outgoing: outgoing,
  outcome: outcome,
  startedAt: at,
  duration: Duration(seconds: seconds),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(mockPlatformChannels);

  final noon = DateTime(2026, 12, 6, 12);

  group('the list of recent calls', () {
    test('has the calls of every chat, newest first', () {
      final log = CallLog();
      log.debugSet('ann', [
        call('a1', 'ann', noon.subtract(const Duration(days: 2))),
        call('a2', 'ann', noon.subtract(const Duration(hours: 1))),
      ]);
      log.debugSet('bob', [
        call('b1', 'bob', noon.subtract(const Duration(days: 1))),
      ]);
      expect(log.recent().map((c) => c.id), ['a2', 'b1', 'a1']);
    });

    test('is cut to the limit, keeping the newest', () {
      final log = CallLog();
      log.debugSet('ann', [
        for (var i = 0; i < 10; i++)
          call('c$i', 'ann', noon.add(Duration(minutes: i))),
      ]);
      expect(log.recent(limit: 3).map((c) => c.id), ['c9', 'c8', 'c7']);
      expect(CallLog().recent(), isEmpty);
    });
  });

  group('when a call happened', () {
    test('is a time today, then a word, then a date', () {
      expect(
        callTimeLabel(DateTime(2026, 12, 6, 9, 30), noon),
        contains('9:30'),
      );
      expect(callTimeLabel(DateTime(2026, 12, 5, 23), noon), 'Yesterday');
      expect(callTimeLabel(DateTime(2026, 12, 3, 8), noon), 'Thursday');
      expect(callTimeLabel(DateTime(2026, 11, 20, 8), noon), 'Nov 20, 2026');
    });

    test('yesterday is by the calendar, not 24 hours', () {
      expect(
        callTimeLabel(
          DateTime(2026, 12, 5, 23, 59),
          DateTime(2026, 12, 6, 0, 1),
        ),
        'Yesterday',
      );
    });
  });

  group('the page', () {
    late CallLog log;
    final called = <String>[];

    Future<void> show(WidgetTester tester) async {
      tester.view.devicePixelRatio = 3;
      tester.view.physicalSize = const Size(390, 844) * 3;
      addTearDown(tester.view.reset);
      final inbox = InboxController()
        ..hasLoadedOnce = true
        ..inbox = [
          InboxItem(
            id: 'ann',
            title: 'Ann',
            lastMessage: '',
            timestamp: noon,
            isGroup: false,
            isRead: true,
          ),
          InboxItem(
            id: 'trek',
            title: 'Weekend Trek',
            lastMessage: '',
            timestamp: noon,
            isGroup: true,
            isRead: true,
          ),
        ];
      await tester.pumpWidget(
        ChangeNotifierProvider.value(
          value: inbox,
          child: MaterialApp(
            theme: AppThemes.getTheme(ThemeType.frost),
            home: CallHistoryPage(
              log: log,
              loadFromDatabase: false,
              onCall: (id, name) async {
                called.add('$id/$name');
                return null;
              },
            ),
          ),
        ),
      );
      await tester.pump();
    }

    setUp(() {
      log = CallLog();
      called.clear();
    });

    testWidgets('shows a group call under the group, and joins it', (
      tester,
    ) async {
      final g = GroupHarness();
      GroupCallController.instance = g.call;
      addTearDown(() => GroupCallController.instance = null);
      log.debugSet('trek', [
        CallLogEntry(
          id: 'g1',
          chatId: 'trek',
          outgoing: false,
          outcome: CallOutcome.missed,
          startedAt: DateTime.now().subtract(const Duration(hours: 1)),
          group: true,
        ),
      ]);
      await show(tester);
      expect(find.text('Weekend Trek'), findsOneWidget);
      expect(find.text('Missed group call'), findsOneWidget);

      await tester.tap(find.text('Weekend Trek'));
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(called, isEmpty, reason: 'not a one-to-one call');
      expect(g.sentOf('group_call_start').single['group_id'], 'trek');
      await tester.runAsync(() => g.call.leave());
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 120)),
      );
      await tester.pump(const Duration(milliseconds: 500));
    });

    testWidgets('says so when there are no calls', (tester) async {
      await show(tester);
      expect(find.text('No calls yet'), findsOne);
    });

    testWidgets('shows who, what happened and how long', (tester) async {
      final now = DateTime.now();
      log.debugSet('ann', [
        call('1', 'ann', now.subtract(const Duration(hours: 1)), seconds: 192),
        call(
          '2',
          'ann',
          now.subtract(const Duration(hours: 2)),
          outgoing: false,
          outcome: CallOutcome.missed,
        ),
      ]);
      await show(tester);
      expect(find.text('Ann'), findsNWidgets(2));
      expect(find.text('Voice call · 3:12'), findsOne);
      expect(find.text('Missed voice call'), findsOne);
      expect(find.byIcon(Icons.call_missed_rounded), findsOne);
      expect(find.byIcon(Icons.call_made_rounded), findsOne);
      // Only the missed call's name is red.
      final error = Theme.of(
        tester.element(find.byType(CallHistoryPage)),
      ).colorScheme.error;
      final reds = tester
          .widgetList<Text>(find.text('Ann'))
          .where((t) => t.style?.color == error);
      expect(reds.length, 1);
    });

    testWidgets('a person who is not in the chat list is still shown', (
      tester,
    ) async {
      log.debugSet('stranger', [call('1', 'stranger', noon)]);
      await show(tester);
      expect(find.text('Unknown'), findsOne);
    });

    testWidgets('tapping a call calls that person back', (tester) async {
      log.debugSet('ann', [call('1', 'ann', noon)]);
      await show(tester);
      await tester.tap(find.text('Ann'));
      await tester.pump();
      expect(called, ['ann/Ann']);
    });

    testWidgets('clearing asks first and then empties the list', (
      tester,
    ) async {
      log.debugSet('ann', [call('1', 'ann', noon)]);
      await show(tester);
      await tester.tap(find.byTooltip('More'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Clear call history'));
      await tester.pumpAndSettle();
      expect(find.text('Clear call history?'), findsOne);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(log.recent(), isNotEmpty, reason: 'cancelling keeps the calls');

      await tester.tap(find.byTooltip('More'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Clear call history'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Clear'));
      await tester.pumpAndSettle();
      expect(log.recent(), isEmpty);
      expect(find.text('No calls yet'), findsOne);
    });
  });
}
