import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile/controllers/call/group_call_controller.dart';
import 'package:mobile/pages/call/group_call_page.dart';
import 'package:mobile/services/calls/call_media.dart';
import 'package:mobile/themes/app_themes.dart';

import 'group_call_fakes.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Widget screen(GroupCallController call) => MaterialApp(
    theme: AppThemes.getTheme(ThemeType.nebula),
    home: Builder(
      builder: (context) => Scaffold(
        body: TextButton(
          onPressed: () =>
              Navigator.of(context).push(GroupCallPage.route(call)),
          child: const Text('open'),
        ),
      ),
    ),
  );

  Future<void> open(WidgetTester tester, GroupHarness h) async {
    await tester.pumpWidget(screen(h.call));
    await tester.tap(find.text('open'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
  }

  Future<void> run(WidgetTester tester, Future<void> Function() action) async {
    await tester.runAsync(action);
    await tester.pump();
  }

  group('a ringing call', () {
    testWidgets('says who started it and can be joined', (tester) async {
      final h = GroupHarness();
      await tester.pumpWidget(screen(h.call));
      await run(tester, () => h.ring('c1'));
      await run(
        tester,
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.tap(find.text('open'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));

      expect(find.text('Name of bob started a group call'), findsOneWidget);
      expect(find.text('End-to-end encrypted'), findsOneWidget);
      expect(find.bySemanticsLabel('Join'), findsOneWidget);
      expect(find.bySemanticsLabel('Decline'), findsOneWidget);
      expect(h.sounds.calls, contains('overLockScreen true'));

      await tester.tap(find.bySemanticsLabel('Join'));
      await run(tester, () => Future<void>.delayed(Duration.zero));
      expect(h.sentOf('group_call_join').single['call_id'], 'c1');
      expect(find.text('Connecting…'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('declining closes the screen', (tester) async {
      final h = GroupHarness();
      await tester.pumpWidget(screen(h.call));
      await run(tester, () => h.ring('c1'));
      await tester.tap(find.text('open'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.tap(find.bySemanticsLabel('Decline'));
      await tester.pump();
      await tester.pumpAndSettle();
      expect(find.byType(GroupCallPage), findsNothing);
      expect(h.call.phase, GroupCallPhase.idle);
    });

    testWidgets('the call ending while it rings closes the screen', (
      tester,
    ) async {
      final h = GroupHarness();
      await tester.pumpWidget(screen(h.call));
      await run(tester, () => h.ring('c1'));
      await tester.tap(find.text('open'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await run(
        tester,
        () => h.receive({
          'type': 'group_call_ended',
          'call_id': 'c1',
          'group_id': 'g1',
        }),
      );
      await tester.pumpAndSettle();
      expect(find.byType(GroupCallPage), findsNothing);
    });
  });

  group('a call we are in', () {
    Future<GroupHarness> inCall(WidgetTester tester) async {
      final h = GroupHarness();
      await run(tester, () => h.started());
      await open(tester, h);
      return h;
    }

    testWidgets('waits for others at first, with only us in it', (
      tester,
    ) async {
      final h = await inCall(tester);
      expect(find.text('Waiting for others…'), findsOneWidget);
      expect(find.text('You'), findsOneWidget);
      expect(
        find.text('Trek'),
        findsOneWidget,
        reason: 'the group is the title',
      );
      h.call.leave();
      await tester.pump(const Duration(milliseconds: 200));
      await tester.pumpAndSettle();
    });

    testWidgets('shows each person and how their connection is going', (
      tester,
    ) async {
      final h = await inCall(tester);
      final id = h.call.callId!;
      await run(tester, () async {
        await h.signal(id, 'bob', {'k': 'offer', 'sdp': 'O'});
        await h.signal(id, 'carol', {'k': 'offer', 'sdp': 'O'});
        await Future<void>.delayed(const Duration(milliseconds: 20));
      });
      expect(find.text('Name of bob'), findsOneWidget);
      expect(find.text('Name of carol'), findsOneWidget);
      expect(find.text('Connecting…'), findsNWidgets(2));

      h.medias[0].onState!(MediaState.connected);
      h.medias[1].onState!(MediaState.failed);
      await tester.pump();
      expect(find.text("Couldn't connect"), findsOneWidget);
      expect(find.text('Connecting…'), findsNothing);
      expect(
        find.bySemanticsLabel('Name of carol, Couldn\'t connect'),
        findsOneWidget,
      );
      h.call.leave();
      await tester.pump(const Duration(milliseconds: 200));
      await tester.pumpAndSettle();
    });

    testWidgets('mute and speaker buttons change', (tester) async {
      final h = await inCall(tester);
      await tester.tap(find.bySemanticsLabel('Mute'));
      await tester.pump();
      expect(h.call.muted, isTrue);
      expect(find.bySemanticsLabel('Unmute'), findsOneWidget);
      expect(find.text('Muted'), findsOneWidget);

      expect(find.bySemanticsLabel('Speaker on'), findsOneWidget);
      await tester.tap(find.bySemanticsLabel('Speaker on'));
      await tester.pump();
      expect(h.call.speaker, isFalse);
      expect(find.bySemanticsLabel('Speaker'), findsOneWidget);
      h.call.leave();
      await tester.pump(const Duration(milliseconds: 200));
      await tester.pumpAndSettle();
    });

    testWidgets('leaving closes the screen', (tester) async {
      final h = await inCall(tester);
      await tester.tap(find.bySemanticsLabel('Leave'));
      await tester.pump();
      expect(find.text('You left the call'), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 100));
      await tester.pumpAndSettle();
      expect(find.byType(GroupCallPage), findsNothing);
      expect(h.sentOf('group_call_leave'), isNotEmpty);
    });

    testWidgets('the call ending shows why, then closes', (tester) async {
      final h = await inCall(tester);
      await run(
        tester,
        () => h.receive({
          'type': 'group_call_ended',
          'call_id': h.call.callId,
          'group_id': 'g1',
        }),
      );
      expect(find.text('Call ended'), findsOneWidget);
      await run(
        tester,
        () => Future<void>.delayed(const Duration(milliseconds: 120)),
      );
      await tester.pumpAndSettle();
      expect(find.byType(GroupCallPage), findsNothing);
    });

    testWidgets('a refused join says why', (tester) async {
      final h = GroupHarness();
      await tester.pumpWidget(screen(h.call));
      await run(tester, () => h.call.start('g1', 'Trek'));
      await tester.tap(find.text('open'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await run(
        tester,
        () => h.receive({
          'type': 'group_call_hangup',
          'call_id': h.call.callId,
          'reason': 'full',
        }),
      );
      expect(find.text('This call is full (4 people)'), findsOneWidget);
      await run(
        tester,
        () => Future<void>.delayed(const Duration(milliseconds: 120)),
      );
      await tester.pumpAndSettle();
    });
  });
}
