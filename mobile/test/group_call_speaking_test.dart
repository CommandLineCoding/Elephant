import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile/pages/call/group_call_page.dart';
import 'package:mobile/services/calls/call_media.dart';
import 'package:mobile/themes/app_themes.dart';

import 'group_call_fakes.dart';

const tick = Duration(milliseconds: 10);
Future<void> polls([int n = 4]) => Future<void>.delayed(tick * n);

/// A call with bob and carol connected, polled every [tick].
Future<GroupHarness> inCallWithTwo() async {
  final h = GroupHarness(levelEvery: tick);
  final id = await h.started();
  await h.signal(id, 'bob', {'k': 'offer', 'sdp': 'O'});
  await h.signal(id, 'carol', {'k': 'offer', 'sdp': 'O'});
  return h;
}

void main() {
  group('who is speaking', () {
    test('someone talking shows as speaking, and the others do not', () async {
      final h = await inCallWithTwo();
      h.medias[0].levelsValue = const AudioLevels(0.3, 0);
      await polls();
      expect(h.call.peers['bob']!.speaking, isTrue);
      expect(h.call.peers['carol']!.speaking, isFalse);
      expect(h.call.speaking, isFalse);
      await h.call.leave();
    });

    test('line noise is not speech', () async {
      final h = await inCallWithTwo();
      h.medias[0].levelsValue = const AudioLevels(0.01, 0.01);
      await polls();
      expect(h.call.peers['bob']!.speaking, isFalse);
      expect(h.call.speaking, isFalse);
      await h.call.leave();
    });

    test(
      'stops showing shortly after they go quiet, not at the first pause',
      () async {
        final h = await inCallWithTwo();
        h.medias[0].levelsValue = const AudioLevels(0.3, 0);
        await polls();
        expect(h.call.peers['bob']!.speaking, isTrue);

        h.medias[0].levelsValue = AudioLevels.silent;
        await Future<void>.delayed(tick * 1);
        expect(
          h.call.peers['bob']!.speaking,
          isTrue,
          reason: 'a pause between words',
        );
        await polls(6);
        expect(h.call.peers['bob']!.speaking, isFalse);
        await h.call.leave();
      },
    );

    test('we show as speaking when our microphone is picking us up', () async {
      final h = await inCallWithTwo();
      h.medias[1].levelsValue = const AudioLevels(0, 0.4);
      await polls();
      expect(h.call.speaking, isTrue);
      await h.call.leave();
    });

    test('never while we are muted', () async {
      final h = await inCallWithTwo();
      h.call.toggleMute();
      h.medias[0].levelsValue = const AudioLevels(0, 0.4);
      await polls();
      expect(h.call.speaking, isFalse);
      await h.call.leave();
    });

    test('listeners hear about a change, once', () async {
      final h = await inCallWithTwo();
      var heard = 0;
      h.call.addListener(() => heard++);
      h.medias[0].levelsValue = const AudioLevels(0.3, 0);
      await polls(8);
      expect(heard, 1, reason: 'one change, one notice, not one per poll');
      await h.call.leave();
    });

    test('nobody is speaking once the call is over', () async {
      final h = await inCallWithTwo();
      h.medias[0].levelsValue = const AudioLevels(0.3, 0.3);
      await polls();
      await h.call.leave();
      expect(h.call.speaking, isFalse);
      expect(h.call.peers.values.any((p) => p.speaking), isFalse);
      // And the polling stopped: a later loud reading changes nothing.
      h.medias[0].levelsValue = const AudioLevels(0.9, 0.9);
      await polls();
      expect(h.call.speaking, isFalse);
    });

    test('is not read before there is a connection', () async {
      final h = GroupHarness(levelEvery: tick);
      await h.started();
      await polls();
      expect(h.call.speaking, isFalse);
      await h.call.leave();
    });
  });

  group('the call screen', () {
    Future<void> show(WidgetTester tester, GroupHarness h) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: AppThemes.getTheme(ThemeType.nebula),
          home: Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                onPressed: () =>
                    Navigator.of(context).push(GroupCallPage.route(h.call)),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
    }

    bool ringShown(WidgetTester tester) => tester
        .widgetList<Container>(find.byType(Container))
        .any(
          (c) =>
              c.decoration is BoxDecoration &&
              (c.decoration! as BoxDecoration).border?.top.color ==
                  const Color(0xFF4ADE80),
        );

    testWidgets('a ring and a spoken note for whoever is talking', (
      tester,
    ) async {
      final h = GroupHarness(levelEvery: tick);
      await tester.runAsync(() async {
        final id = await h.started();
        await h.signal(id, 'bob', {'k': 'offer', 'sdp': 'O'});
        h.medias.single.onState!(MediaState.connected);
        await Future<void>.delayed(tick * 3);
      });
      await show(tester, h);
      expect(find.bySemanticsLabel('Name of bob'), findsOneWidget);
      expect(ringShown(tester), isFalse);

      h.medias.single.levelsValue = const AudioLevels(0.4, 0);
      await tester.runAsync(() => polls());
      await tester.pump();
      expect(find.bySemanticsLabel('Name of bob, speaking'), findsOneWidget);
      expect(ringShown(tester), isTrue);

      h.medias.single.levelsValue = AudioLevels.silent;
      await tester.runAsync(() => polls(8));
      await tester.pump();
      expect(find.bySemanticsLabel('Name of bob'), findsOneWidget);
      expect(ringShown(tester), isFalse);
      await tester.runAsync(() => h.call.leave());
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 120)),
      );
      await tester.pumpAndSettle();
    });

    testWidgets('we get the ring too when we are talking', (tester) async {
      final h = GroupHarness(levelEvery: tick);
      await tester.runAsync(() async {
        final id = await h.started();
        await h.signal(id, 'bob', {'k': 'offer', 'sdp': 'O'});
        h.medias.single.onState!(MediaState.connected);
      });
      await show(tester, h);
      h.medias.single.levelsValue = const AudioLevels(0, 0.4);
      await tester.runAsync(() => polls());
      await tester.pump();
      expect(find.bySemanticsLabel('You, speaking'), findsOneWidget);
      await tester.runAsync(() => h.call.leave());
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 120)),
      );
      await tester.pumpAndSettle();
    });
  });
}
