import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:mobile/pages/call/call_page.dart';
import 'package:mobile/services/calls/call_media.dart';
import 'package:mobile/services/calls/picture_in_picture.dart';
import 'package:mobile/themes/app_themes.dart';

import 'call_fakes.dart';

/// A [PictureInPicture] on a channel of its own, with what the app asked of
/// the phone recorded, and a way to play the phone's side.
class FakePhone {
  FakePhone(String name) : channel = MethodChannel(name) {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          asked.add('${call.method} ${call.arguments}');
          if (fail != null) throw fail!;
          return null;
        });
    pip = PictureInPicture(channel: channel);
  }

  final MethodChannel channel;
  late final PictureInPicture pip;
  final asked = <String>[];

  /// What the phone does when asked: nothing, or an error.
  Object? fail;

  /// The phone says the floating window opened or closed.
  Future<void> windowIs(bool open) async {
    const codec = StandardMethodCodec();
    await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .handlePlatformMessage(
          channel.name,
          codec.encodeMethodCall(MethodCall('changed', {'on': open})),
          (_) {},
        );
  }

  void close() => TestDefaultBinaryMessengerBinding
      .instance
      .defaultBinaryMessenger
      .setMockMethodCallHandler(channel, null);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('the floating window', () {
    late FakePhone phone;
    setUp(() => phone = FakePhone('test/pip-service'));
    tearDown(() => phone.close());

    test('is allowed and stopped by telling the phone', () async {
      await phone.pip.allow(true);
      await phone.pip.allow(false);
      expect(phone.asked, ['allow {on: true}', 'allow {on: false}']);
    });

    test('says whether it is open, as the phone tells it', () async {
      expect(phone.pip.active, isFalse);
      var heard = 0;
      phone.pip.addListener(() => heard++);
      await phone.windowIs(true);
      expect(phone.pip.active, isTrue);
      await phone.windowIs(false);
      expect(phone.pip.active, isFalse);
      expect(heard, 2);
    });

    test('hears about a change once, not each time it is repeated', () async {
      var heard = 0;
      phone.pip.addListener(() => heard++);
      await phone.windowIs(true);
      await phone.windowIs(true);
      expect(heard, 1);
    });

    test(
      'ignores messages it does not know and ones that are malformed',
      () async {
        final messenger =
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        const codec = StandardMethodCodec();
        await messenger.handlePlatformMessage(
          phone.channel.name,
          codec.encodeMethodCall(const MethodCall('other', {'on': true})),
          (_) {},
        );
        expect(phone.pip.active, isFalse, reason: 'a message it does not know');
        await messenger.handlePlatformMessage(
          phone.channel.name,
          codec.encodeMethodCall(const MethodCall('changed', 'nonsense')),
          (_) {},
        );
        expect(phone.pip.active, isFalse, reason: 'a malformed one');
      },
    );

    test('a phone that cannot do it is not an error', () async {
      phone.fail = PlatformException(code: 'unsupported');
      await phone.pip.allow(true);
      expect(phone.asked, hasLength(1));
    });

    test('nor is a platform with no such channel', () async {
      final none = PictureInPicture(channel: const MethodChannel('test/none'));
      await none.allow(true);
      expect(none.active, isFalse);
    });
  });

  group('the call screen', () {
    late FakePhone phone;
    late VideoFeeds feeds;
    setUp(() {
      phone = FakePhone('test/pip-page');
      feeds = VideoFeeds(RTCVideoRenderer(), RTCVideoRenderer());
    });
    tearDown(() => phone.close());

    Widget picture(
      BuildContext context,
      RTCVideoRenderer r, {
      required bool mirror,
    }) => SizedBox.expand(
      key: ValueKey(identical(r, feeds.local) ? 'local' : 'remote'),
      child: const ColoredBox(color: Colors.blue),
    );

    Future<Harness> show(
      WidgetTester tester, {
      bool video = true,
      bool connect = true,
    }) async {
      final h = Harness();
      h.nextMedia = FakeMedia()..feedsValue = feeds;
      await tester.runAsync(() => h.call.call('bob', 'Bob', video: video));
      if (connect) {
        await tester.runAsync(() async {
          await h.receive({
            'type': 'call_answer',
            'call_id': h.call.callId,
            'sender_id': 'BOB',
            'content': 'enc(me):ANSWER-FROM-BOB',
          });
          h.media.onState!(MediaState.connected);
        });
      }
      await tester.pumpWidget(
        MaterialApp(
          theme: AppThemes.getTheme(ThemeType.nebula),
          home: CallPage(
            controller: h.call,
            videoPicture: picture,
            pip: phone.pip,
          ),
        ),
      );
      await tester.pump();
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      return h;
    }

    Future<void> end(WidgetTester tester, Harness h) async {
      h.call.hangUp();
      await tester.pump(const Duration(milliseconds: 600));
      await tester.pumpWidget(const SizedBox());
    }

    testWidgets('lets the phone shrink a connected video call', (tester) async {
      final h = await show(tester);
      expect(phone.asked, contains('allow {on: true}'));
      await end(tester, h);
    });

    testWidgets('not before the video call is connected', (tester) async {
      final h = await show(tester, connect: false);
      expect(phone.asked, isNot(contains('allow {on: true}')));
      await end(tester, h);
    });

    testWidgets('not for a voice call', (tester) async {
      final h = await show(tester, video: false);
      expect(phone.asked, isNot(contains('allow {on: true}')));
      await end(tester, h);
    });

    testWidgets('stops when the call goes back to voice', (tester) async {
      final h = await show(tester);
      await tester.runAsync(() => h.call.stopVideo());
      await tester.pump();
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      expect(phone.asked.last, 'allow {on: false}');
      await end(tester, h);
    });

    testWidgets('stops when the screen is left', (tester) async {
      final h = await show(tester);
      await tester.pumpWidget(const SizedBox());
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      expect(phone.asked.last, 'allow {on: false}');
      h.call.hangUp();
      await tester.pump(const Duration(milliseconds: 600));
    });

    testWidgets('asks once for as long as nothing changes', (tester) async {
      final h = await show(tester);
      h.call.toggleMute();
      await tester.pump();
      h.call.toggleMute();
      await tester.pump();
      expect(phone.asked.where((a) => a == 'allow {on: true}'), hasLength(1));
      await end(tester, h);
    });

    testWidgets('in the floating window shows only their picture', (
      tester,
    ) async {
      final h = await show(tester);
      expect(find.text('End call'), findsOneWidget);
      expect(find.byKey(const ValueKey('local')), findsOneWidget);

      await tester.runAsync(() => phone.windowIs(true));
      await tester.pump();
      expect(find.byKey(const ValueKey('remote')), findsOneWidget);
      expect(find.text('End call'), findsNothing);
      expect(find.text('Switch to voice'), findsNothing);
      expect(find.byKey(const ValueKey('local')), findsNothing);

      await tester.runAsync(() => phone.windowIs(false));
      await tester.pump();
      expect(find.text('End call'), findsOneWidget);
      await end(tester, h);
    });
  });
}
