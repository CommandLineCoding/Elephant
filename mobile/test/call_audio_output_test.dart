import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile/controllers/call/call_controller.dart';
import 'package:mobile/pages/call/call_page.dart';
import 'package:mobile/services/calls/bluetooth_access.dart';
import 'package:mobile/services/calls/call_media.dart';
import 'package:mobile/themes/app_themes.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'call_fakes.dart';

class FakeBluetooth implements BluetoothPlatform {
  bool connected = true;
  bool granted = false;
  bool answer = true;
  bool fails = false;
  int asked = 0;

  @override
  Future<bool> headsetConnected() async {
    if (fails) throw StateError('no platform');
    return connected;
  }

  @override
  Future<bool> permissionGranted() async => granted;

  @override
  Future<bool> requestPermission() async {
    asked++;
    return answer;
  }
}

const earbuds = AudioOutput(AudioOutputKind.bluetooth, 'Pixel Buds');
const phone = [
  AudioOutput(AudioOutputKind.earpiece, 'Earpiece'),
  AudioOutput(AudioOutputKind.speaker, 'Speakerphone'),
];

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({}));

  group('the outputs the phone offers', () {
    test('are the phone first, then headsets, once each', () {
      final outputs = audioOutputsFrom([
        (id: 'bluetooth', name: 'Pixel Buds'),
        (id: 'speaker', name: 'Speakerphone'),
        (id: 'wired-headset', name: 'Wired Headset'),
        (id: 'earpiece', name: 'Earpiece'),
        (id: 'bluetooth', name: 'Another pair'),
      ]);
      expect(outputs.map((o) => o.kind), [
        AudioOutputKind.earpiece,
        AudioOutputKind.speaker,
        AudioOutputKind.bluetooth,
        AudioOutputKind.wired,
      ]);
      expect(outputs[2].name, 'Pixel Buds', reason: 'the first one is kept');
    });

    test('leave out what they do not know', () {
      expect(
        audioOutputsFrom([(id: 'hdmi', name: 'TV'), (id: '', name: '')]),
        isEmpty,
      );
    });

    test('are named by the headset, and by the phone otherwise', () {
      expect(earbuds.label, 'Pixel Buds');
      expect(
        const AudioOutput(AudioOutputKind.bluetooth, '').label,
        'Bluetooth',
      );
      expect(
        const AudioOutput(AudioOutputKind.speaker, 'Speakerphone').label,
        'Speaker',
      );
      expect(
        const AudioOutput(AudioOutputKind.earpiece, 'Earpiece').label,
        'Phone',
      );
    });

    test('use the ids WebRTC uses', () {
      expect(
        [for (final k in AudioOutputKind.values) audioOutputId(k)],
        ['earpiece', 'speaker', 'bluetooth', 'wired-headset'],
      );
    });
  });

  group('asking to use Bluetooth', () {
    late FakeBluetooth platform;
    late BluetoothAccess access;
    setUp(() {
      platform = FakeBluetooth();
      access = BluetoothAccess(platform: platform);
    });

    test(
      'happens when a headset is connected and the permission is missing',
      () async {
        await access.askIfUseful();
        expect(platform.asked, 1);
      },
    );

    test('does not happen without a headset', () async {
      platform.connected = false;
      await access.askIfUseful();
      expect(platform.asked, 0);
    });

    test('does not happen when it is already allowed', () async {
      platform.granted = true;
      await access.askIfUseful();
      expect(platform.asked, 0);
    });

    test('happens once, even when the answer was no', () async {
      platform.answer = false;
      await access.askIfUseful();
      await access.askIfUseful();
      await BluetoothAccess(platform: platform).askIfUseful();
      expect(platform.asked, 1);
    });

    test('is not used up by a call with no headset', () async {
      platform.connected = false;
      await access.askIfUseful();
      platform.connected = true;
      await access.askIfUseful();
      expect(platform.asked, 1);
    });

    test('never stops a call when the phone can not say', () async {
      platform.fails = true;
      await access.askIfUseful();
      expect(platform.asked, 0);
    });
  });

  group('during a call', () {
    test('with no headset the call stays on the phone', () async {
      final h = Harness();
      h.nextMedia = FakeMedia()..available = phone;
      await h.call.call('bob', 'Bob');
      expect(h.call.outputs.map((o) => o.kind), [
        AudioOutputKind.earpiece,
        AudioOutputKind.speaker,
      ]);
      expect(h.call.output, AudioOutputKind.earpiece);
      expect(h.call.hasHeadset, isFalse);
      expect(h.media.selected, isNull);
    });

    test('a headset is used from the start of a call you make', () async {
      final h = Harness();
      h.nextMedia = FakeMedia()..available = [...phone, earbuds];
      await h.call.call('bob', 'Bob');
      expect(h.call.hasHeadset, isTrue);
      expect(h.call.output, AudioOutputKind.bluetooth);
      expect(h.call.speaker, isFalse);
      expect(h.media.selected, AudioOutputKind.bluetooth);
      // Before the offer, so the sound is right from the first second.
      expect(
        h.media.log.indexOf('output bluetooth'),
        lessThan(h.media.log.indexOf('offer')),
      );
    });

    test('and from the start of a call you answer', () async {
      final h = Harness();
      h.nextMedia = FakeMedia()..available = [...phone, earbuds];
      await h.incoming();
      await h.call.accept();
      expect(h.call.output, AudioOutputKind.bluetooth);
      expect(h.media.selected, AudioOutputKind.bluetooth);
    });

    test('the person can choose another output', () async {
      final h = Harness();
      h.nextMedia = FakeMedia()..available = [...phone, earbuds];
      await h.call.call('bob', 'Bob');
      await h.call.selectOutput(AudioOutputKind.speaker);
      expect(h.call.output, AudioOutputKind.speaker);
      expect(h.call.speaker, isTrue);
      expect(h.media.selected, AudioOutputKind.speaker);
      await h.call.selectOutput(AudioOutputKind.bluetooth);
      expect(h.call.speaker, isFalse);
    });

    test('unplugging the headset sends the call back to the phone', () async {
      final h = Harness();
      final media = FakeMedia()..available = [...phone, earbuds];
      h.nextMedia = media;
      await h.call.call('bob', 'Bob');
      expect(h.call.output, AudioOutputKind.bluetooth);

      media.available = phone;
      await h.call.refreshOutputs();
      expect(h.call.hasHeadset, isFalse);
      expect(h.call.output, AudioOutputKind.earpiece);
      expect(media.selected, AudioOutputKind.earpiece);
    });

    test('a headset that appears later is offered but not forced on', () async {
      final h = Harness();
      final media = FakeMedia()..available = phone;
      h.nextMedia = media;
      await h.call.call('bob', 'Bob');
      media.available = [...phone, earbuds];
      await h.call.refreshOutputs();
      expect(h.call.hasHeadset, isTrue);
      expect(h.call.output, AudioOutputKind.earpiece);
    });

    test('the speaker you chose stays when the list is read again', () async {
      final h = Harness();
      h.nextMedia = FakeMedia()..available = phone;
      await h.call.call('bob', 'Bob');
      await h.call.selectOutput(AudioOutputKind.speaker);
      await h.call.refreshOutputs();
      expect(h.call.output, AudioOutputKind.speaker);
    });

    test('when the outputs can not be read the call goes on', () async {
      final h = Harness();
      h.nextMedia = FakeMedia()..outputsError = StateError('no audio');
      expect(await h.call.call('bob', 'Bob'), isNull);
      expect(h.call.phase, CallPhase.calling);
      expect(h.call.outputs, isEmpty);
    });

    test('the next call starts fresh', () async {
      final h = Harness();
      h.nextMedia = FakeMedia()..available = [...phone, earbuds];
      await h.call.call('bob', 'Bob');
      expect(h.call.output, AudioOutputKind.bluetooth);
      h.call.hangUp();
      await Future<void>.delayed(const Duration(milliseconds: 150));

      // The headset is gone for the next call.
      h.nextMedia = FakeMedia()..available = phone;
      await h.call.call('bob', 'Bob');
      expect(h.call.hasHeadset, isFalse);
      expect(h.call.output, AudioOutputKind.earpiece);
    });

    test(
      'and nothing is left over from the last call if the outputs can not be read',
      () async {
        final h = Harness();
        h.nextMedia = FakeMedia()..available = [...phone, earbuds];
        await h.call.call('bob', 'Bob');
        h.call.hangUp();
        await Future<void>.delayed(const Duration(milliseconds: 150));

        h.nextMedia = FakeMedia()..outputsError = StateError('no audio');
        await h.call.call('bob', 'Bob');
        expect(h.call.hasHeadset, isFalse);
        expect(h.call.output, AudioOutputKind.earpiece);
      },
    );
  });

  group('the call screen', () {
    Widget screen(CallController call) => MaterialApp(
      theme: AppThemes.getTheme(ThemeType.nebula),
      home: CallPage(controller: call),
    );

    Future<Harness> connected(
      WidgetTester tester,
      List<AudioOutput> outputs,
    ) async {
      final h = Harness();
      h.nextMedia = FakeMedia()..available = outputs;
      await tester.runAsync(() => h.call.call('bob', 'Bob'));
      await tester.pumpWidget(screen(h.call));
      await tester.pump(const Duration(milliseconds: 100));
      return h;
    }

    testWidgets('has a speaker button when there is no headset', (
      tester,
    ) async {
      final h = await connected(tester, phone);
      expect(find.bySemanticsLabel('Speaker'), findsOneWidget);
      await tester.tap(find.bySemanticsLabel('Speaker'));
      await tester.pump();
      expect(h.call.speaker, isTrue);
      expect(find.bySemanticsLabel('Speaker on'), findsOneWidget);
      h.call.hangUp();
      await tester.pump(const Duration(milliseconds: 600));
    });

    testWidgets('names the headset and lets you choose, when there is one', (
      tester,
    ) async {
      final h = await connected(tester, [...phone, earbuds]);
      expect(find.bySemanticsLabel('Speaker'), findsNothing);
      expect(find.bySemanticsLabel('Pixel Buds'), findsOneWidget);

      await tester.tap(find.bySemanticsLabel('Pixel Buds'));
      await tester.pumpAndSettle();
      expect(find.text('Play call audio on'), findsOneWidget);
      expect(find.text('Phone'), findsOneWidget);
      expect(find.text('Speaker'), findsOneWidget);
      expect(
        find.text('Pixel Buds'),
        findsNWidgets(2),
        reason: 'the button and the list',
      );
      expect(find.byIcon(Icons.check_rounded), findsOneWidget);

      await tester.tap(find.text('Speaker'));
      await tester.pumpAndSettle();
      expect(h.call.output, AudioOutputKind.speaker);
      expect(h.media.selected, AudioOutputKind.speaker);
      expect(find.text('Play call audio on'), findsNothing);
      expect(
        find.bySemanticsLabel('Speaker'),
        findsOneWidget,
        reason: 'the button now says so',
      );
      h.call.hangUp();
      await tester.pump(const Duration(milliseconds: 600));
    });
  });
}
