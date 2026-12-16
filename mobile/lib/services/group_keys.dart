import 'package:flutter/foundation.dart';
import 'package:mobile/core/message_payload.dart';

/// A member of a group, as far as group keys care.
class GroupMemberInfo {
  final String userId;

  /// Whether all of their devices can take part in encrypted groups.
  final bool supportsGroupE2EE;

  const GroupMemberInfo(this.userId, {this.supportsGroupE2EE = false});
}

/// The group key operations [GroupKeys] needs. The app's implementation is
/// [SignalService]; tests use their own.
abstract class GroupKeyCrypto {
  /// Our key for the group (base64), made if we have none.
  Future<String> distribution(String groupId);

  /// Keeps the key [senderId]'s device [senderDevice] handed us.
  Future<void> accept(
    String groupId,
    String senderId,
    String key, {
    int senderDevice = 1,
  });

  Future<bool> hasKeyFrom(
    String groupId,
    String senderId, {
    int senderDevice = 1,
  });

  /// Whether we already have a key of our own for the group.
  Future<bool> hasOwnKey(String groupId);

  /// Throws our key away, so the next one is new.
  Future<void> rotate(String groupId);
}

/// How group keys travel. Each member hands their key for a group to the
/// others inside an ordinary direct message that is silent (never shown, never
/// a notification), so the server needs nothing new. A member who lacks a key
/// asks for it the same way. See docs/GROUP_E2EE.md.
class GroupKeys {
  GroupKeys({
    required this.crypto,
    required this.sendDirect,
    required this.membersOf,
    required this.myId,
    this.myDevice,
    this.onKeyAccepted,
    this.catchUp,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  final GroupKeyCrypto crypto;

  /// Sends [text] to [userId] as a silent, encrypted direct message that
  /// lives for 28 days. Returns false if it couldn't be sent.
  final Future<bool> Function(String userId, String text) sendDirect;

  /// The group's members, as the server has them. Throws if it can't say.
  final Future<List<GroupMemberInfo>> Function(String groupId) membersOf;

  final String Function() myId;

  /// The number of this device. Keys from our own account's other devices are
  /// kept, ours are not. Without it, this is the first and only device.
  final Future<int> Function()? myDevice;

  /// Told when a key arrives, so a chat showing "waiting for the key" can
  /// read again.
  final void Function(String groupId, String senderId)? onKeyAccepted;

  /// Reads a person's direct chat and hands any key messages in it to
  /// [handle], to pick up ones that came while the app was closed.
  final Future<void> Function(String userId)? catchUp;

  final DateTime Function() _clock;

  /// How long to leave someone alone after asking them for a key, or after
  /// answering their request, so nobody can make us send keys in a loop.
  static const Duration cooldown = Duration(minutes: 2);

  final Map<String, DateTime> _lastAsked = {};
  final Map<String, DateTime> _lastAnswered = {};
  final Map<String, int> _accepted = {};

  /// Whether [payload] is a key message, which the app handles and never shows.
  static bool isKeyPayload(MessagePayload? payload) =>
      payload != null &&
      (payload.kind == MessagePayload.groupKeyKind ||
          payload.kind == MessagePayload.groupKeyRequestKind);

  String _id(String s) => s.toLowerCase();

  /// Hands our key for [groupId] to each of [userIds]. Someone who can't be
  /// reached is skipped, and they can ask for it later. Returns who it was
  /// sent to.
  ///
  /// [toOwnDevices] sends it to our own other devices (we are in [userIds]),
  /// which is how a device we linked later gets this device's key.
  Future<List<String>> shareWith(
    String groupId,
    Iterable<String> userIds, {
    bool toOwnDevices = false,
  }) async {
    final me = _id(myId());
    final targets = {
      for (final u in userIds)
        if (_id(u) != me || toOwnDevices) _id(u),
    };
    if (targets.isEmpty) return [];
    final key = await crypto.distribution(groupId);
    final text = MessagePayload.encode(MessagePayload.groupKeyKind, {
      'group': groupId,
      'skdm': key,
    }, text: '');
    final sent = <String>[];
    for (final user in targets) {
      try {
        if (await sendDirect(user, text)) {
          sent.add(user);
        } else {
          debugPrint("Group key not sent to $user: couldn't send");
        }
      } catch (e) {
        debugPrint("Group key not sent to $user: $e");
      }
    }
    return sent;
  }

  /// Our key for [groupId] to every other member.
  Future<List<String>> shareWithAll(String groupId) async {
    final members = await membersOf(groupId);
    return shareWith(groupId, [for (final m in members) m.userId]);
  }

  /// Asks [senderId] to send their key for [groupId] again, at most once in a
  /// while. They are the only one who can.
  Future<void> requestFrom(String groupId, String senderId) async {
    final key = '${_id(groupId)}/${_id(senderId)}';
    final last = _lastAsked[key];
    final now = _clock();
    if (last != null && now.difference(last) < cooldown) return;
    _lastAsked[key] = now;

    // First look for a key that is already waiting for us: it starts earlier
    // than a fresh one, so it reads more.
    final before = _accepted[key] ?? 0;
    try {
      await catchUp?.call(senderId);
    } catch (e) {
      debugPrint("Couldn't catch up with $senderId: $e");
    }
    if ((_accepted[key] ?? 0) > before) return;

    final text = MessagePayload.encode(MessagePayload.groupKeyRequestKind, {
      'group': groupId,
    }, text: '');
    try {
      await sendDirect(senderId, text);
    } catch (e) {
      debugPrint("Group key not requested from $senderId: $e");
    }
  }

  /// Handles a key message from [senderId]'s device [senderDevice]. It is only
  /// acted on if they are in that group; a request is answered at most once in
  /// a while. One from another of our own devices is a person's own, and is
  /// handled like anyone's.
  Future<void> handle(
    String senderId,
    MessagePayload payload, {
    int senderDevice = 1,
  }) async {
    final groupId = payload.field<String>('group');
    if (groupId == null || groupId.isEmpty || groupId.length > 64) return;
    final mine = _id(senderId) == _id(myId());
    if (mine && senderDevice == await (myDevice?.call() ?? Future.value(1))) {
      return; // this very device
    }

    final List<GroupMemberInfo> members;
    try {
      members = await membersOf(groupId);
    } catch (e) {
      debugPrint("Group key ignored, couldn't check the members: $e");
      return;
    }
    final ids = {for (final m in members) _id(m.userId)};
    if (!ids.contains(_id(senderId)) || !ids.contains(_id(myId()))) return;

    if (payload.kind == MessagePayload.groupKeyKind) {
      final key = payload.field<String>('skdm');
      if (key == null || key.isEmpty || key.length > 2048) return;
      try {
        await crypto.accept(groupId, senderId, key, senderDevice: senderDevice);
      } catch (e) {
        debugPrint("Group key from $senderId refused: $e");
        return;
      }
      final id = '${_id(groupId)}/${_id(senderId)}';
      _accepted[id] = (_accepted[id] ?? 0) + 1;
      onKeyAccepted?.call(groupId, senderId);
    } else if (payload.kind == MessagePayload.groupKeyRequestKind) {
      final key = '${_id(groupId)}/${_id(senderId)}';
      final last = _lastAnswered[key];
      final now = _clock();
      if (last != null && now.difference(last) < cooldown) return;
      _lastAnswered[key] = now;
      await shareWith(groupId, [senderId], toOwnDevices: mine);
    }
  }
}
