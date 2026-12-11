import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:mobile/controllers/call/call_controller.dart';
import 'package:mobile/pages/call/call_page.dart';
import 'package:mobile/services/calls/call_log.dart';
import 'package:mobile/services/calls/call_media.dart';
import 'package:mobile/themes/app_themes.dart';

import 'call_fakes.dart';

/// An SDP with the given media sections, as the offer JSON the apps send.
String sdp(List<String> sections) {
  final body = [
    'v=0',
    for (final s in sections) ...['m=$s', 'c=IN IP4 0.0.0.0'],
  ].join(r'\r\n');
  return '{"type":"offer","sdp":"$body"}';
}

final audioOnly = sdp(['audio 9 UDP/TLS/RTP/SAVPF 111']);
final withVideo = sdp([
  'audio 9 UDP/TLS/RTP/SAVPF 111',
  'video 9 UDP/TLS/RTP/SAVPF 96',
]);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('whether an offer has video', () {
    test('is read from its media sections', () {
      expect(sdpHasVideo(withVideo), isTrue);
      expect(sdpHasVideo(audioOnly), isFalse);
    });

    test('is false for a video section that was turned down', () {
      expect(sdpHasVideo(sdp(['audio 9 RTP 111', 'video 0 RTP 96'])), isFalse);
    });

    test('reads a plain SDP as well as the JSON', () {
      expect(sdpHasVideo('v=0\nm=audio 9 RTP 111\nm=video 9 RTP 96\n'), isTrue);
      expect(sdpHasVideo('v=0\nm=audio 9 RTP 111\n'), isFalse);
    });

    test('is false for anything that is not an SDP', () {
      for (final text in ['', 'hello', 'OFFER-FROM-BOB', '{"sdp":5}', '[1]']) {
        expect(sdpHasVideo(text), isFalse, reason: text);
      }
    });

    test('is not fooled by the word in other text', () {
      expect(sdpHasVideo('v=0\na=note:m=video 9 is not a section\n'), isFalse);
    });
  });

  group('a video call in the log', () {
    CallLogEntry entry(CallOutcome o, {bool video = true, int seconds = 0}) =>
        CallLogEntry(
          id: 'c1',
          chatId: 'bob',
          outgoing: o != CallOutcome.missed,
          outcome: o,
          startedAt: DateTime(2026, 12, 12, 9),
          duration: Duration(seconds: seconds),
          video: video,
        );

    test('says video', () {
      expect(
        entry(CallOutcome.answered, seconds: 192).label,
        'Video call · 3:12',
      );
      expect(entry(CallOutcome.missed).label, 'Missed video call');
      expect(entry(CallOutcome.declined).label, 'Video call declined');
      expect(entry(CallOutcome.cancelled).label, 'Cancelled video call');
      expect(entry(CallOutcome.noAnswer).label, 'Video call · No answer');
    });

    test('a voice call still says voice', () {
      expect(
        entry(CallOutcome.answered, video: false, seconds: 5).label,
        'Voice call · 0:05',
      );
      expect(
        entry(CallOutcome.missed, video: false).label,
        'Missed voice call',
      );
    });

    test('is saved and read back', () {
      final row = entry(CallOutcome.answered, seconds: 7).toRow();
      expect(row['video'], 1);
      expect(CallLogEntry.fromRow(row).video, isTrue);
      expect(
        CallLogEntry.fromRow(
          entry(CallOutcome.answered, video: false).toRow(),
        ).video,
        isFalse,
      );
    });

    test('an entry from before video existed is a voice call', () {
      final row = entry(CallOutcome.answered, seconds: 7).toRow()
        ..remove('video');
      expect(CallLogEntry.fromRow(row).video, isFalse);
    });
  });

  group('the controller', () {
    test('a voice call opens no camera', () async {
      final h = Harness();
      await h.call.call('bob', 'Bob');
      expect(h.call.video, isFalse);
      expect(h.media.openedWithVideo, isFalse);
    });

    test('a video call opens the camera and says so', () async {
      final h = Harness();
      expect(await h.call.call('bob', 'Bob', video: true), isNull);
      expect(h.call.video, isTrue);
      expect(h.call.cameraOn, isTrue);
      expect(h.media.openedWithVideo, isTrue);
      expect(h.media.log, contains('open video 1'));
    });

    test('an incoming call with video in its offer is a video call', () async {
      final h = Harness();
      await h.receive({
        'type': 'call_offer',
        'call_id': 'v1',
        'sender_id': 'BOB',
        'content': 'enc(me):$withVideo',
      });
      expect(h.call.phase, CallPhase.incoming);
      expect(h.call.video, isTrue);

      await h.call.accept();
      expect(
        h.media.openedWithVideo,
        isTrue,
        reason: 'it answers with its camera',
      );
    });

    test('an incoming call without video is a voice call', () async {
      final h = Harness();
      await h.receive({
        'type': 'call_offer',
        'call_id': 'a1',
        'sender_id': 'BOB',
        'content': 'enc(me):$audioOnly',
      });
      expect(h.call.video, isFalse);
      await h.call.accept();
      expect(h.media.openedWithVideo, isFalse);
    });

    test(
      'a call that went on without a camera says so and keeps the camera off',
      () async {
        final h = Harness();
        h.nextMedia = FakeMedia()..hasCamera = false;
        await h.call.call('bob', 'Bob', video: true);
        expect(h.call.cameraUnavailable, isTrue);
        expect(h.call.cameraOn, isFalse);
        await h.call.toggleCamera();
        expect(
          h.call.cameraOn,
          isFalse,
          reason: 'it cannot be turned on without one',
        );
        expect(h.media.log, isNot(contains('camera on')));
      },
    );

    test('the camera can be turned off and on', () async {
      final h = Harness();
      await h.call.call('bob', 'Bob', video: true);
      await h.call.toggleCamera();
      expect(h.call.cameraOn, isFalse);
      expect(h.media.cameraOn, isFalse);
      await h.call.toggleCamera();
      expect(h.call.cameraOn, isTrue);
      expect(h.media.log, containsAllInOrder(['camera off', 'camera on']));
    });

    test('the camera can be flipped, but only while it is on', () async {
      final h = Harness();
      await h.call.call('bob', 'Bob', video: true);
      await h.call.flipCamera();
      expect(h.media.frontCamera, isFalse);
      expect(h.call.frontCamera, isFalse);

      await h.call.toggleCamera();
      await h.call.flipCamera();
      expect(h.media.log.where((l) => l == 'flip').length, 1);
    });

    test('a voice call has no camera to toggle or flip', () async {
      final h = Harness();
      await h.call.call('bob', 'Bob');
      await h.call.toggleCamera();
      await h.call.flipCamera();
      expect(h.media.log, isNot(contains('camera off')));
      expect(h.media.log, isNot(contains('flip')));
    });

    test(
      'a video call plays on the speaker, a voice call on the phone',
      () async {
        final video = Harness();
        await video.call.call('bob', 'Bob', video: true);
        expect(video.call.output, AudioOutputKind.speaker);
        expect(video.call.speaker, isTrue);
        expect(video.media.selected, AudioOutputKind.speaker);

        final voice = Harness();
        await voice.call.call('bob', 'Bob');
        expect(voice.call.output, AudioOutputKind.earpiece);
        expect(voice.call.speaker, isFalse);
      },
    );

    test('a headset wins over the speaker on a video call', () async {
      final h = Harness();
      h.nextMedia = FakeMedia()
        ..available = [
          const AudioOutput(AudioOutputKind.earpiece, 'Earpiece'),
          const AudioOutput(AudioOutputKind.speaker, 'Speakerphone'),
          const AudioOutput(AudioOutputKind.bluetooth, 'Pixel Buds'),
        ];
      await h.call.call('bob', 'Bob', video: true);
      expect(h.call.output, AudioOutputKind.bluetooth);
    });

    test('the next call does not inherit the video', () async {
      final h = Harness();
      h.nextMedia = FakeMedia()..hasCamera = false;
      await h.call.call('bob', 'Bob', video: true);
      h.call.hangUp();
      await Future<void>.delayed(const Duration(milliseconds: 150));
      await h.call.call('bob', 'Bob');
      expect(h.call.video, isFalse);
      expect(h.call.cameraOn, isTrue);
      expect(h.call.cameraUnavailable, isFalse);
    });

    test('a video call is logged as one', () async {
      final h = Harness();
      await h.call.call('bob', 'Bob', video: true);
      final id = h.call.callId!;
      await h.receive({
        'type': 'call_hangup',
        'call_id': id,
        'reason': 'timeout',
      });
      expect(h.log.entries.single.video, isTrue);
    });
  });

  group('the screen of a video call', () {
    late VideoFeeds feeds;
    setUp(() => feeds = VideoFeeds(RTCVideoRenderer(), RTCVideoRenderer()));

    Widget picture(
      BuildContext context,
      RTCVideoRenderer r, {
      required bool mirror,
    }) => SizedBox.expand(
      key: ValueKey(
        identical(r, feeds.local)
            ? 'local${mirror ? '-mirrored' : ''}'
            : 'remote',
      ),
      child: ColoredBox(
        color: identical(r, feeds.local) ? Colors.green : Colors.blue,
      ),
    );

    Widget screen(CallController call) => MaterialApp(
      theme: AppThemes.getTheme(ThemeType.nebula),
      home: CallPage(controller: call, videoPicture: picture),
    );

    Future<Harness> connected(WidgetTester tester, {bool camera = true}) async {
      final h = Harness();
      h.nextMedia = FakeMedia()
        ..feedsValue = feeds
        ..hasCamera = camera;
      await tester.runAsync(() => h.call.call('bob', 'Bob', video: true));
      await tester.pumpWidget(screen(h.call));
      await tester.pump();
      return h;
    }

    Future<void> connect(WidgetTester tester, Harness h) async {
      await tester.runAsync(() async {
        final id = h.call.callId!;
        await h.receive({'type': 'call_ring', 'call_id': id});
        await h.receive({
          'type': 'call_answer',
          'call_id': id,
          'content': 'enc(me):ANSWER',
        });
        h.media.onState!(MediaState.connected);
      });
      await tester.pump();
    }

    testWidgets('while calling shows your own picture full screen', (
      tester,
    ) async {
      await connected(tester);
      expect(find.byKey(const ValueKey('local-mirrored')), findsOneWidget);
      expect(find.byKey(const ValueKey('remote')), findsNothing);
      expect(find.text('Calling…'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('once connected shows theirs, with yours in a small window', (
      tester,
    ) async {
      final h = await connected(tester);
      await connect(tester, h);
      expect(find.byKey(const ValueKey('remote')), findsOneWidget);
      expect(find.byKey(const ValueKey('local-mirrored')), findsOneWidget);
      expect(find.byTooltip('Back to chat'), findsOneWidget);
      h.call.hangUp();
      await tester.pump(const Duration(milliseconds: 600));
    });

    testWidgets('has the controls for a video call', (tester) async {
      final h = await connected(tester);
      await connect(tester, h);
      for (final label in [
        'Mute',
        'Camera off',
        'End call',
        'Flip camera',
        'Speaker on',
      ]) {
        expect(find.bySemanticsLabel(label), findsOneWidget, reason: label);
      }
      h.call.hangUp();
      await tester.pump(const Duration(milliseconds: 600));
    });

    testWidgets('turning the camera off shows a tile instead of your picture', (
      tester,
    ) async {
      final h = await connected(tester);
      await connect(tester, h);
      await tester.tap(find.bySemanticsLabel('Camera off'));
      await tester.pump();
      expect(h.call.cameraOn, isFalse);
      expect(find.byKey(const ValueKey('local-mirrored')), findsNothing);
      expect(find.byIcon(Icons.videocam_off_rounded), findsWidgets);
      expect(find.bySemanticsLabel('Camera on'), findsOneWidget);
      h.call.hangUp();
      await tester.pump(const Duration(milliseconds: 600));
    });

    testWidgets('flipping the camera asks the media to', (tester) async {
      final h = await connected(tester);
      await connect(tester, h);
      await tester.tap(find.bySemanticsLabel('Flip camera'));
      await tester.pump();
      expect(h.media.log, contains('flip'));
      h.call.hangUp();
      await tester.pump(const Duration(milliseconds: 600));
    });

    testWidgets('without a camera says so', (tester) async {
      final h = await connected(tester, camera: false);
      await connect(tester, h);
      expect(find.textContaining("camera isn't available"), findsOneWidget);
      expect(find.bySemanticsLabel('Camera on'), findsOneWidget);
      h.call.hangUp();
      await tester.pump(const Duration(milliseconds: 600));
    });

    testWidgets('your small picture can be dragged, and stays on screen', (
      tester,
    ) async {
      final h = await connected(tester);
      await connect(tester, h);
      final before = tester.getTopLeft(
        find.bySemanticsLabel('Your camera. Drag to move.'),
      );
      await tester.drag(
        find.bySemanticsLabel('Your camera. Drag to move.'),
        const Offset(-120, 200),
      );
      await tester.pump();
      final after = tester.getTopLeft(
        find.bySemanticsLabel('Your camera. Drag to move.'),
      );
      expect(after.dx, lessThan(before.dx));
      expect(after.dy, greaterThan(before.dy));

      await tester.drag(
        find.bySemanticsLabel('Your camera. Drag to move.'),
        const Offset(-3000, 4000),
      );
      await tester.pump();
      final far = tester.getTopLeft(
        find.bySemanticsLabel('Your camera. Drag to move.'),
      );
      final size = tester.view.physicalSize / tester.view.devicePixelRatio;
      expect(far.dx, greaterThanOrEqualTo(0));
      expect(far.dy, lessThan(size.height));
      h.call.hangUp();
      await tester.pump(const Duration(milliseconds: 600));
    });

    testWidgets('an incoming video call says so and can be answered', (
      tester,
    ) async {
      final h = Harness();
      await tester.pumpWidget(screen(h.call));
      await tester.runAsync(
        () => h.receive({
          'type': 'call_offer',
          'call_id': 'v1',
          'sender_id': 'BOB',
          'content': 'enc(me):$withVideo',
        }),
      );
      await tester.pump();
      expect(find.text('Incoming video call'), findsOneWidget);
      expect(find.bySemanticsLabel('Accept'), findsOneWidget);
      expect(find.bySemanticsLabel('Decline'), findsOneWidget);
      h.call.decline();
      await tester.pump(const Duration(milliseconds: 600));
    });

    testWidgets('a voice call keeps the voice screen', (tester) async {
      final h = Harness();
      await tester.runAsync(() => h.call.call('bob', 'Bob'));
      await tester.pumpWidget(screen(h.call));
      await tester.pump();
      expect(find.bySemanticsLabel('Speaker'), findsOneWidget);
      expect(find.bySemanticsLabel('Camera off'), findsNothing);
      h.call.hangUp();
      await tester.pump(const Duration(milliseconds: 600));
    });
  });
}
