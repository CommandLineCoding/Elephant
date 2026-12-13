import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:mobile/controllers/call/call_controller.dart';
import 'package:mobile/pages/call/call_page.dart';
import 'package:mobile/services/calls/call_media.dart';
import 'package:mobile/themes/app_themes.dart';

import 'call_fakes.dart';

/// An SDP as the offer or answer JSON the phones send. Each section starts
/// with its `m=` line, then its attribute lines.
String description(String type, List<List<String>> sections) {
  final lines = [
    'v=0',
    for (final s in sections) ...[s.first, 'c=IN IP4 0.0.0.0', ...s.skip(1)],
  ].join(r'\r\n');
  return '{"type":"$type","sdp":"$lines"}';
}

const audio = ['m=audio 9 UDP/TLS/RTP/SAVPF 111', 'a=sendrecv'];
List<String> video(String direction, {int port = 9}) => [
  'm=video $port UDP/TLS/RTP/SAVPF 96',
  'a=$direction',
];

final videoOffer = description('offer', [audio, video('sendrecv')]);
final voiceOffer = description('offer', [audio, video('inactive')]);
final videoAnswer = description('answer', [audio, video('sendrecv')]);

/// A connected call that bob placed and we answered.
Future<Harness> asCallee() async {
  final h = Harness();
  await h.incoming();
  await h.call.accept();
  h.media.onState!(MediaState.connected);
  return h;
}

/// A connected call that we placed and bob answered.
Future<Harness> asCaller() async {
  final h = Harness();
  await h.call.call('bob', 'Bob');
  await h.receive({
    'type': 'call_answer',
    'call_id': h.call.callId,
    'sender_id': 'BOB',
    'content': 'enc(me):ANSWER-FROM-BOB',
  });
  h.media.onState!(MediaState.connected);
  return h;
}

extension on Harness {
  Future<void> update(String text, {String? callId, String? sender}) =>
      receive({
        'type': 'call_update',
        'call_id': callId ?? call.callId,
        'sender_id': sender ?? 'BOB',
        'content': 'enc(me):$text',
      });

  List<Map<String, dynamic>> get updates =>
      sent.where((e) => e['type'] == 'call_update').toList();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('whether video is in use', () {
    test('is read from the sections that are not turned down or inactive', () {
      expect(sdpVideoActive(videoOffer), isTrue);
      expect(
        sdpVideoActive(description('offer', [audio, video('sendonly')])),
        isTrue,
      );
      expect(
        sdpVideoActive(description('offer', [audio, video('recvonly')])),
        isTrue,
      );
    });

    test(
      'is false for voice, an inactive section and a turned-down section',
      () {
        expect(sdpVideoActive(description('offer', [audio])), isFalse);
        expect(sdpVideoActive(voiceOffer), isFalse);
        expect(
          sdpVideoActive(
            description('offer', [audio, video('sendrecv', port: 0)]),
          ),
          isFalse,
        );
      },
    );

    test('is true if any video section is in use', () {
      final both = description('offer', [
        audio,
        video('inactive'),
        video('sendrecv'),
      ]);
      expect(sdpVideoActive(both), isTrue);
    });

    test('an inactive audio section does not make video inactive', () {
      final odd = description('offer', [
        ['m=audio 9 RTP 111', 'a=inactive'],
        video('sendrecv'),
      ]);
      expect(sdpVideoActive(odd), isTrue);
    });

    test('reads a plain SDP, and is false for anything else', () {
      expect(
        sdpVideoActive(
          'v=0\nm=audio 9 RTP 111\nm=video 9 RTP 96\na=sendrecv\n',
        ),
        isTrue,
      );
      expect(sdpVideoActive('v=0\nm=video 9 RTP 96\na=inactive\n'), isFalse);
      for (final text in ['', 'hello', '{"sdp":5}', '[1]']) {
        expect(sdpVideoActive(text), isFalse, reason: text);
      }
    });
  });

  group('switching a voice call to video', () {
    test('turns our camera on and tells the other person, sealed', () async {
      final h = await asCallee();
      expect(await h.call.startVideo(), isNull);
      expect(h.call.video, isTrue);
      expect(h.call.cameraOn, isTrue);
      expect(h.media.log, contains('start video'));
      final update = h.updates.single;
      expect(update['call_id'], 'c1');
      expect(update['content'], 'enc(bob):VIDEO-OFFER');
    });

    test('a video call is held in front of you: the speaker', () async {
      final h = await asCallee();
      await h.call.startVideo();
      expect(h.call.speaker, isTrue);
      expect(h.media.selected, AudioOutputKind.speaker);
    });

    test('keeps a headset', () async {
      final h = await asCallee();
      h.media.available = const [
        AudioOutput(AudioOutputKind.earpiece, 'Phone'),
        AudioOutput(AudioOutputKind.speaker, 'Speaker'),
        AudioOutput(AudioOutputKind.bluetooth, 'Pixel Buds'),
      ];
      await h.call.refreshOutputs();
      await h.call.selectOutput(AudioOutputKind.bluetooth);
      await h.call.startVideo();
      expect(h.call.output, AudioOutputKind.bluetooth);
      expect(h.call.speaker, isFalse);
    });

    test(
      'says so, and changes nothing, when the camera cannot be opened',
      () async {
        final h = await asCallee();
        h.media.cameraOpens = false;
        expect(await h.call.startVideo(), "Couldn't turn on your camera");
        expect(h.call.video, isFalse);
        expect(h.updates, isEmpty);

        // It can be tried again.
        h.media.cameraOpens = true;
        expect(await h.call.startVideo(), isNull);
        expect(h.call.video, isTrue);
      },
    );

    test('a camera that failed leaves no answer waiting', () async {
      final h = await asCaller();
      h.media.cameraOpens = false;
      await h.call.startVideo();
      await h.update(videoAnswer);
      expect(h.media.log, isNot(contains('accept $videoAnswer')));
    });

    test('a change that could not be sent leaves no answer waiting', () async {
      final h = await asCaller();
      h.online = false;
      await h.call.startVideo();
      expect(h.updates, isEmpty);
      h.online = true;
      await h.update(videoAnswer);
      expect(h.media.log, isNot(contains('accept $videoAnswer')));
    });

    test(
      'a camera that fails with an error is told like one that will not open',
      () async {
        final h = await asCallee();
        h.media.videoThrows = true;
        expect(await h.call.startVideo(), "Couldn't turn on your camera");
        expect(h.call.video, isFalse);
        expect(h.updates, isEmpty);
      },
    );

    test('does nothing before the call is connected', () async {
      final h = Harness();
      await h.call.call('bob', 'Bob');
      expect(await h.call.startVideo(), isNull);
      expect(h.media.log, isNot(contains('start video')));
      expect(h.updates, isEmpty);
    });

    test('does nothing when there is no call', () async {
      final h = Harness();
      expect(await h.call.startVideo(), isNull);
      expect(h.updates, isEmpty);
    });

    test('does nothing when our camera is already on', () async {
      final h = await asCallee();
      await h.call.startVideo();
      await h.call.startVideo();
      expect(h.updates, hasLength(1));
    });

    test('the other person answering it is used', () async {
      final h = await asCaller();
      await h.call.startVideo();
      await h.update(videoAnswer);
      expect(h.media.log, contains('accept $videoAnswer'));
    });

    test('an answer we did not ask for is ignored', () async {
      final h = await asCaller();
      await h.update(videoAnswer);
      expect(
        h.media.log.where((l) => l.startsWith('accept ')),
        hasLength(1),
        reason: 'only the call',
      );
    });

    test('an answer is only used once', () async {
      final h = await asCaller();
      await h.call.startVideo();
      await h.update(videoAnswer);
      await h.update(videoAnswer);
      expect(
        h.media.log.where((l) => l == 'accept $videoAnswer'),
        hasLength(1),
      );
    });
  });

  group('the other person switching the call', () {
    test('to video shows theirs and keeps our camera off', () async {
      final h = await asCallee();
      await h.update(videoOffer);
      expect(h.media.log, contains('answer to $videoOffer'));
      expect(h.call.video, isTrue);
      expect(h.call.cameraOn, isFalse, reason: 'ours is ours to turn on');
      expect(h.media.log, isNot(contains('start video')));
      expect(h.updates.single['content'], 'enc(bob):ANSWER');
      expect(h.call.speaker, isTrue);
    });

    test('and our camera can then be turned on, which tells them', () async {
      final h = await asCallee();
      await h.update(videoOffer);
      h.media.hasCamera = false;
      await h.call.toggleCamera();
      expect(h.media.log, contains('start video'));
      expect(h.call.cameraOn, isTrue);
      expect(h.updates.last['content'], 'enc(bob):VIDEO-OFFER');
    });

    test('back to voice ends the video', () async {
      final h = await asCallee();
      await h.call.startVideo();
      await h.update(voiceOffer);
      expect(h.call.video, isFalse);
      expect(h.call.cameraOn, isTrue);
      expect(h.updates.last['content'], 'enc(bob):ANSWER');
    });

    test('a change that is not an offer or answer is ignored', () async {
      final h = await asCallee();
      for (final text in [
        'garbage',
        '[1]',
        '{"type":"rollback","sdp":""}',
        '{"sdp":"x"}',
      ]) {
        await h.update(text);
      }
      expect(h.call.video, isFalse);
      expect(h.updates, isEmpty);
    });

    test('a change we cannot read is ignored', () async {
      final h = await asCallee();
      await h.receive({
        'type': 'call_update',
        'call_id': 'c1',
        'sender_id': 'BOB',
        'content': 'not-for-us',
      });
      expect(h.call.video, isFalse);
      expect(h.updates, isEmpty);
    });

    test(
      "a change to another call, or when there is none, is ignored",
      () async {
        final h = await asCallee();
        await h.update(videoOffer, callId: 'other');
        expect(h.call.video, isFalse);

        final idle = Harness();
        await idle.update(videoOffer, callId: 'c1');
        expect(idle.updates, isEmpty);
      },
    );

    test('before the call is connected is ignored', () async {
      final h = Harness();
      await h.incoming();
      await h.update(videoOffer, callId: 'c1');
      expect(h.call.video, isFalse);
      expect(h.updates, isEmpty);
    });

    test('while the call is still connecting is ignored', () async {
      final h = Harness();
      await h.incoming();
      await h.call.accept(); // answered, audio not up yet
      expect(h.call.phase, CallPhase.connecting);
      await h.update(videoOffer);
      expect(
        h.media.log.where((l) => l.startsWith('answer to $videoOffer')),
        isEmpty,
      );
      expect(h.call.video, isFalse);
    });

    test('a failure to take it is not fatal', () async {
      final h = await asCallee();
      h.media.answerFails = true;
      await h.update(videoOffer);
      expect(h.call.video, isFalse);
      expect(h.call.phase, CallPhase.connected);
    });
  });

  group('both people changing the call at once', () {
    test("the caller's change stands: their offer is ignored", () async {
      final h = await asCaller();
      await h.call.startVideo();
      await h.update(videoOffer);
      expect(h.media.log.where((l) => l.startsWith('answer to ')), isEmpty);
      expect(h.updates, hasLength(1));
    });

    test(
      "the callee gives theirs up: the caller's offer is answered",
      () async {
        final h = await asCallee();
        await h.call.startVideo();
        await h.update(videoOffer);
        expect(h.media.log, contains('answer to $videoOffer'));
        expect(h.updates, hasLength(2));
        // The answer to our own offer, if it comes, is no longer wanted.
        await h.update(videoAnswer);
        expect(h.media.log.where((l) => l.startsWith('accept ')), isEmpty);
      },
    );
  });

  group('switching back to voice', () {
    test('turns the video off both ways and tells the other person', () async {
      final h = await asCallee();
      await h.call.startVideo();
      await h.call.stopVideo();
      expect(h.media.log, contains('stop video'));
      expect(h.call.video, isFalse);
      expect(h.updates.last['content'], 'enc(bob):VOICE-OFFER');
    });

    test('does nothing in a voice call', () async {
      final h = await asCallee();
      await h.call.stopVideo();
      expect(h.media.log, isNot(contains('stop video')));
      expect(h.updates, isEmpty);
    });

    test('a failure leaves the call as it was', () async {
      final h = await asCallee();
      await h.call.startVideo();
      h.media.videoThrows = true;
      await h.call.stopVideo();
      expect(h.call.video, isTrue, reason: 'it is still a video call');
      expect(h.call.phase, CallPhase.connected);
      expect(h.updates, hasLength(1), reason: 'only the switch to video');
      // And nothing is left waiting for an answer.
      await h.update(videoAnswer);
      expect(h.media.log.where((l) => l.startsWith('accept ')), isEmpty);
    });

    test('and video can be started again', () async {
      final h = await asCallee();
      await h.call.startVideo();
      await h.call.stopVideo();
      await h.call.startVideo();
      expect(h.call.video, isTrue);
      expect(h.media.log.where((l) => l == 'start video'), hasLength(2));
    });
  });

  test(
    'the next call does not inherit a change that was never answered',
    () async {
      final h = await asCaller();
      await h.call.startVideo();
      h.call.hangUp();
      await Future<void>.delayed(const Duration(milliseconds: 120));

      await h.call.call('bob', 'Bob');
      await h.receive({
        'type': 'call_answer',
        'call_id': h.call.callId,
        'sender_id': 'BOB',
        'content': 'enc(me):ANSWER-FROM-BOB',
      });
      h.media.onState!(MediaState.connected);
      await h.update(videoAnswer);
      expect(
        h.media.log.where((l) => l.startsWith('accept $videoAnswer')),
        isEmpty,
      );
    },
  );

  group('the call screen', () {
    late VideoFeeds feeds;
    setUp(() => feeds = VideoFeeds(RTCVideoRenderer(), RTCVideoRenderer()));

    Widget picture(
      BuildContext context,
      RTCVideoRenderer r, {
      required bool mirror,
    }) => const SizedBox.expand(child: ColoredBox(color: Colors.blue));

    Future<Harness> show(WidgetTester tester, {bool connect = true}) async {
      final h = Harness();
      h.nextMedia = FakeMedia()..feedsValue = feeds;
      await tester.runAsync(() => h.call.call('bob', 'Bob'));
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
          home: CallPage(controller: h.call, videoPicture: picture),
        ),
      );
      await tester.pump();
      return h;
    }

    Future<void> end(WidgetTester tester, Harness h) async {
      h.call.hangUp();
      await tester.pump(const Duration(milliseconds: 600));
      await tester.pumpWidget(const SizedBox());
    }

    testWidgets('a voice call has a Video button once it is connected', (
      tester,
    ) async {
      final h = await show(tester);
      expect(find.bySemanticsLabel('Video'), findsOneWidget);
      await end(tester, h);
    });

    testWidgets('and not while it is still ringing', (tester) async {
      final h = await show(tester, connect: false);
      expect(find.bySemanticsLabel('Video'), findsNothing);
      await end(tester, h);
    });

    testWidgets('Video switches the call: our camera, the other person told', (
      tester,
    ) async {
      final h = await show(tester);
      await tester.tap(find.bySemanticsLabel('Video'));
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pump();
      expect(h.media.log, contains('start video'));
      expect(h.updates.single['content'], 'enc(bob):VIDEO-OFFER');
      // It is a video call now: the video screen, which can switch back.
      expect(find.text('Switch to voice'), findsOneWidget);
      expect(find.bySemanticsLabel('Video'), findsNothing);
      await end(tester, h);
    });

    testWidgets(
      'a camera that will not open says so, and the call stays voice',
      (tester) async {
        final h = await show(tester);
        h.media.cameraOpens = false;
        await tester.tap(find.bySemanticsLabel('Video'));
        await tester.runAsync(() => Future<void>.delayed(Duration.zero));
        await tester.pump();
        expect(find.text("Couldn't turn on your camera"), findsOneWidget);
        expect(find.text('Switch to voice'), findsNothing);
        expect(h.updates, isEmpty);
        await end(tester, h);
      },
    );

    testWidgets('a video call that is still ringing cannot be switched yet', (
      tester,
    ) async {
      final h = Harness();
      h.nextMedia = FakeMedia()..feedsValue = feeds;
      await tester.runAsync(() => h.call.call('bob', 'Bob', video: true));
      await tester.pumpWidget(
        MaterialApp(
          theme: AppThemes.getTheme(ThemeType.nebula),
          home: CallPage(controller: h.call, videoPicture: picture),
        ),
      );
      await tester.pump();
      expect(find.text('Switch to voice'), findsNothing);
      await end(tester, h);
    });

    testWidgets('Switch to voice goes back to the voice screen', (
      tester,
    ) async {
      final h = await show(tester);
      await tester.runAsync(() => h.call.startVideo());
      await tester.pump();
      await tester.tap(find.text('Switch to voice'));
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pump();
      expect(h.media.log, contains('stop video'));
      expect(find.text('Switch to voice'), findsNothing);
      expect(find.bySemanticsLabel('Video'), findsOneWidget);
      await end(tester, h);
    });

    testWidgets(
      'after the other person switches to video, our camera is off until we turn it on',
      (tester) async {
        final h = await show(tester);
        await tester.runAsync(() => h.update(videoOffer));
        await tester.pump();
        expect(find.text('Switch to voice'), findsOneWidget);
        expect(h.call.cameraOn, isFalse);
        expect(find.bySemanticsLabel('Camera on'), findsOneWidget);

        h.media.hasCamera = false;
        await tester.tap(find.bySemanticsLabel('Camera on'));
        await tester.runAsync(() => Future<void>.delayed(Duration.zero));
        await tester.pump();
        expect(h.media.log, contains('start video'));
        expect(find.bySemanticsLabel('Camera off'), findsOneWidget);
        await end(tester, h);
      },
    );
  });
}
