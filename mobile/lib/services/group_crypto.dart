import 'dart:convert';
import 'dart:typed_data';

import 'package:libsignal_protocol_dart/libsignal_protocol_dart.dart';
import 'package:mobile/core/message_envelope.dart';

/// Thrown when a group message can't be read because we don't hold the key it
/// was encrypted with, yet: the sender's key hasn't reached us, or the message
/// was made with a key from before we joined.
class GroupKeyMissing implements Exception {
  final String groupId;
  final String senderId;

  const GroupKeyMissing(this.groupId, this.senderId);

  @override
  String toString() => 'No group key from $senderId in $groupId';
}

/// End-to-end encryption for group messages with sender keys: each member has
/// one key per group, hands it to the others over their direct sessions, and
/// encrypts what they send with it. See docs/GROUP_E2EE.md.
///
/// This holds no state of its own: the keys live in [store]. Like the Signal
/// ratchet, every call changes that state, so callers run them one at a time.
class GroupCrypto {
  GroupCrypto(this._store);

  final SenderKeyStore _store;

  // Ids are compared in lower case, so the same person is never two keys. Each
  // device of a person has a key of its own: two devices that shared one would
  // each move it on, and the others couldn't read both.
  SenderKeyName _name(String groupId, String userId, int device) =>
      SenderKeyName(
        groupId.toLowerCase(),
        SignalProtocolAddress(userId.toLowerCase(), device),
      );

  /// Whether we already have a key of our own for [groupId]. [device] is the
  /// number of this device (1 unless it was linked).
  Future<bool> hasOwnKey(String groupId, String myId, {int device = 1}) async =>
      !(await _store.loadSenderKey(_name(groupId, myId, device))).isEmpty;

  /// Whether we hold a key from [senderId]'s device [senderDevice] in
  /// [groupId], so can read what they send.
  Future<bool> hasKeyFrom(
    String groupId,
    String senderId, {
    int senderDevice = 1,
  }) async => !(await _store.loadSenderKey(
    _name(groupId, senderId, senderDevice),
  )).isEmpty;

  /// Our key for [groupId] in the form to hand to a member (base64), made if
  /// we have none yet. It starts at our key's current position, so someone who
  /// gets it can read what we send from now on, not what came before.
  Future<String> distribution(
    String groupId,
    String myId, {
    int device = 1,
  }) async {
    final message = await GroupSessionBuilder(
      _store,
    ).create(_name(groupId, myId, device));
    return base64Encode(message.serialize());
  }

  /// Keeps the key [senderId] handed us (base64) for [groupId]. A key we
  /// already hold is left alone, because taking it again would move its
  /// position forward and lose the messages in between. Throws a
  /// [FormatException] if it isn't a key.
  Future<void> accept(
    String groupId,
    String senderId,
    String encoded, {
    int senderDevice = 1,
  }) async {
    final Uint8List bytes;
    try {
      bytes = base64Decode(encoded);
    } on FormatException {
      throw const FormatException('Not a group key');
    }
    final SenderKeyDistributionMessageWrapper message;
    try {
      message = SenderKeyDistributionMessageWrapper.fromSerialized(bytes);
    } catch (_) {
      throw const FormatException('Not a group key');
    }
    final name = _name(groupId, senderId, senderDevice);
    final record = await _store.loadSenderKey(name);
    try {
      record.getSenderKeyStateById(message.id);
      return; // already ours
    } on InvalidKeyIdException {
      // A new key: fall through and keep it.
    }
    await GroupSessionBuilder(_store).process(name, message);
  }

  /// Throws our key for [groupId] away, so the next [distribution] or
  /// [encrypt] makes a new one. Done when someone leaves or is removed: they
  /// know the old key. Messages made with the old key stay readable for those
  /// who already hold it.
  Future<void> rotate(String groupId, String myId, {int device = 1}) =>
      _store.storeSenderKey(_name(groupId, myId, device), SenderKeyRecord());

  /// Encrypts [plaintext] for [groupId] with our key, making it if we have
  /// none, and returns the message content to send (a type-4 envelope).
  Future<String> encrypt(
    String groupId,
    String myId,
    String plaintext, {
    int device = 1,
  }) async {
    final name = _name(groupId, myId, device);
    await GroupSessionBuilder(_store).create(name);
    final bytes = await GroupCipher(
      _store,
      name,
    ).encrypt(Uint8List.fromList(utf8.encode(plaintext)));
    return MessageEnvelope(
      MessageEnvelope.senderKeyType,
      base64Encode(bytes),
    ).encode();
  }

  /// Reads a type-4 message [envelope] from [senderId] in [groupId]. Throws
  /// [GroupKeyMissing] if we don't hold the key it needs, and another error
  /// if it is damaged or isn't from [senderId].
  Future<String> decrypt(
    String groupId,
    String senderId,
    MessageEnvelope envelope, {
    int senderDevice = 1,
  }) async {
    if (!envelope.isSenderKey) {
      throw ArgumentError('Not a group message');
    }
    try {
      final bytes = await GroupCipher(
        _store,
        _name(groupId, senderId, senderDevice),
      ).decrypt(base64Decode(envelope.body));
      return utf8.decode(bytes);
    } on NoSessionException {
      throw GroupKeyMissing(groupId, senderId);
    } catch (e) {
      // The library throws an unexported InvalidMessageException, "No key
      // for: <id>", for a key id we don't hold: a key from before we joined,
      // or one that hasn't reached us. A test pins this text.
      if (e.toString().contains('No key for')) {
        throw GroupKeyMissing(groupId, senderId);
      }
      rethrow;
    }
  }
}
