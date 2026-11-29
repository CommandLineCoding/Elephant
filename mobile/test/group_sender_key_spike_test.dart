import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:libsignal_protocol_dart/libsignal_protocol_dart.dart';

/// Spike for group E2EE: two members exchange a sender key and a group message
/// round-trips, using only the library's in-memory stores.
void main() {
  Uint8List bytes(String s) => Uint8List.fromList(utf8.encode(s));
  String text(Uint8List b) => utf8.decode(b);

  test('a group message round-trips after the sender key is shared', () async {
    final aliceAddr = SignalProtocolAddress('alice', 1);
    final alice = InMemorySenderKeyStore();
    final bob = InMemorySenderKeyStore();
    final aliceName = SenderKeyName('group-1', aliceAddr);

    final dist = await GroupSessionBuilder(alice).create(aliceName);
    final wire = dist.serialize();
    await GroupSessionBuilder(bob).process(
      aliceName,
      SenderKeyDistributionMessageWrapper.fromSerialized(wire),
    );

    final aliceCipher = GroupCipher(alice, aliceName);
    final bobCipher = GroupCipher(bob, aliceName);
    final first = await aliceCipher.encrypt(bytes('hello group'));
    final second = await aliceCipher.encrypt(bytes('second message'));
    expect(text(await bobCipher.decrypt(first)), 'hello group');
    expect(text(await bobCipher.decrypt(second)), 'second message');
  });

  test('a member without the distribution message can not read it', () async {
    final aliceAddr = SignalProtocolAddress('alice', 1);
    final alice = InMemorySenderKeyStore();
    final carol = InMemorySenderKeyStore();
    final aliceName = SenderKeyName('group-1', aliceAddr);
    await GroupSessionBuilder(alice).create(aliceName);
    final ct = await GroupCipher(alice, aliceName).encrypt(bytes('secret'));
    await expectLater(
      GroupCipher(carol, aliceName).decrypt(ct),
      throwsA(anything),
    );
  });
}
