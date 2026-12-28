import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile/controllers/linking_controller.dart';
import 'package:mobile/core/link_codes.dart';
import 'package:mobile/l10n/l10n.dart';
import 'package:mobile/models/linked_device.dart';
import 'package:mobile/pages/auth/link_to_account_page.dart';
import 'package:mobile/pages/settings/approve_link_page.dart';
import 'package:mobile/pages/settings/linked_devices.dart';
import 'package:mobile/services/linked_devices.dart';
import 'package:mobile/themes/app_themes.dart';
import 'package:mobile/themes/theme_provider.dart';
import 'package:provider/provider.dart';

import 'chat_harness.dart';

final noon = DateTime(2026, 12, 16, 12);
final tabKey = Uint8List.fromList([for (var i = 0; i < 33; i++) i * 3 + 1]);
const linkId = '0e3d666e-78fa-4405-b96b-6a157e2554aa';

LinkedDevice device(
  int n,
  String name, {
  bool current = false,
  int daysAgo = 0,
}) => LinkedDevice.fromJson({
  'device_number': n,
  'name': name,
  'added_at': noon.subtract(Duration(days: daysAgo)).toIso8601String(),
  'current': current,
})!;

class FakeDevices implements LinkedDevicesApi {
  List<LinkedDevice> devices;
  final List<int> removed = [];
  final List<String> approved = [];
  Object? failList, failRemove, failLook, failApprove;
  int lists = 0;

  FakeDevices(this.devices);

  @override
  Future<List<LinkedDevice>> list() async {
    lists++;
    if (failList != null) throw failList!;
    return List.of(devices);
  }

  @override
  Future<void> remove(int number) async {
    if (failRemove != null) throw failRemove!;
    removed.add(number);
    devices = devices.where((d) => d.number != number).toList();
  }

  @override
  Future<LinkRequestView> look(String id) async {
    if (failLook != null) throw failLook!;
    return LinkRequestView(
      name: 'Galaxy Tab S9',
      identityKey: tabKey,
      expiresAt: noon.add(const Duration(minutes: 5)),
    );
  }

  @override
  Future<void> approve(String id) async {
    if (failApprove != null) throw failApprove!;
    approved.add(id);
  }
}

Future<void> pump(
  WidgetTester tester,
  Widget page, {
  bool settle = true,
}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = const Size(800, 2000);
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    MultiProvider(
      providers: [ChangeNotifierProvider(create: (_) => ThemeProvider())],
      child: MaterialApp(
        theme: AppThemes.getTheme(ThemeType.frost),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        home: page,
      ),
    ),
  );
  // A page that is waiting has a spinner that never stops, so it never settles.
  if (settle) {
    await tester.pumpAndSettle();
  } else {
    await tester.pump(const Duration(milliseconds: 50));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(mockPlatformChannels);

  group('reading the server list', () {
    test('a device with every field', () {
      final d = device(2, ' Galaxy Tab ', current: true, daysAgo: 3);
      expect(d.number, 2);
      expect(d.name, 'Galaxy Tab');
      expect(d.title, 'Galaxy Tab');
      expect(d.isCurrent, isTrue);
      expect(d.addedAt, isNotNull);
    });

    test('a device with no name is called by its number', () {
      expect(device(1, '').title, 'First device');
      expect(device(3, '').title, 'Device 3');
    });

    test('an entry that is not usable is skipped', () {
      for (final bad in [
        'nope',
        null,
        <String, dynamic>{},
        {'device_number': 0},
        {'device_number': 256},
        {'device_number': 'two'},
      ]) {
        expect(LinkedDevice.fromJson(bad), isNull, reason: '$bad');
      }
    });

    test('says when a device was added', () {
      String at(Duration ago) => describeAdded(noon.subtract(ago), noon);
      expect(describeAdded(null, noon), 'Added a while ago');
      expect(at(Duration.zero), 'Added today');
      expect(at(const Duration(hours: 5)), 'Added today');
      expect(at(const Duration(days: 1)), 'Added yesterday');
      expect(at(const Duration(days: 6)), 'Added 6 days ago');
      expect(describeAdded(DateTime(2026, 5, 3), noon), 'Added 3 May 2026');
    });
  });

  group('scanning a code on the phone that has the account', () {
    test('a link code for this server is used', () {
      final text = linkQrFor(server: 'chat.example.org', linkId: linkId);
      final result = checkLinkScan(text, 'chat.example.org');
      expect(result.problem, isNull);
      expect(result.code?.id, linkId);
    });

    test('a code for another server is refused, and says so', () {
      final text = linkQrFor(server: 'other.example.org', linkId: linkId);
      final result = checkLinkScan(text, 'chat.example.org');
      expect(result.code, isNull);
      expect(result.problem, 'That code is for a different server');
    });

    test('a port is part of the server', () {
      final text = linkQrFor(server: 'chat.example.org:3000', linkId: linkId);
      expect(checkLinkScan(text, 'chat.example.org').code, isNull);
      expect(checkLinkScan(text, 'chat.example.org:3000').code, isNotNull);
    });

    test('anything else is not a link code', () {
      for (final text in [
        '',
        'hello',
        'https://elephant.example/u/alice.1234',
        'alice.1234',
        'elephant://profile?id=$linkId&server=chat.example.org',
      ]) {
        final result = checkLinkScan(text, 'chat.example.org');
        expect(result.code, isNull, reason: text);
        expect(result.problem, "That's not a link code", reason: text);
      }
    });
  });

  group('the Linked devices page', () {
    late FakeDevices api;
    late ValueNotifier<int> changes;
    setUp(() {
      changes = ValueNotifier(0);
      api = FakeDevices([
        device(1, 'Pixel 8', current: true, daysAgo: 12),
        device(2, 'Galaxy Tab S9', daysAgo: 1),
      ]);
    });

    Future<void> show(WidgetTester tester, {LinkedDevicesPage? page}) => pump(
      tester,
      page ??
          LinkedDevicesPage(
            api: api,
            now: () => noon,
            changes: changes,
            serverId: 'chat.example.org',
          ),
    );

    testWidgets(
      'lists this device and the others, and how long ago they were added',
      (tester) async {
        await show(tester);
        expect(find.text('Pixel 8'), findsOneWidget);
        expect(find.text('Galaxy Tab S9'), findsOneWidget);
        expect(
          find.textContaining('This device · Added 12 days ago'),
          findsOneWidget,
        );
        expect(find.text('Added yesterday'), findsOneWidget);
        expect(find.byTooltip('Remove Pixel 8'), findsNothing);
        expect(find.byTooltip('Remove Galaxy Tab S9'), findsOneWidget);
      },
    );

    testWidgets('a lone device has nothing to remove', (tester) async {
      api.devices = [device(1, 'Pixel 8', current: true)];
      await show(tester);
      expect(find.text('Other devices'), findsNothing);
      expect(find.byIcon(Icons.close_rounded), findsNothing);
      expect(find.text('Link a device'), findsOneWidget);
    });

    testWidgets('removing a device asks first, then removes it', (
      tester,
    ) async {
      await show(tester);
      await tester.tap(find.byTooltip('Remove Galaxy Tab S9'));
      await tester.pumpAndSettle();
      expect(find.text('Remove Galaxy Tab S9?'), findsOneWidget);
      expect(api.removed, isEmpty);

      await tester.tap(find.widgetWithText(FilledButton, 'Remove'));
      await tester.pumpAndSettle();

      expect(api.removed, [2]);
      expect(find.text('Galaxy Tab S9'), findsNothing);
      expect(find.text('Galaxy Tab S9 was removed'), findsOneWidget);
    });

    testWidgets('cancelling a removal removes nothing', (tester) async {
      await show(tester);
      await tester.tap(find.byTooltip('Remove Galaxy Tab S9'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(api.removed, isEmpty);
      expect(find.text('Galaxy Tab S9'), findsOneWidget);
    });

    testWidgets('says why a removal failed and keeps the list', (tester) async {
      api.failRemove = StateError('no');
      await show(tester);
      await tester.tap(find.byTooltip('Remove Galaxy Tab S9'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, 'Remove'));
      await tester.pumpAndSettle();
      expect(find.text('Couldn\'t remove it.'), findsOneWidget);
      expect(find.text('Galaxy Tab S9'), findsOneWidget);
    });

    testWidgets('loads the list again when the server says it changed', (
      tester,
    ) async {
      await show(tester);
      final before = api.lists;
      api.devices = [...api.devices, device(3, 'New phone')];
      changes.value++;
      await tester.pumpAndSettle();
      expect(api.lists, before + 1);
      expect(find.text('New phone'), findsOneWidget);
    });

    testWidgets('a failure to load can be tried again', (tester) async {
      api.failList = StateError('offline');
      await show(tester);
      expect(find.text('Couldn\'t load your devices'), findsOneWidget);
      api.failList = null;
      await tester.tap(find.text('Try again'));
      await tester.pumpAndSettle();
      expect(find.text('Pixel 8'), findsOneWidget);
    });

    testWidgets(
      'scanning a code opens its approval, and a linked device is listed',
      (tester) async {
        LinkCode? approvedCode;
        await show(
          tester,
          page: LinkedDevicesPage(
            api: api,
            now: () => noon,
            changes: changes,
            serverId: 'chat.example.org',
            scan: (_) async => const LinkCode(linkId, 'chat.example.org'),
            approve: (_, code) async {
              approvedCode = code;
              api.devices = [...api.devices, device(3, 'New phone')];
              return true;
            },
          ),
        );

        await tester.tap(find.text('Link a device'));
        await tester.pumpAndSettle();

        expect(approvedCode?.id, linkId);
        expect(find.text('New phone'), findsOneWidget, reason: 'list reloaded');
      },
    );

    testWidgets('stops listening once it is closed', (tester) async {
      await show(tester);
      final before = api.lists;
      await tester.pumpWidget(const MaterialApp(home: SizedBox()));
      changes.value++;
      await tester.pump();
      expect(api.lists, before, reason: 'a closed page does not ask again');
    });

    testWidgets(
      'approving a scanned code from the page links it and shows it',
      (tester) async {
        await show(
          tester,
          page: LinkedDevicesPage(
            api: api,
            now: () => noon,
            changes: changes,
            scan: (_) async => const LinkCode(linkId, 'chat.example.org'),
          ),
        );
        await tester.tap(find.text('Link a device'));
        await tester.pumpAndSettle();
        expect(find.text('Link Galaxy Tab S9?'), findsOneWidget);

        api.devices = [...api.devices, device(3, 'Galaxy Tab S9')];
        await tester.tap(find.text('Link this device'));
        await tester.pumpAndSettle();

        expect(api.approved, [linkId]);
        expect(
          find.text('Link Galaxy Tab S9?'),
          findsNothing,
          reason: 'closed',
        );
        expect(
          find.text('Galaxy Tab S9'),
          findsNWidgets(2),
          reason: 'list reloaded',
        );
      },
    );

    testWidgets('cancelling a scanned code leaves the list as it was', (
      tester,
    ) async {
      await show(
        tester,
        page: LinkedDevicesPage(
          api: api,
          now: () => noon,
          changes: changes,
          scan: (_) async => const LinkCode(linkId, 'chat.example.org'),
        ),
      );
      final before = api.lists;
      await tester.tap(find.text('Link a device'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(api.lists, before);
      expect(api.approved, isEmpty);
    });

    testWidgets('a scan that finds nothing links nothing', (tester) async {
      var approvals = 0;
      await show(
        tester,
        page: LinkedDevicesPage(
          api: api,
          now: () => noon,
          changes: changes,
          scan: (_) async => null,
          approve: (_, _) async {
            approvals++;
            return true;
          },
        ),
      );
      await tester.tap(find.text('Link a device'));
      await tester.pumpAndSettle();
      expect(approvals, 0);
    });
  });

  group('approving a new device', () {
    late FakeDevices api;
    setUp(() => api = FakeDevices([]));

    Future<void> show(WidgetTester tester) => pump(
      tester,
      ApproveLinkPage(
        code: const LinkCode(linkId, 'chat.example.org'),
        api: api,
      ),
    );

    testWidgets('shows who is asking and the code to check', (tester) async {
      await show(tester);
      expect(find.text('Link Galaxy Tab S9?'), findsOneWidget);
      expect(
        tester.widget<Text>(find.byKey(const ValueKey('short-code'))).data,
        shortCodeFor(tabKey),
      );
      expect(
        find.textContaining('Only link a phone you have in your hand'),
        findsOneWidget,
      );
      expect(api.approved, isEmpty, reason: 'nothing is approved by looking');
    });

    testWidgets('approving links it once and closes', (tester) async {
      await show(tester);
      await tester.tap(find.text('Link this device'));
      await tester.pumpAndSettle();
      expect(api.approved, [linkId]);
    });

    testWidgets('cancelling approves nothing', (tester) async {
      await show(tester);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(api.approved, isEmpty);
    });

    testWidgets('says so when the code has run out', (tester) async {
      api.failLook = StateError('404');
      await show(tester);
      expect(find.text('Can\'t link this device'), findsOneWidget);
      expect(
        find.textContaining('run out or was already used'),
        findsOneWidget,
      );
      expect(find.text('Link this device'), findsNothing);
    });

    testWidgets('says so when the server does not allow linking', (
      tester,
    ) async {
      api.failLook = const LinkingUnavailable();
      await show(tester);
      expect(
        find.textContaining('doesn\'t let you link devices'),
        findsOneWidget,
      );
    });

    testWidgets('says so when the account has the most devices', (
      tester,
    ) async {
      api.failApprove = const DeviceLimitReached();
      await show(tester);
      await tester.tap(find.text('Link this device'));
      await tester.pumpAndSettle();
      expect(
        find.textContaining('most devices it can have. Remove one first.'),
        findsOneWidget,
      );
      expect(
        find.text('Link this device'),
        findsOneWidget,
        reason: 'still there',
      );
    });

    testWidgets('says so when approving fails, and can be tried again', (
      tester,
    ) async {
      api.failApprove = StateError('boom');
      await show(tester);
      await tester.tap(find.text('Link this device'));
      await tester.pumpAndSettle();
      expect(find.textContaining('Couldn\'t link it'), findsOneWidget);
      api.failApprove = null;
      await tester.tap(find.text('Link this device'));
      await tester.pumpAndSettle();
      expect(api.approved, [linkId]);
    });
  });

  group('a new phone asking to be linked', () {
    late List<String> asked;
    late Completer<LinkPoll> answer;
    late LinkingController controller;
    late Map<String, dynamic> request;

    // Made inside each test, not in setUp: a Completer from outside the test's
    // zone is not woken by the test's clock.
    void fresh() {
      asked = [];
      answer = Completer<LinkPoll>();
      request = {'name': 'Galaxy Tab', 'identity_key': base64Encode(tabKey)};
      controller = LinkingController(
        api: _PageApi(asked, answer),
        buildRequest: () async => request,
        serverId: 'chat.example.org',
        onApproved: (_) async => true,
        pollEvery: const Duration(milliseconds: 1),
        wait: (d) => Future<void>.delayed(d),
      );
    }

    testWidgets('shows a code to scan and the short code to compare', (
      tester,
    ) async {
      fresh();
      await pump(
        tester,
        LinkToAccountPage(controller: controller),
        settle: false,
      );
      await tester.pump(const Duration(milliseconds: 20));

      expect(find.byKey(const ValueKey('link-qr')), findsOneWidget);
      expect(
        tester.widget<Text>(find.byKey(const ValueKey('short-code'))).data,
        shortCodeFor(tabKey),
      );
      expect(find.text('Waiting for the other phone'), findsOneWidget);
      expect(find.textContaining('Linked devices'), findsOneWidget);
      controller.cancel();
      answer.complete(const LinkPoll(LinkPollStatus.over));
    });

    testWidgets('says so when the server does not allow linking', (
      tester,
    ) async {
      fresh();
      controller = LinkingController(
        api: _PageApi(asked, answer)..unavailable = true,
        buildRequest: () async => request,
        serverId: 's',
        onApproved: (_) async => true,
      );
      await pump(tester, LinkToAccountPage(controller: controller));
      expect(find.text('This server doesn\'t allow linking'), findsOneWidget);
      expect(find.byKey(const ValueKey('link-qr')), findsNothing);
    });

    testWidgets('offers a new code when the first ran out', (tester) async {
      fresh();
      await pump(
        tester,
        LinkToAccountPage(controller: controller),
        settle: false,
      );
      answer.complete(const LinkPoll(LinkPollStatus.over));
      for (var i = 0; i < 4; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }

      expect(find.text('The code ran out'), findsOneWidget);
      expect(find.text('Make a new code'), findsOneWidget);
      expect(find.byKey(const ValueKey('link-qr')), findsNothing);
    });

    testWidgets(
      'asks for a new code when the first ran out and the button is pressed',
      (tester) async {
        fresh();
        await pump(
          tester,
          LinkToAccountPage(controller: controller),
          settle: false,
        );
        answer.complete(const LinkPoll(LinkPollStatus.over));
        for (var i = 0; i < 4; i++) {
          await tester.pump(const Duration(milliseconds: 50));
        }
        expect(asked, hasLength(1));

        // The second request is not answered at once.
        (controller.api as _PageApi).answer = Completer<LinkPoll>();
        await tester.tap(find.text('Make a new code'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));

        expect(asked, hasLength(2), reason: 'a second request was made');
        expect(find.byKey(const ValueKey('link-qr')), findsOneWidget);
        controller.cancel();
        await tester.pump(
          const Duration(seconds: 3),
        ); // the poll timer runs out
      },
    );

    testWidgets('says what went wrong, with a way to try again', (
      tester,
    ) async {
      fresh();
      controller = LinkingController(
        api: _PageApi(asked, answer)..createError = StateError('offline'),
        buildRequest: () async => request,
        serverId: 's',
        onApproved: (_) async => true,
        pollEvery: const Duration(milliseconds: 1),
        wait: (d) => Future<void>.delayed(d),
      );
      await pump(tester, LinkToAccountPage(controller: controller));
      expect(find.text('Couldn\'t link this device'), findsOneWidget);
      expect(find.text('Try again'), findsOneWidget);

      (controller.api as _PageApi).createError = null;
      await tester.tap(find.text('Try again'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.byKey(const ValueKey('link-qr')), findsOneWidget);
      controller.cancel();
      await tester.pump(const Duration(seconds: 3)); // the poll timer runs out
    });

    testWidgets('closes itself when the phone is signed in', (tester) async {
      fresh();
      // The sign-in screen, then another on top of it, then this page.
      await tester.pumpWidget(
        MaterialApp(
          theme: AppThemes.getTheme(ThemeType.frost),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          home: Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                onPressed: () => Navigator.push(
                  context,
                  MaterialPageRoute(
                    builder: (context) => Scaffold(
                      body: TextButton(
                        onPressed: () => Navigator.push(
                          context,
                          MaterialPageRoute(
                            builder: (_) =>
                                LinkToAccountPage(controller: controller),
                          ),
                        ),
                        child: const Text('middle'),
                      ),
                    ),
                  ),
                ),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('middle'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.text('Link to an account'), findsOneWidget);

      answer.complete(
        const LinkPoll(
          LinkPollStatus.approved,
          LinkApproval(accessToken: 'a', refreshToken: 'r', deviceNumber: 2),
        ),
      );
      for (var i = 0; i < 4; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      await tester.pumpAndSettle();

      expect(find.text('Link to an account'), findsNothing);
      expect(find.text('middle'), findsNothing, reason: 'every screen closes');
      expect(find.text('open'), findsOneWidget);
    });
  });
}

class _PageApi implements LinkRequestApi {
  final List<String> asked;
  Completer<LinkPoll> answer;
  bool unavailable = false;
  Object? createError;

  _PageApi(this.asked, this.answer);

  @override
  Future<LinkCreated> create(Map<String, dynamic> body) async {
    if (unavailable) throw const LinkingUnavailable();
    if (createError != null) throw createError!;
    asked.add(body['name'] as String);
    return LinkCreated(
      linkId,
      'the-secret',
      DateTime.now().add(const Duration(minutes: 5)),
    );
  }

  @override
  Future<LinkPoll> poll(String id, String secret) => answer.future;
}
