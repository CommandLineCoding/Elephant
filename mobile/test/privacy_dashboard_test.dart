import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile/pages/settings/privacy_dashboard.dart';
import 'package:mobile/services/chat_privacy.dart';
import 'package:mobile/services/privacy_dashboard.dart';
import 'package:mobile/services/privacy_presets.dart';
import 'package:mobile/services/privacy_settings.dart';
import 'package:mobile/themes/app_themes.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'chat_harness.dart';

/// A server that keeps the global settings in memory and can be told to fail.
class FakePrivacyApi implements PrivacyApi {
  final List<Map<String, dynamic>> saved = [];
  String? failOn;

  @override
  Future<Map<String, dynamic>> load() async => {};

  @override
  Future<Map<String, dynamic>> save(Map<String, dynamic> change) async {
    saved.add(change);
    if (failOn != null && change.containsKey(failOn)) {
      throw StateError('offline');
    }
    return change;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(mockPlatformChannels);

  late FakePrivacyApi api;
  late PrivacySettings settings;
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    api = FakePrivacyApi();
    settings = PrivacySettings(api: api);
    PrivacySettings.instance = settings;
    ChatPrivacy.instance = ChatPrivacy(api: _NoChatPrivacy());
  });

  group('presets', () {
    test(
      'standard is the default choices and strict is the locked-down ones',
      () {
        expect(PrivacyPreset.standard.online, Audience.contacts);
        expect(PrivacyPreset.standard.readReceipts, isTrue);
        expect(PrivacyPreset.standard.groupAdds, Audience.everyone);
        expect(PrivacyPreset.strict.online, Audience.nobody);
        expect(PrivacyPreset.strict.readReceipts, isFalse);
        expect(PrivacyPreset.strict.groupAdds, Audience.contacts);
      },
    );

    test('applying one saves only what changes', () async {
      settings.onlineStatus = Audience.contacts;
      settings.readReceipts = true;
      settings.groupAdds = Audience.everyone;
      expect(await applyPrivacyPreset(PrivacyPreset.strict, settings), isNull);
      expect(api.saved.length, 3, reason: 'all three differ from the defaults');
      expect(settings.onlineStatus, Audience.nobody);
      expect(settings.readReceipts, isFalse);
      expect(settings.groupAdds, Audience.contacts);

      api.saved.clear();
      expect(await applyPrivacyPreset(PrivacyPreset.strict, settings), isNull);
      expect(api.saved, isEmpty, reason: 'nothing to change the second time');
    });

    test(
      'a failure stops and says why, keeping what was saved before it',
      () async {
        api.failOn = 'read_receipts';
        final error = await applyPrivacyPreset(PrivacyPreset.strict, settings);
        expect(error, isNotNull);
        expect(
          settings.onlineStatus,
          Audience.nobody,
          reason: 'saved before the failure',
        );
        expect(
          api.saved.last.containsKey('group_adds'),
          isFalse,
          reason: 'nothing after the failure is tried',
        );
      },
    );
  });

  group('the dashboard sentences', () {
    test('say what is true now, in plain words', () {
      settings.onlineStatus = Audience.nobody;
      settings.readReceipts = false;
      settings.groupAdds = Audience.contacts;
      final lines = {
        for (final l in privacyDashboardLines(
          settings: settings,
          chatsWithOwnChoices: 2,
          blocked: 1,
        ))
          l.title: l.sentence,
      };
      expect(lines['Online status'], 'Nobody can see that you are online.');
      expect(
        lines['Read receipts'],
        'Nobody sees when you have read their messages.',
      );
      expect(
        lines['Groups'],
        'Only people you chat with can add you to a group.',
      );
      expect(lines['Per person'], '2 people have their own choices.');
      expect(lines['Blocked'], 'You have blocked one person.');
    });

    test('says receipts are seen when they are on', () {
      settings.readReceipts = true;
      final receipts = privacyDashboardLines(
        settings: settings,
        chatsWithOwnChoices: 0,
        blocked: 0,
      ).firstWhere((l) => l.title == 'Read receipts');
      expect(
        receipts.sentence,
        'People you message see when you have read their messages.',
      );
    });

    test('says when group messages are end-to-end encrypted', () {
      final messages = privacyDashboardLines(
        settings: settings,
        chatsWithOwnChoices: 0,
        blocked: 0,
      ).firstWhere((l) => l.title == 'Messages');
      expect(messages.sentence, contains('Group messages are too'));
      expect(messages.sentence, contains('latest Elephant'));
    });

    test('counts zero and one without a plural', () {
      final none = privacyDashboardLines(
        settings: settings,
        chatsWithOwnChoices: 0,
        blocked: 0,
      );
      expect(
        none.firstWhere((l) => l.title == 'Per person').sentence,
        'Everyone follows these settings. No one has their own.',
      );
      expect(
        none.firstWhere((l) => l.title == 'Blocked').sentence,
        'You have not blocked anyone.',
      );
    });
  });

  group('the screens', () {
    Future<void> show(WidgetTester tester, Widget page) async {
      tester.view.devicePixelRatio = 3;
      tester.view.physicalSize = const Size(390, 844) * 3;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MaterialApp(theme: AppThemes.getTheme(ThemeType.frost), home: page),
      );
      await tester.pump(const Duration(milliseconds: 200));
    }

    testWidgets('the dashboard shows the sentences and the presets', (
      tester,
    ) async {
      await show(tester, const PrivacyDashboardPage());
      expect(find.text('Online status'), findsOne);
      expect(
        find.text('Only people you chat with can see that you are online.'),
        findsOne,
      );
      await tester.scrollUntilVisible(
        find.text('Run the privacy checkup'),
        200,
        scrollable: find.byType(Scrollable).first,
      );
      expect(find.text('Standard'), findsOne);
      expect(find.text('Strict'), findsOne);
      expect(find.text('Run the privacy checkup'), findsOne);
    });

    testWidgets('strict asks first, and cancelling changes nothing', (
      tester,
    ) async {
      await show(tester, const PrivacyDashboardPage());
      await tester.drag(find.byType(ListView), const Offset(0, -700));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Use').last);
      await tester.pumpAndSettle();
      expect(find.text('Use Strict?'), findsOne);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(api.saved, isEmpty);
      expect(settings.onlineStatus, Audience.contacts);
    });

    testWidgets('the checkup saves the three answers together', (tester) async {
      await show(tester, const PrivacyCheckupPage());
      await tester.tap(find.text('Nobody').first);
      await tester.pump();
      await tester.tap(find.text('No'));
      await tester.pump();
      await tester.scrollUntilVisible(
        find.text('Save my choices'),
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.tap(find.text('Save my choices'));
      await tester.pumpAndSettle();
      expect(settings.onlineStatus, Audience.nobody);
      expect(settings.readReceipts, isFalse);
      expect(settings.groupAdds, Audience.everyone, reason: 'left as it was');
      expect(api.saved, [
        {'online_status': 'nobody'},
        {'read_receipts': false},
      ]);
    });
  });
}

class _NoChatPrivacy extends ChatPrivacyApi {
  @override
  Future<List<Map<String, dynamic>>> list() async => [];
  @override
  Future<void> save(String userId, ChatPrivacyOverride override) async {}
  @override
  Future<void> remove(String userId) async {}
}
