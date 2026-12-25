import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:libsignal_protocol_dart/libsignal_protocol_dart.dart';
import 'package:mobile/core/constants.dart';
import 'package:mobile/core/message_padding.dart';
import 'package:mobile/core/message_payload.dart';
import 'package:mobile/services/group_crypto.dart';
import 'package:mobile/services/signal_service.dart';

int bytes(String s) => utf8.encode(s).length;

void main() {
  group('pad', () {
    test('fills up to the next bucket', () {
      expect(bytes(MessagePadding.pad('')), 256);
      expect(bytes(MessagePadding.pad('hi')), 256);
      expect(bytes(MessagePadding.pad('a' * 256)), 256);
      expect(bytes(MessagePadding.pad('a' * 257)), 512);
      expect(bytes(MessagePadding.pad('a' * 600)), 1024);
      expect(bytes(MessagePadding.pad('a' * 1025)), 2048);
      expect(bytes(MessagePadding.pad('a' * 2048)), 2048);
    });

    test('a reaction and a short reply end up the same size', () {
      final reaction = MessagePayload.encode('reaction', {
        'messageId': 'b9f0c2a4-1d2e-4f5a-8b6c-7d8e9f0a1b2c',
        'emoji': '👍',
      }, text: '');
      expect(
        bytes(MessagePadding.pad(reaction)),
        bytes(MessagePadding.pad('ok')),
      );
    });

    test('counts bytes, not characters', () {
      final text = '😀' * 70; // 280 bytes, 70 characters
      expect(bytes(MessagePadding.pad(text)), 512);
    });

    test('never makes a message too big to send', () {
      // frame_budget_test checks that maxDirectMessageBytes fits in a frame.
      expect(
        MessagePadding.buckets.last,
        lessThanOrEqualTo(ServerLimits.maxDirectMessageBytes),
      );
    });

    test('adds nothing above the largest bucket', () {
      final long = 'a' * 3000;
      expect(MessagePadding.pad(long), long);
    });
  });

  group('strip', () {
    test('undoes pad', () {
      for (final text in ['', 'hello', 'line one\nline two', 'a' * 900, '😀']) {
        expect(MessagePadding.strip(MessagePadding.pad(text)), text);
      }
    });

    test('leaves text from apps that do not pad alone', () {
      expect(MessagePadding.strip('hello'), 'hello');
      expect(
        MessagePadding.strip('ends with a newline\n'),
        'ends with a newline\n',
      );
      expect(
        MessagePadding.strip('  starts with spaces'),
        '  starts with spaces',
      );
    });
  });

  group('older apps read padded messages', () {
    test('a hidden payload is still found', () {
      final content = MessagePayload.encode('vote', {
        'pollId': 'p1',
        'options': [0],
      }, text: 'my vote');
      final old = MessagePayload.split(MessagePadding.pad(content));
      expect(old.text, 'my vote');
      expect(old.payload?.kind, 'vote');
      expect(old.payload?.field<String>('pollId'), 'p1');
    });

    test('JSON (statuses, call signals) still parses', () {
      final json = jsonEncode({'type': 'offer', 'sdp': 'v=0'});
      expect(jsonDecode(MessagePadding.pad(json)), {
        'type': 'offer',
        'sdp': 'v=0',
      });
    });
  });

  group('group messages', () {
    const g = 'group-1';
    late GroupCrypto alice, me;

    setUp(() {
      alice = GroupCrypto(InMemorySenderKeyStore());
      me = GroupCrypto(InMemorySenderKeyStore());
      SignalService().useGroupCrypto(me);
    });

    test('a padded message reads without its padding', () async {
      await me.accept(g, 'alice', await alice.distribution(g, 'alice'));
      final content = await alice.encrypt(
        g,
        'alice',
        MessagePadding.pad('hello'),
      );
      expect(
        await SignalService().decodeIncoming('alice', content, groupId: g),
        'hello',
      );
    });

    test('padded messages of different lengths look the same size', () async {
      final short = await alice.encrypt(g, 'alice', MessagePadding.pad('ok'));
      final longer = await alice.encrypt(
        g,
        'alice',
        MessagePadding.pad('a longer reply that still fits the first size'),
      );
      expect(short.length, longer.length);
    });
  });
}
