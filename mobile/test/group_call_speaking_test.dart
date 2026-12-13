import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile/pages/call/group_call_page.dart';
import 'package:mobile/services/calls/call_media.dart';
import 'package:mobile/themes/app_themes.dart';

import 'group_call_fakes.dart';

/// A call with bob and carol connected. The loudness is read by hand with
/// [GroupHarness.read], so the tests don't depend on timing.
Future<GroupHarness> inCallWithTwo() async {
  final h = GroupHarness();
  final id = await h.started();
  await h.signal(id, 'bob', {'k': 'offer', 'sdp': 'O'});
  await h.signal(id, 'carol', {'k': 'offer', 'sdp': 'O'});
  return h;
}

extension on GroupHarness {
  Future<void> read([int times = 1]) async {
    for (var i = 0; i < times; i++) {
      await call.readLevels();
    }
  }
}

void main() {
  group('who is speaking', () {
    test('someone talking shows as speaking, and the others do not', () async {
      final h = await inCallWithTwo();
      h.medias[0].levelsValue = const AudioLevels(0.3, 0);
      await h.read();
      expect(h.call.peers['bob']!.speaking, isTrue);
      expect(h.call.peers['carol']!.speaking, isFalse);
      expect(h.call.speaking, isFalse);
      await h.call.leave();
    });

    test('line noise is not speech', () async {
      final h = await inCallWithTwo();
      h.medias[0].levelsValue = const AudioLevels(0.01, 0.01);
      await h.read();
      expect(h.call.peers['bob']!.speaking, isFalse);
      expect(h.call.speaking, isFalse);
      await h.call.leave();
    });

    test(
      'stops showing after two quiet readings, not at the first pause',
      () async {
        final h = await inCallWithTwo();
        h.medias[0].levelsValue = const AudioLevels(0.3, 0);
        await h.read();
        expect(h.call.peers['bob']!.speaking, isTrue);

        h.medias[0].levelsValue = AudioLevels.silent;
        await h.read();
        expect(
          h.call.peers['bob']!.speaking,
          isTrue,
          reason: 'a pause between words',
        );
        await h.read();
        expect(h.call.peers['bob']!.speaking, isFalse);
        await h.call.leave();
      },
    );

    test('talking again after a pause starts the hold over', () async {
      final h = await inCallWithTwo();
      h.medias[0].levelsValue = const AudioLevels(0.3, 0);
      await h.read();
      h.medias[0].levelsValue = AudioLevels.silent;
      await h.read();
      h.medias[0].levelsValue = const AudioLevels(0.3, 0);
      await h.read();
      h.medias[0].levelsValue = AudioLevels.silent;
      await h.read();
      expect(
        h.call.peers['bob']!.speaking,
        isTrue,
        reason: 'one quiet reading since',
      );
      await h.call.leave();
    });

    test('we show as speaking when our microphone is picking us up', () async {
      final h = await inCallWithTwo();
      h.medias[1].levelsValue = const AudioLevels(0, 0.4);
      await h.read();
      expect(h.call.speaking, isTrue);
      await h.call.leave();
    });

    test('never while we are muted', () async {
      final h = await inCallWithTwo();
      h.call.toggleMute();
      h.medias[0].levelsValue = const AudioLevels(0, 0.4);
      await h.read();
      expect(h.call.speaking, isFalse);
      await h.call.leave();
    });

    test('listeners hear about a change, once', () async {
      final h = await inCallWithTwo();
      var heard = 0;
      h.call.addListener(() => heard++);
      h.medias[0].levelsValue = const AudioLevels(0.3, 0);
      await h.read(5);
      expect(heard, 1, reason: 'one change, one notice, not one per reading');
      await h.call.leave();
    });

    test('nobody is speaking once the call is over', () async {
      final h = await inCallWithTwo();
      h.medias[0].levelsValue = const AudioLevels(0.3, 0.3);
      await h.read();
      expect(h.call.speaking, isTrue);
      await h.call.leave();
      expect(h.call.speaking, isFalse);
      expect(h.call.peers.values.any((p) => p.speaking), isFalse);
      // A late reading changes nothing.
      h.medias[0].levelsValue = const AudioLevels(0.9, 0.9);
      await h.read();
      expect(h.call.speaking, isFalse);
    });

    test('is not read before there is a connection', () async {
      final h = GroupHarness();
      await h.started();
      await h.read();
      expect(h.call.speaking, isFalse);
      await h.call.leave();
    });

    test('is read on a timer while in the call', () async {
      final h = GroupHarness(levelEvery: const Duration(milliseconds: 5));
      final id = await h.started();
      await h.signal(id, 'bob', {'k': 'offer', 'sdp': 'O'});
      h.medias.single.levelsValue = const AudioLevels(0.3, 0);
      // Wait for the timer to notice, up to a few seconds on a slow machine.
      for (var i = 0; i < 200 && !h.call.peers['bob']!.speaking; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(h.call.peers['bob']!.speaking, isTrue);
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

    Future<void> finish(WidgetTester tester, GroupHarness h) async {
      await tester.runAsync(() => h.call.leave());
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 120)),
      );
      await tester.pumpAndSettle();
    }

    testWidgets('a ring and a spoken note for whoever is talking', (
      tester,
    ) async {
      final h = GroupHarness();
      await tester.runAsync(() async {
        final id = await h.started();
        await h.signal(id, 'bob', {'k': 'offer', 'sdp': 'O'});
        h.medias.single.onState!(MediaState.connected);
        await Future<void>.delayed(const Duration(milliseconds: 20));
      });
      await show(tester, h);
      expect(find.bySemanticsLabel('Name of bob'), findsOneWidget);
      expect(ringShown(tester), isFalse);

      h.medias.single.levelsValue = const AudioLevels(0.4, 0);
      await tester.runAsync(() => h.read());
      await tester.pump();
      expect(find.bySemanticsLabel('Name of bob, speaking'), findsOneWidget);
      expect(ringShown(tester), isTrue);

      h.medias.single.levelsValue = AudioLevels.silent;
      await tester.runAsync(() => h.read(2));
      await tester.pump();
      expect(find.bySemanticsLabel('Name of bob'), findsOneWidget);
      expect(ringShown(tester), isFalse);
      await finish(tester, h);
    });

    testWidgets('we get the ring too when we are talking', (tester) async {
      final h = GroupHarness();
      await tester.runAsync(() async {
        final id = await h.started();
        await h.signal(id, 'bob', {'k': 'offer', 'sdp': 'O'});
        h.medias.single.onState!(MediaState.connected);
      });
      await show(tester, h);
      h.medias.single.levelsValue = const AudioLevels(0, 0.4);
      await tester.runAsync(() => h.read());
      await tester.pump();
      expect(find.bySemanticsLabel('You, speaking'), findsOneWidget);
      await finish(tester, h);
    });
  });
}
