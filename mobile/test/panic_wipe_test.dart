import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile/l10n/app_localizations.dart';
import 'package:mobile/pages/settings/privacy_security.dart';
import 'package:mobile/services/app_lock.dart';
import 'package:mobile/services/panic_wipe.dart';
import 'package:mobile/services/privacy_settings.dart';
import 'package:mobile/themes/app_themes.dart';
import 'package:mobile/themes/theme_provider.dart';
import 'package:mobile/widgets/app_lock_gate.dart';
import 'package:mobile/widgets/ui/components.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'chat_harness.dart';

/// Writes down each step of a wipe, in order.
class FakeWiper implements Wiper {
  final List<String> steps = [];

  /// What signing out the other devices does. Defaults to working.
  Future<void> Function() server = () async {};

  bool eraseFails = false;

  @override
  Future<void> signOutOtherDevices() async {
    steps.add('server');
    await server();
  }

  @override
  Future<void> eraseThisDevice() async {
    steps.add('erase');
    if (eraseFails) throw StateError('disk full');
  }

  @override
  Future<void> signOutThisDevice() async => steps.add('sign out');
}

/// A phone whose owner turns the lock on, then fails the prompt, so the lock
/// screen stays up.
class StuckPhone implements Authenticator {
  bool pass = true;

  @override
  Future<bool> isSupported() async => true;

  @override
  Future<bool> authenticate(String reason) async => pass;
}

class QuietServer implements PrivacyApi {
  @override
  Future<Map<String, dynamic>> load() async => {};

  @override
  Future<Map<String, dynamic>> save(Map<String, dynamic> change) async =>
      change;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(mockPlatformChannels);
  setUp(() => SharedPreferences.setMockInitialValues({}));

  group('the setting', () {
    test('is off, and asks first, until the person changes it', () async {
      final panic = PanicWipe();
      await panic.load();
      expect(panic.enabled, isFalse);
      expect(panic.askFirst, isTrue);
      expect(panic.otherDevices, isFalse);
    });

    test('is remembered', () async {
      final panic = PanicWipe();
      await panic.setEnabled(true);
      await panic.setAskFirst(false);
      await panic.setOtherDevices(true);

      final again = PanicWipe();
      await again.load();
      expect(again.enabled, isTrue);
      expect(again.askFirst, isFalse);
      expect(again.otherDevices, isTrue);
    });
  });

  group('wiping', () {
    test('erases this phone, then signs out', () async {
      final wiper = FakeWiper();
      await PanicWipe().wipe(wiper);
      expect(wiper.steps, ['erase', 'sign out']);
    });

    test('signs out the other devices first when asked to', () async {
      final panic = PanicWipe();
      await panic.setOtherDevices(true);
      final wiper = FakeWiper();
      await panic.wipe(wiper);
      expect(wiper.steps, ['server', 'erase', 'sign out']);
    });

    test('erases this phone even if the server says no', () async {
      final panic = PanicWipe();
      await panic.setOtherDevices(true);
      final wiper = FakeWiper()..server = () async => throw Exception('500');
      await panic.wipe(wiper);
      expect(wiper.steps, ['server', 'erase', 'sign out']);
    });

    test('does not wait long for a server that does not answer', () async {
      final panic = PanicWipe(serverWait: const Duration(milliseconds: 50));
      await panic.setOtherDevices(true);
      final never = Completer<void>();
      final wiper = FakeWiper()..server = () => never.future;
      await panic.wipe(wiper).timeout(const Duration(seconds: 2));
      expect(wiper.steps, ['server', 'erase', 'sign out']);
    });

    testWidgets('gives the server two seconds at most', (tester) async {
      final panic = PanicWipe();
      await panic.setOtherDevices(true);
      final wiper = FakeWiper()..server = () => Completer<void>().future;
      unawaited(panic.wipe(wiper));
      await tester.pump(const Duration(milliseconds: 1900));
      expect(wiper.steps, ['server']);
      await tester.pump(const Duration(milliseconds: 100));
      expect(wiper.steps, ['server', 'erase', 'sign out']);
    });

    test('signs out even if erasing fails, and says it failed', () async {
      final wiper = FakeWiper()..eraseFails = true;
      final panic = PanicWipe();
      await expectLater(panic.wipe(wiper), throwsStateError);
      expect(wiper.steps, ['erase', 'sign out']);
      expect(panic.wiping, isFalse);
    });
  });

  group('erasing', () {
    test(
      'every step runs even if one fails, and the first error is thrown',
      () async {
        final ran = <String>[];
        await expectLater(
          runEveryStep([
            () async {
              ran.add('keys');
              throw StateError('keys');
            },
            () async {
              ran.add('chats');
              throw ArgumentError('chats');
            },
            () async => ran.add('account'),
          ]),
          throwsStateError,
        );
        expect(ran, ['keys', 'chats', 'account']);
      },
    );

    AppWiper appWiper(List<String> steps, {bool disconnectFails = false}) =>
        AppWiper(
          otherDevices: () async => steps.add('server'),
          disconnect: () {
            steps.add('disconnect');
            if (disconnectFails) throw StateError('socket');
          },
          erase: () async => steps.add('erase'),
          signOut: () async => steps.add('sign out'),
        );

    test('the connection is cut before anything is erased', () async {
      final steps = <String>[];
      final panic = PanicWipe();
      await panic.setOtherDevices(true);
      await panic.wipe(appWiper(steps));
      expect(steps, ['server', 'disconnect', 'erase', 'sign out']);
    });

    test('erases even if cutting the connection fails', () async {
      final steps = <String>[];
      await expectLater(
        PanicWipe().wipe(appWiper(steps, disconnectFails: true)),
        throwsStateError,
      );
      expect(steps, ['disconnect', 'erase', 'sign out']);
    });

    test('signs out even if erasing never finishes', () async {
      final panic = PanicWipe(eraseWait: const Duration(milliseconds: 50));
      final steps = <String>[];
      final wiper = AppWiper(
        otherDevices: () async {},
        disconnect: () {},
        erase: () => Completer<void>().future,
        signOut: () async => steps.add('sign out'),
      );
      await expectLater(
        panic.wipe(wiper).timeout(const Duration(seconds: 2)),
        throwsA(isA<TimeoutException>()),
      );
      expect(steps, ['sign out']);
      expect(panic.wiping, isFalse);
    });
  });

  group('the lock screen', () {
    Future<({PanicWipe panic, List<String> wipes})> pump(
      WidgetTester tester, {
      bool on = true,
      bool askFirst = true,
      bool wipeFails = false,
    }) async {
      final phone = StuckPhone();
      final lock = AppLock(authenticator: phone);
      await lock.setEnabled(true);
      phone.pass = false;
      lock.didLeave();
      lock.didReturn();
      expect(lock.locked, isTrue);

      final panic = PanicWipe();
      await panic.setEnabled(on);
      await panic.setAskFirst(askFirst);
      final wipes = <String>[];
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          theme: AppThemes.getTheme(ThemeType.frost),
          home: AppLockGate(
            lock: lock,
            panic: panic,
            onPanicWipe: () async {
              wipes.add('wipe');
              if (wipeFails) throw StateError('disk');
            },
            child: const Scaffold(body: Text('private chats')),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Elephant is locked'), findsOneWidget);
      return (panic: panic, wipes: wipes);
    }

    testWidgets('holding Unlock does nothing while it is off', (tester) async {
      final t = await pump(tester, on: false);
      await tester.longPress(find.text('Unlock'));
      await tester.pumpAndSettle();
      expect(find.text('Wipe this phone?'), findsNothing);
      expect(t.wipes, isEmpty);
    });

    testWidgets('holding Unlock asks first, and Cancel keeps everything', (
      tester,
    ) async {
      final t = await pump(tester);
      await tester.longPress(find.text('Unlock'));
      await tester.pumpAndSettle();
      expect(find.text('Wipe this phone?'), findsOneWidget);
      expect(find.textContaining('This can\'t be undone.'), findsOneWidget);
      expect(t.wipes, isEmpty);

      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(find.text('Elephant is locked'), findsOneWidget);
      expect(t.wipes, isEmpty);

      await tester.longPress(find.text('Unlock'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Wipe this phone'));
      await tester.pumpAndSettle();
      expect(t.wipes, ['wipe']);
      // Whoever holds the phone sees the same lock screen as before.
      expect(find.text('Elephant is locked'), findsOneWidget);
      expect(
        find.text('Use your fingerprint, face or screen lock to open it.'),
        findsOneWidget,
      );
      expect(find.textContaining('erase'), findsNothing);
      expect(find.textContaining('Hold'), findsNothing);
    });

    testWidgets('a wipe that fails says only what a failed unlock says', (
      tester,
    ) async {
      final t = await pump(tester, askFirst: false, wipeFails: true);
      await tester.longPress(find.text('Unlock'));
      await tester.pumpAndSettle();
      expect(t.wipes, ['wipe']);
      expect(find.text('That didn\'t work. Try again.'), findsOneWidget);
      expect(find.textContaining('erase'), findsNothing);
    });

    testWidgets('with Ask before wiping off, holding Unlock wipes at once', (
      tester,
    ) async {
      final t = await pump(tester, askFirst: false);
      await tester.longPress(find.text('Unlock'));
      await tester.pumpAndSettle();
      expect(find.text('Wipe this phone?'), findsNothing);
      expect(t.wipes, ['wipe']);
    });

    testWidgets('a tap still only unlocks', (tester) async {
      final t = await pump(tester);
      await tester.tap(find.text('Unlock'));
      await tester.pumpAndSettle();
      expect(find.text('Wipe this phone?'), findsNothing);
      expect(t.wipes, isEmpty);
    });
  });

  group('in settings', () {
    testWidgets('is off, and its options show once it is turned on', (
      tester,
    ) async {
      final panic = PanicWipe();
      PanicWipe.instance = panic;
      addTearDown(() => PanicWipe.instance = PanicWipe());
      PrivacySettings.instance = PrivacySettings(api: QuietServer());
      addTearDown(() => PrivacySettings.instance = PrivacySettings());
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(800, 3000);
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MultiProvider(
          providers: [ChangeNotifierProvider(create: (_) => ThemeProvider())],
          child: MaterialApp(
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            theme: AppThemes.getTheme(ThemeType.frost),
            home: const PrivacySecuritySettingsPage(),
          ),
        ),
      );
      await tester.pump();

      Switch switchOf(String title) => tester.widget<Switch>(
        find.descendant(
          of: find.ancestor(
            of: find.text(title),
            matching: find.byType(ElephantTile),
          ),
          matching: find.byType(Switch),
        ),
      );

      expect(switchOf('Panic wipe').value, isFalse);
      expect(find.text('Ask before wiping'), findsNothing);
      expect(find.text('Wipe now'), findsNothing);

      await tester.tap(find.byWidget(switchOf('Panic wipe')));
      await tester.pumpAndSettle();
      expect(panic.enabled, isTrue);
      expect(switchOf('Ask before wiping').value, isTrue);
      expect(switchOf('Also sign out my other devices').value, isFalse);

      // Wipe now asks first, and Cancel leaves the phone as it was.
      await tester.tap(find.text('Wipe now'));
      await tester.pumpAndSettle();
      expect(find.text('Wipe this phone?'), findsOneWidget);
      expect(find.textContaining('This can\'t be undone.'), findsOneWidget);
      expect(find.text('Wipe this phone'), findsOneWidget);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(find.text('Wipe this phone?'), findsNothing);
      expect(panic.wiping, isFalse);
    });

    testWidgets('Wipe now that fails says so, without saying what', (
      tester,
    ) async {
      final panic = PanicWipe();
      await panic.setEnabled(true);
      await panic.setAskFirst(false);
      PanicWipe.instance = panic;
      addTearDown(() => PanicWipe.instance = PanicWipe());
      PrivacySettings.instance = PrivacySettings(api: QuietServer());
      addTearDown(() => PrivacySettings.instance = PrivacySettings());
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(800, 3000);
      addTearDown(tester.view.reset);
      final wipes = <String>[];
      await tester.pumpWidget(
        MultiProvider(
          providers: [ChangeNotifierProvider(create: (_) => ThemeProvider())],
          child: MaterialApp(
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            theme: AppThemes.getTheme(ThemeType.frost),
            home: PrivacySecuritySettingsPage(
              wipe: (_) async {
                wipes.add('wipe');
                throw TimeoutException('erase took too long');
              },
            ),
          ),
        ),
      );
      await tester.pump();

      await tester.tap(find.text('Wipe now'));
      await tester.pumpAndSettle();
      expect(wipes, ['wipe']);
      expect(
        find.descendant(
          of: find.byType(SnackBar),
          matching: find.text('That didn\'t work. Try again.'),
        ),
        findsOneWidget,
      );
    });
  });
}
