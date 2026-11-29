import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile/services/chat_privacy.dart';
import 'package:mobile/services/privacy_settings.dart';
import 'package:mobile/themes/app_themes.dart';
import 'package:mobile/widgets/chat_privacy_sheet.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'chat_harness.dart';

/// A server that keeps the overrides in memory and can be told to fail.
class FakeChatPrivacyApi implements ChatPrivacyApi {
  final Map<String, Map<String, dynamic>> rows = {};
  final List<String> calls = [];
  bool failSave = false;

  @override
  Future<List<Map<String, dynamic>>> list() async => rows.values.toList();

  @override
  Future<void> save(String userId, ChatPrivacyOverride override) async {
    calls.add('save $userId ${override.toJson()}');
    if (failSave) throw StateError('offline');
    rows[userId] = {'user_id': userId, ...override.toJson()};
  }

  @override
  Future<void> remove(String userId) async {
    calls.add('remove $userId');
    rows.remove(userId);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(mockPlatformChannels);

  late FakeChatPrivacyApi api;
  late ChatPrivacy privacy;
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    api = FakeChatPrivacyApi();
    privacy = ChatPrivacy(api: api);
    ChatPrivacy.instance = privacy;
    PrivacySettings.instance = PrivacySettings();
    PrivacySettings.instance.onlineStatus = Audience.contacts;
    PrivacySettings.instance.readReceipts = true;
  });

  group('the override', () {
    test(
      'reads from JSON and writes back, with nulls meaning "my settings"',
      () {
        final o = ChatPrivacyOverride.fromJson({
          'user_id': 'u1',
          'online_status': 'nobody',
          'read_receipts': null,
          'typing': false,
        });
        expect(o.onlineStatus, Audience.nobody);
        expect(o.readReceipts, isNull);
        expect(o.typing, isFalse);
        expect(o.toJson(), {
          'online_status': 'nobody',
          'read_receipts': null,
          'typing': false,
        });
        expect(const ChatPrivacyOverride().isEmpty, isTrue);
      },
    );

    test('copyWith changes one field and keeps the rest', () {
      final o = const ChatPrivacyOverride(readReceipts: false, typing: true);
      final changed = o.copyWith(onlineStatus: Audience.everyone);
      expect(changed.onlineStatus, Audience.everyone);
      expect(changed.readReceipts, isFalse);
      expect(o.copyWith(readReceipts: null).readReceipts, isNull);
    });
  });

  group('what the person sees', () {
    test('follows the global settings when nothing is set for them', () async {
      await privacy.load();
      final e = privacy.effectiveFor('someone');
      expect(e.online, Audience.contacts);
      expect(e.readReceipts, isTrue);
      expect(e.typing, isTrue);
      expect(e.overridden, isFalse);
    });

    test('an override wins for that person only', () async {
      api.rows['someone'] = {
        'user_id': 'someone',
        'online_status': 'nobody',
        'read_receipts': false,
        'typing': null,
      };
      await privacy.load();
      final e = privacy.effectiveFor('Someone');
      expect(e.online, Audience.nobody);
      expect(e.readReceipts, isFalse);
      expect(e.overridden, isTrue);
      expect(privacy.effectiveFor('other').readReceipts, isTrue);
    });
  });

  group('saving', () {
    test('a change is sent and kept', () async {
      await privacy.load();
      expect(
        await privacy.set(
          'bob',
          const ChatPrivacyOverride(readReceipts: false),
        ),
        isNull,
      );
      expect(privacy.of('bob')!.readReceipts, isFalse);
      expect(api.calls.single, contains('save bob'));
    });

    test('a failed change is undone and says why', () async {
      await privacy.load();
      await privacy.set('bob', const ChatPrivacyOverride(readReceipts: false));
      api.failSave = true;
      final error = await privacy.set(
        'bob',
        const ChatPrivacyOverride(readReceipts: true),
      );
      expect(error, isNotNull);
      expect(
        privacy.of('bob')!.readReceipts,
        isFalse,
        reason: 'the old setting stays',
      );
    });

    test('an empty change removes the override', () async {
      await privacy.load();
      await privacy.set('bob', const ChatPrivacyOverride(typing: false));
      expect(await privacy.set('bob', const ChatPrivacyOverride()), isNull);
      expect(privacy.of('bob'), isNull);
      expect(api.rows, isEmpty);
    });

    test('reset goes back to the global settings', () async {
      await privacy.load();
      await privacy.set('bob', const ChatPrivacyOverride(typing: false));
      await privacy.remove('bob');
      expect(privacy.of('bob'), isNull);
      expect(api.rows, isEmpty);
    });

    test('sign-out forgets them', () async {
      await privacy.load();
      await privacy.set('bob', const ChatPrivacyOverride(typing: false));
      privacy.reset();
      expect(privacy.of('bob'), isNull);
    });
  });

  group('the sheet', () {
    Future<void> showSheetFor(WidgetTester tester) async {
      tester.view.devicePixelRatio = 3;
      tester.view.physicalSize = const Size(390, 844) * 3;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MaterialApp(
          theme: AppThemes.getTheme(ThemeType.frost),
          home: Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                onPressed: () =>
                    showChatPrivacySheet(context, userId: 'bob', name: 'Bob'),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
    }

    testWidgets('names the person and shows the three settings', (
      tester,
    ) async {
      await showSheetFor(tester);
      expect(find.text('What Bob sees'), findsOne);
      expect(find.text('Online status'), findsOne);
      expect(find.text('Read receipts'), findsOne);
      expect(find.text('Typing'), findsOne);
      expect(find.textContaining('My settings (People I chat with)'), findsOne);
      expect(
        find.text('Use my settings for Bob'),
        findsNothing,
        reason: 'nothing to reset yet',
      );
    });

    testWidgets('choosing a value for one person saves it', (tester) async {
      await showSheetFor(tester);
      await tester.tap(find.textContaining('My settings (on)'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Off').last);
      await tester.pumpAndSettle();
      expect(api.calls.single, contains('save bob'));
      expect(api.rows['bob']!['read_receipts'], isFalse);
      expect(find.text('Use my settings for Bob'), findsOne);
    });

    testWidgets('resetting clears them all', (tester) async {
      await privacy.load();
      await privacy.set('bob', const ChatPrivacyOverride(typing: false));
      await showSheetFor(tester);
      await tester.tap(find.text('Use my settings for Bob'));
      await tester.pumpAndSettle();
      expect(privacy.of('bob'), isNull);
    });
  });

  testWidgets('the chat header shows the setting, and opens it', (
    tester,
  ) async {
    await privacy.load();
    await showTestChat(tester, messages: [testMessage('a', 'hi')]);
    expect(find.byTooltip('What u2 sees of you'), findsNothing);
    expect(find.byIcon(Icons.visibility_outlined), findsOne);

    await privacy.set('u2', const ChatPrivacyOverride(typing: false));
    await tester.pump();
    expect(find.byIcon(Icons.visibility_rounded), findsOne);

    await tester.tap(find.byIcon(Icons.visibility_rounded));
    await tester.pumpAndSettle();
    expect(find.textContaining('sees'), findsWidgets);
    expect(find.byType(SnackBar), findsNothing);
  });
}
