import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile/controllers/auth_state.dart';
import 'package:mobile/controllers/call/call_controller.dart';
import 'package:mobile/controllers/call/group_call_controller.dart';
import 'package:mobile/l10n/l10n.dart';
import 'package:mobile/pages/call/group_call_page.dart';
import 'package:mobile/controllers/chat/active_chat_controller.dart';
import 'package:mobile/controllers/chat/chat_connection_controller.dart';
import 'package:mobile/controllers/chat/chat_search_controller.dart';
import 'package:mobile/controllers/chat/group_details_controller.dart';
import 'package:mobile/controllers/chat/inbox_controller.dart';
import 'package:mobile/pages/call/call_page.dart';
import 'package:mobile/pages/chat/chat_page.dart';
import 'package:mobile/providers/group_controller_provider.dart';
import 'package:mobile/services/blocked_users.dart';
import 'package:mobile/services/calls/call_log.dart';
import 'package:mobile/services/calls/call_media.dart';
import 'package:mobile/services/calls/call_wiring.dart';
import 'package:mobile/services/chat/chat_event_handler.dart';
import 'package:mobile/themes/app_themes.dart';
import 'package:mobile/themes/theme_provider.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'call_fakes.dart';
import 'group_call_fakes.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    SharedPreferences.setMockInitialValues({});
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    for (final name in [
      'com.llfbandit.app_links/messages',
      'com.llfbandit.app_links/events',
      'dev.fluttercommunity.plus/connectivity',
      'dev.fluttercommunity.plus/connectivity_status',
      'plugins.it_nomads.com/flutter_secure_storage',
    ]) {
      messenger.setMockMethodCallHandler(MethodChannel(name), (call) async {
        if (call.method == 'check') return 'wifi';
        return null;
      });
    }
  });

  tearDown(() {
    GroupCallController.instance = null;
    CallController.instance = null;
    BlockedUsers.instance.clear();
    CallLog.instance.clear();
  });

  Widget callScreen(CallController call) => MaterialApp(
    localizationsDelegates: AppLocalizations.localizationsDelegates,
    theme: AppThemes.getTheme(ThemeType.nebula),
    home: Builder(
      builder: (context) => Scaffold(
        body: TextButton(
          onPressed: () => Navigator.of(context).push(CallPage.route(call)),
          child: const Text('open'),
        ),
      ),
    ),
  );

  group('call screen', () {
    testWidgets('an incoming call can be accepted', (tester) async {
      final h = Harness();
      await tester.pumpWidget(callScreen(h.call));
      await tester.runAsync(h.incoming);
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();

      expect(find.text('Name of bob'), findsOneWidget);
      expect(find.text('Incoming voice call'), findsOneWidget);
      // It can be answered without unlocking the phone.
      expect(h.sounds.calls, contains('overLockScreen true'));
      expect(find.text('End-to-end encrypted'), findsOneWidget);

      await tester.tap(find.bySemanticsLabel('Accept'));
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pump();
      expect(h.call.phase, CallPhase.connecting);
      expect(find.text('Connecting…'), findsOneWidget);
      expect(find.bySemanticsLabel('Mute'), findsOneWidget);
      expect(find.bySemanticsLabel('End call'), findsOneWidget);

      h.call.hangUp();
      await tester.pump(const Duration(milliseconds: 100));
      await tester.pumpAndSettle();
    });

    testWidgets('declining closes the screen', (tester) async {
      final h = Harness();
      await tester.pumpWidget(callScreen(h.call));
      await tester.runAsync(h.incoming);
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();

      await tester.tap(find.bySemanticsLabel('Decline'));
      await tester.pump();
      expect(find.text('Declined'), findsOneWidget);
      expect(h.lastOf('call_hangup')['reason'], 'declined');

      // "Declined" shows briefly, then the screen goes.
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 80)),
      );
      await tester.pumpAndSettle();
      expect(find.byType(CallPage), findsNothing);
      expect(find.text('open'), findsOneWidget);
      // Closed, it goes back behind the lock screen.
      expect(h.sounds.calls.last, 'overLockScreen false');
    });

    testWidgets('in a call: timer, mute, speaker, hang up', (tester) async {
      final h = Harness();
      await tester.pumpWidget(callScreen(h.call));
      await tester.runAsync(() async {
        await h.incoming();
        await h.call.accept();
      });
      h.media.onState!(MediaState.connected);
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();

      expect(find.text('0:00'), findsOneWidget);
      await tester.tap(find.bySemanticsLabel('Mute'));
      await tester.pump();
      expect(h.media.muted, isTrue);
      expect(find.bySemanticsLabel('Unmute'), findsOneWidget);

      await tester.tap(find.bySemanticsLabel('Speaker'));
      await tester.pump();
      expect(find.bySemanticsLabel('Speaker on'), findsOneWidget);

      await tester.tap(find.bySemanticsLabel('End call'));
      await tester.pump();
      expect(find.text('Call ended'), findsOneWidget);
      expect(h.lastOf('call_hangup')['reason'], 'ended');
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 80)),
      );
      await tester.pumpAndSettle();
      expect(find.byType(CallPage), findsNothing);
    });

    testWidgets('a call that fails to start closes the screen', (tester) async {
      final h = Harness()..servers = null;
      await tester.pumpWidget(callScreen(h.call));
      await tester.runAsync(() => h.call.call('bob', 'Bob'));
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      expect(find.byType(CallPage), findsNothing);
    });
  });

  group('in a chat', () {
    Future<void> showChat(WidgetTester tester, {bool isGroup = false}) async {
      final inbox = InboxController()..hasLoadedOnce = true;
      final chat = ActiveChatController();
      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider(create: (_) => ThemeProvider()),
            ChangeNotifierProvider(create: (_) => AuthState()),
            ChangeNotifierProvider.value(value: inbox),
            ChangeNotifierProvider.value(value: chat),
            ChangeNotifierProvider(create: (_) => GroupController()),
            ChangeNotifierProvider(create: (_) => ChatSearchController()),
            ChangeNotifierProvider(create: (_) => GroupDetailsController()),
            ChangeNotifierProvider(
              create: (_) => ChatConnectionController(
                eventHandler: ChatEventHandler(
                  inboxController: inbox,
                  activeChatController: chat,
                  currentUserIdProvider: () => 'me',
                ),
              ),
            ),
          ],
          child: MaterialApp(
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            theme: AppThemes.getTheme(ThemeType.frost),
            home: ChatPage(
              chatUserId: 'u-bob',
              displayName: 'Bob',
              username: 'bob.1234',
              isGroup: isGroup,
            ),
          ),
        ),
      );
      await tester.pump(const Duration(seconds: 1));
    }

    testWidgets('a direct chat has a call button', (tester) async {
      await showChat(tester);
      expect(find.byTooltip('Voice call'), findsOneWidget);
    });

    testWidgets('a group chat has no call button', (tester) async {
      await showChat(tester, isGroup: true);
      expect(find.byTooltip('Voice call'), findsNothing);
    });

    testWidgets(
      'a group chat has a group call button, a direct chat does not',
      (tester) async {
        final g = GroupHarness();
        GroupCallController.instance = g.call;
        await showChat(tester, isGroup: true);
        expect(find.byTooltip('Group call'), findsOneWidget);
        expect(find.byTooltip('Voice call'), findsNothing);

        await showChat(tester);
        expect(find.byTooltip('Group call'), findsNothing);
      },
    );

    testWidgets(
      'a group chat shows no group call button where there are no group calls',
      (tester) async {
        GroupCallController.instance = null;
        await showChat(tester, isGroup: true);
        expect(find.byTooltip('Group call'), findsNothing);
        expect(find.byTooltip('Join group call'), findsNothing);
      },
    );

    testWidgets('the group call button starts a call and opens its screen', (
      tester,
    ) async {
      final g = GroupHarness();
      GroupCallController.instance = g.call;
      await showChat(tester, isGroup: true);
      await tester.tap(find.byTooltip('Group call'));
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.byType(GroupCallPage), findsOneWidget);
      final start = g.sentOf('group_call_start').single;
      expect(
        start['group_id'],
        'u-bob',
        reason: 'the chat the screen was opened for',
      );
      await tester.runAsync(() => g.call.leave());
      await tester.pump(const Duration(milliseconds: 100));
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 120)),
      );
      await tester.pump(const Duration(milliseconds: 500));
    });

    testWidgets('with a call going in the group, the button joins it', (
      tester,
    ) async {
      final g = GroupHarness();
      GroupCallController.instance = g.call;
      await tester.runAsync(() => g.ring('c7', group: 'u-bob'));
      // The ring is turned down here, as a person busy elsewhere would.
      g.call.decline();
      await showChat(tester, isGroup: true);
      expect(find.byTooltip('Join group call'), findsOneWidget);
      expect(find.byTooltip('Group call'), findsNothing);

      await tester.tap(find.byTooltip('Join group call'));
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(g.sentOf('group_call_join').single['call_id'], 'c7');
      expect(g.sentOf('group_call_start'), isEmpty);
      await tester.runAsync(() => g.call.leave());
      await tester.pump(const Duration(milliseconds: 100));
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 120)),
      );
      await tester.pump(const Duration(milliseconds: 500));
    });

    testWidgets('a group chat offers to join a call that is going', (
      tester,
    ) async {
      final g = GroupHarness();
      GroupCallController.instance = g.call;
      await tester.runAsync(() => g.ring('c7', group: 'u-bob'));
      g.call.decline();
      await showChat(tester, isGroup: true);
      expect(find.text('A group call is going'), findsOneWidget);

      await tester.tap(find.text('Join'));
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(g.sentOf('group_call_join').single['call_id'], 'c7');
      await tester.runAsync(() => g.call.leave());
      await tester.pump(const Duration(milliseconds: 100));
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 120)),
      );
      await tester.pump(const Duration(milliseconds: 500));
    });

    testWidgets('a group chat has no join bar when no call is going', (
      tester,
    ) async {
      GroupCallController.instance = GroupHarness().call;
      await showChat(tester, isGroup: true);
      expect(find.text('A group call is going'), findsNothing);
    });

    testWidgets('group calls show in the group chat', (tester) async {
      CallLog.instance.debugSet('u-bob', [
        CallLogEntry(
          id: 'g1',
          chatId: 'u-bob',
          outgoing: true,
          outcome: CallOutcome.answered,
          startedAt: DateTime.now().subtract(const Duration(minutes: 2)),
          duration: const Duration(seconds: 75),
          group: true,
        ),
      ]);
      await showChat(tester, isGroup: true);
      expect(find.text('Group call · 1:15'), findsOneWidget);
    });

    testWidgets('tapping a group call in the chat starts a group call', (
      tester,
    ) async {
      final g = GroupHarness();
      GroupCallController.instance = g.call;
      CallLog.instance.debugSet('u-bob', [
        CallLogEntry(
          id: 'g1',
          chatId: 'u-bob',
          outgoing: false,
          outcome: CallOutcome.missed,
          startedAt: DateTime.now().subtract(const Duration(minutes: 2)),
          group: true,
        ),
      ]);
      await showChat(tester, isGroup: true);
      await tester.tap(find.text('Missed group call'));
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(g.sentOf('group_call_start'), hasLength(1));
      await tester.runAsync(() => g.call.leave());
      await tester.pump(const Duration(milliseconds: 100));
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 120)),
      );
      await tester.pump(const Duration(milliseconds: 500));
    });

    testWidgets('a direct chat has a video call button too', (tester) async {
      await showChat(tester);
      expect(find.byTooltip('Video call'), findsOneWidget);
    });

    testWidgets('a group chat has no video call button', (tester) async {
      await showChat(tester, isGroup: true);
      expect(find.byTooltip('Video call'), findsNothing);
    });

    testWidgets("you can't video call someone you blocked", (tester) async {
      BlockedUsers.instance.debugSetUsers([
        const BlockedUser(
          id: 'u-bob',
          username: 'bob.1234',
          displayName: 'Bob',
        ),
      ]);
      await showChat(tester);
      expect(find.byTooltip('Video call'), findsNothing);
    });

    testWidgets('video calling starts a call with video', (tester) async {
      final h = Harness();
      CallController.instance = h.call;
      await showChat(tester);
      await tester.tap(find.byTooltip('Video call'));
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.byType(CallPage), findsOneWidget);
      expect(h.call.video, isTrue);
      expect(h.media.openedWithVideo, isTrue);
      h.call.hangUp();
      await tester.pump(const Duration(milliseconds: 100));
      await tester.pump(const Duration(milliseconds: 500));
    });

    testWidgets('voice calling starts a call without video', (tester) async {
      final h = Harness();
      CallController.instance = h.call;
      await showChat(tester);
      await tester.tap(find.byTooltip('Voice call'));
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(h.call.video, isFalse);
      h.call.hangUp();
      await tester.pump(const Duration(milliseconds: 100));
      await tester.pump(const Duration(milliseconds: 500));
    });

    testWidgets("you can't call someone you blocked", (tester) async {
      BlockedUsers.instance.debugSetUsers([
        const BlockedUser(
          id: 'u-bob',
          username: 'bob.1234',
          displayName: 'Bob',
        ),
      ]);
      await showChat(tester);
      expect(find.byTooltip('Voice call'), findsNothing);
    });

    testWidgets('calling opens the call screen', (tester) async {
      final h = Harness();
      CallController.instance = h.call;
      await showChat(tester);
      await tester.tap(find.byTooltip('Voice call'));
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.byType(CallPage), findsOneWidget);
      expect(find.text('Calling…'), findsOneWidget);
      expect(h.lastOf('call_offer')['receiver_id'], 'u-bob');
      h.call.hangUp();
      await tester.pump(const Duration(milliseconds: 100));
      await tester.pump(const Duration(milliseconds: 500));
      expect(find.byType(CallPage), findsNothing);
    });

    testWidgets('calls show in the chat', (tester) async {
      CallLog.instance.debugSet('u-bob', [
        CallLogEntry(
          id: 'c1',
          chatId: 'u-bob',
          outgoing: false,
          outcome: CallOutcome.missed,
          startedAt: DateTime.now().subtract(const Duration(minutes: 5)),
        ),
        CallLogEntry(
          id: 'c2',
          chatId: 'u-bob',
          outgoing: true,
          outcome: CallOutcome.answered,
          startedAt: DateTime.now().subtract(const Duration(minutes: 2)),
          duration: const Duration(seconds: 75),
        ),
      ]);
      await showChat(tester);
      expect(find.text('Missed voice call'), findsOneWidget);
      expect(find.text('Voice call · 1:15'), findsOneWidget);
    });
  });

  test("deleting a chat forgets its calls", () async {
    CallLog.instance.debugSet('u-bob', [
      CallLogEntry(
        id: 'c1',
        chatId: 'u-bob',
        outgoing: true,
        outcome: CallOutcome.cancelled,
        startedAt: DateTime(2026),
      ),
    ]);
    // The database isn't available in tests; the calls go from memory first.
    InboxController().removeChat('u-bob').ignore();
    expect(CallLog.instance.entriesFor('u-bob'), isEmpty);
  });

  group('decrypting call setup', () {
    test('refuses anything sent in the clear', () async {
      expect(
        await decryptCallSignal('bob', '{"sdp":"v=0","type":"offer"}'),
        isNull,
      );
      expect(
        await decryptCallSignal(
          'bob',
          '{"type":0,"ciphertext":"{\\"sdp\\":1}"}',
        ),
        isNull,
      );
    });
  });
}
