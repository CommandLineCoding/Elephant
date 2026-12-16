import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:mobile/controllers/linking_controller.dart';
import 'package:mobile/core/link_codes.dart';
import 'package:mobile/services/linked_devices.dart';

final identity = Uint8List.fromList([for (var i = 0; i < 33; i++) i + 5]);

Map<String, dynamic> request() => {
  'name': 'Galaxy Tab',
  'identity_key': base64Encode(identity),
  'signed_prekey': 'spk',
  'signature': 'sig',
  'one_time_prekeys': [],
  'features': ['group_e2ee'],
};

const approval = LinkApproval(
  accessToken: 'access',
  refreshToken: 'refresh',
  deviceNumber: 2,
);

/// A server that gives each poll the next scripted answer (or throws it).
class FakeApi implements LinkRequestApi {
  final List<Object> answers;
  final List<Map<String, dynamic>> created = [];
  final List<(String, String)> polled = [];
  Object? createError;
  int next = 0;

  FakeApi(this.answers);

  @override
  Future<LinkCreated> create(Map<String, dynamic> body) async {
    if (createError != null) throw createError!;
    created.add(body);
    return LinkCreated(
      '0e3d666e-78fa-4405-b96b-6a157e2554a${created.length}',
      'secret-${created.length}',
      clock.add(const Duration(minutes: 5)),
    );
  }

  @override
  Future<LinkPoll> poll(String id, String secret) async {
    polled.add((id, secret));
    final answer = next < answers.length ? answers[next] : answers.last;
    next++;
    if (answer is LinkPoll) return answer;
    throw answer;
  }
}

late DateTime clock;
const pending = LinkPoll(LinkPollStatus.pending);
const approved = LinkPoll(LinkPollStatus.approved, approval);

void main() {
  late List<Duration> waits;
  late List<LinkApproval> signedIn;
  late bool signInWorks;
  late Map<String, dynamic> Function() build;

  setUp(() {
    clock = DateTime(2026, 5, 1, 10);
    waits = [];
    signedIn = [];
    signInWorks = true;
    build = request;
  });

  LinkingController make(FakeApi api) => LinkingController(
    api: api,
    buildRequest: () async => build(),
    serverId: 'chat.example.org',
    onApproved: (a) async {
      signedIn.add(a);
      return signInWorks;
    },
    pollEvery: const Duration(seconds: 2),
    wait: (d) async {
      waits.add(d);
      clock = clock.add(d);
    },
    now: () => clock,
  );

  test('asks the server with this phone\'s keys and shows a code', () async {
    final api = FakeApi([pending, approved]);
    final c = make(api);

    final done = c.start();
    await Future<void>.delayed(Duration.zero);
    await done;

    expect(api.created, [request()]);
    expect(c.shortCode, shortCodeFor(identity));
    final code = parseLinkQr(c.qrText!)!;
    expect(code.id, '0e3d666e-78fa-4405-b96b-6a157e2554a1');
    expect(code.server, 'chat.example.org');
  });

  test('keeps the secret out of the code', () async {
    final api = FakeApi([approved]);
    final c = make(api);
    await c.start();
    expect(c.qrText, isNot(contains('secret')));
    expect(c.qrText, isNot(contains('secret-1')));
    expect(api.polled.single.$2, 'secret-1');
    expect(api.polled.single.$1, parseLinkQr(c.qrText!)!.id);
  });

  test('waits, then signs in once when it is approved', () async {
    final api = FakeApi([pending, pending, approved]);
    final c = make(api);
    final stages = <LinkingStage>[];
    c.addListener(() => stages.add(c.stage));

    await c.start();

    expect(signedIn, [approval]);
    expect(c.stage, LinkingStage.approved);
    expect(c.error, isNull);
    expect(api.polled, hasLength(3), reason: 'it stops asking once approved');
    expect(waits, everyElement(const Duration(seconds: 2)));
    expect(stages, [
      LinkingStage.starting,
      LinkingStage.waiting,
      LinkingStage.approved,
    ]);
  });

  test('says so if it was approved but signing in failed', () async {
    signInWorks = false;
    final c = make(FakeApi([approved]));
    await c.start();
    expect(c.stage, LinkingStage.failed);
    expect(c.error, contains('signing in failed'));
    expect(signedIn, hasLength(1));
  });

  test('says so if signing in throws', () async {
    final api = FakeApi([approved]);
    final c = LinkingController(
      api: api,
      buildRequest: () async => request(),
      serverId: 's',
      onApproved: (_) async => throw StateError('disk full'),
      wait: (d) async => clock = clock.add(d),
      now: () => clock,
    );
    await c.start();
    expect(c.stage, LinkingStage.failed);
  });

  test('ends when the server says the request is over or unknown', () async {
    for (final status in [LinkPollStatus.over, LinkPollStatus.unknown]) {
      final api = FakeApi([pending, LinkPoll(status)]);
      final c = make(api);
      await c.start();
      expect(c.stage, LinkingStage.expired, reason: '$status');
      expect(signedIn, isEmpty);
      expect(api.polled, hasLength(2), reason: '$status: it stops at once');
    }
  });

  test('ends when nobody approves it in time, asking only that long', () async {
    final api = FakeApi([pending]);
    final c = make(api);
    await c.start();
    expect(c.stage, LinkingStage.expired);
    // Five minutes, every two seconds.
    expect(api.polled.length, inInclusiveRange(149, 151));
  });

  test('keeps trying through a bad moment for the network', () async {
    final api = FakeApi([
      StateError('offline'),
      StateError('offline'),
      approved,
    ]);
    final c = make(api);
    await c.start();
    expect(c.stage, LinkingStage.approved);
    expect(api.polled, hasLength(3));
  });

  test('says when the server does not allow linking', () async {
    final api = FakeApi([pending])..createError = const LinkingUnavailable();
    final c = make(api);
    await c.start();
    expect(c.stage, LinkingStage.unavailable);
    expect(api.polled, isEmpty);
    expect(c.qrText, isNull);
  });

  test('says what went wrong if it cannot ask', () async {
    final api = FakeApi([pending])..createError = StateError('no route');
    final c = make(api);
    await c.start();
    expect(c.stage, LinkingStage.failed);
    expect(c.error, isNotEmpty);
    expect(c.qrText, isNull);
  });

  test('says what went wrong if it cannot make its keys', () async {
    build = () => throw StateError('no database');
    final api = FakeApi([pending]);
    final c = make(api);
    await c.start();
    expect(c.stage, LinkingStage.failed);
    expect(api.created, isEmpty);
  });

  test('can start again with a new request after one ran out', () async {
    final api = FakeApi([
      const LinkPoll(LinkPollStatus.over),
      pending,
      approved,
    ]);
    final c = make(api);
    await c.start();
    final first = c.qrText;
    expect(c.stage, LinkingStage.expired);

    await c.start();

    expect(c.stage, LinkingStage.approved);
    expect(c.qrText, isNot(first));
    expect(api.created, hasLength(2));
    expect(api.polled.last.$2, 'secret-2');
  });

  test('stops asking when cancelled, and never signs in after', () async {
    final polling = Completer<LinkPoll>();
    final api = _SlowApi(polling);
    final c = make(api);
    final run = c.start();
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);

    c.cancel();
    polling.complete(approved); // the answer arrives after cancelling
    await run;

    expect(c.stage, LinkingStage.idle);
    expect(signedIn, isEmpty);
  });

  test('does not start waiting if it was cancelled while asking', () async {
    final creating = Completer<void>();
    final api = _SlowCreateApi(creating);
    final c = make(api);
    final run = c.start();
    await Future<void>.delayed(Duration.zero);

    c.cancel();
    creating.complete(); // the server answers after cancelling
    await run;

    expect(c.stage, LinkingStage.idle);
    expect(c.qrText, isNull);
    expect(api.polled, isEmpty);
  });

  test('is silent after it is disposed', () async {
    final c = make(FakeApi([pending]));
    final run = c.start();
    await Future<void>.delayed(Duration.zero);
    c.dispose();
    await run;
    expect(signedIn, isEmpty);
  });
}

/// An API whose first poll is answered when the test says.
class _SlowApi extends FakeApi {
  final Completer<LinkPoll> answer;
  _SlowApi(this.answer) : super([]);

  @override
  Future<LinkPoll> poll(String id, String secret) => answer.future;
}

/// An API whose first request is answered when the test says.
class _SlowCreateApi extends FakeApi {
  final Completer<void> gate;
  _SlowCreateApi(this.gate) : super([pending]);

  @override
  Future<LinkCreated> create(Map<String, dynamic> body) async {
    await gate.future;
    return super.create(body);
  }
}
