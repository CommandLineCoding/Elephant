import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:mobile/services/group_keys.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Remembers who we have handed our key for each group to, so we notice when
/// someone who has it is no longer in the group. Kept across restarts: a
/// member can be removed while the app is closed.
abstract class GroupKeyLedger {
  /// Who holds our current key for [groupId], or null if we never shared it.
  Future<Set<String>?> recipients(String groupId);

  Future<void> save(String groupId, Set<String> userIds);

  /// The groups we have shared a key in.
  Future<List<String>> groups();

  /// Forgets everything, at sign-out.
  Future<void> clear();
}

class PrefsGroupKeyLedger implements GroupKeyLedger {
  static const _prefix = 'group_key_recipients:';

  @override
  Future<Set<String>?> recipients(String groupId) async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getStringList('$_prefix${groupId.toLowerCase()}');
    return raw?.toSet();
  }

  @override
  Future<void> save(String groupId, Set<String> userIds) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList(
      '$_prefix${groupId.toLowerCase()}',
      userIds.toList()..sort(),
    );
  }

  @override
  Future<List<String>> groups() async {
    final prefs = await SharedPreferences.getInstance();
    return [
      for (final key in prefs.getKeys())
        if (key.startsWith(_prefix)) key.substring(_prefix.length),
    ];
  }

  @override
  Future<void> clear() async {
    final prefs = await SharedPreferences.getInstance();
    for (final key in prefs.getKeys().where((k) => k.startsWith(_prefix))) {
      await prefs.remove(key);
    }
  }
}

/// A group can't be written to: a member's app is too old to read encrypted
/// group messages.
class GroupNeedsUpdate implements Exception {
  const GroupNeedsUpdate();

  static const String message =
      'Someone in this group has an older version of Elephant. Ask them to '
      'update, then try again.';
}

/// Whether a group can be written to, and keeping our group key in step
/// with who is in the group. See docs/GROUP_E2EE.md.
///
/// Group messages are only sent encrypted, which needs every member's app to
/// support it.
class GroupEncryption {
  /// Kept in the ledger in place of the people who hold our key when it has to
  /// be changed but that didn't work yet. It is no one in the group.
  @visibleForTesting
  static const rotatePending = 'rotate-pending';

  /// Marks, in the ledger, someone whose copy of our key was refused.
  static const _undelivered = 'resend:';

  GroupEncryption({
    required this.keys,
    required this.ledger,
    required this.myId,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  final GroupKeys keys;
  final GroupKeyLedger ledger;
  final String Function() myId;
  final DateTime Function() _clock;

  /// How long the member list is trusted before it is fetched again.
  static const Duration memberCacheLife = Duration(seconds: 20);

  final Map<String, ({DateTime at, List<GroupMemberInfo> members})> _cache = {};
  final Map<String, Future<void>> _busy = {};

  String _id(String s) => s.toLowerCase();

  Future<List<GroupMemberInfo>> _members(
    String groupId, {
    bool fresh = false,
  }) async {
    final cached = _cache[_id(groupId)];
    if (!fresh &&
        cached != null &&
        _clock().difference(cached.at) < memberCacheLife) {
      return cached.members;
    }
    final members = await keys.membersOf(groupId);
    _cache[_id(groupId)] = (at: _clock(), members: members);
    return members;
  }

  /// The members who don't support encrypted groups yet. We always do.
  List<GroupMemberInfo> _unsupporting(List<GroupMemberInfo> members) => [
    for (final m in members)
      if (_id(m.userId) != _id(myId()) && !m.supportsGroupE2EE) m,
  ];

  /// Runs [task] after any earlier work on the same group, so a send and a
  /// membership change never both rotate or share at once.
  Future<T> _serial<T>(String groupId, Future<T> Function() task) {
    final key = _id(groupId);
    final previous = _busy[key] ?? Future<void>.value();
    final result = previous.then((_) => task());
    _busy[key] = result.then((_) {}, onError: (_) {});
    return result;
  }

  /// Our key for [groupId] didn't reach [userId] after all, so it is handed to
  /// them again with the next message. They stay listed as holding it (they may
  /// have an earlier copy), so their leaving still changes the key.
  Future<void> keyNotDelivered(String groupId, String userId) =>
      _serial(groupId, () async {
        final held = await ledger.recipients(groupId);
        if (held == null) return;
        await ledger.save(groupId, {...held, '$_undelivered${_id(userId)}'});
      });

  /// Gets the group ready for a message from us. Returns false when a member's
  /// app can't read encrypted messages, so nothing may be sent. Otherwise
  /// everyone who should hold our key does. Throws if the members can't be
  /// loaded.
  Future<bool> prepare(String groupId) => _serial(groupId, () async {
    final members = await _members(groupId);
    if (_unsupporting(members).isNotEmpty) return false;
    await _keepKeyInStep(groupId, members);
    return true;
  });

  /// The group's members changed (someone was added, removed, left or joined):
  /// rotate our key if someone who held it is gone, and hand it to anyone new.
  Future<void> membersChanged(String groupId) => _serial(groupId, () async {
    final members = await _members(groupId, fresh: true);
    if (_unsupporting(members).isNotEmpty) return;
    // Only a group we already have a key for needs anything: otherwise the
    // next message we send sets it up.
    if (await ledger.recipients(groupId) == null) return;
    await _keepKeyInStep(groupId, members);
  });

  /// One of our own devices was removed. It was handed the keys our other
  /// devices hold, and ours, so in every group we have a key in we make a new
  /// one and give it to everyone who remains. (Each of our devices does this
  /// for its own key.) A group that isn't encrypted yet has no key to change.
  Future<void> ownDeviceRemoved() async {
    for (final groupId in await ledger.groups()) {
      try {
        await _serial(groupId, () async {
          final members = await _members(groupId, fresh: true);
          if (_unsupporting(members).isNotEmpty) return;
          if (!await keys.crypto.hasOwnKey(groupId)) return;
          final others = {
            for (final m in members)
              if (_id(m.userId) != _id(myId())) _id(m.userId),
          };
          await keys.crypto.rotate(groupId);
          final sent = await keys.shareWith(groupId, others);
          await ledger.save(groupId, sent.toSet());
        });
      } catch (e) {
        // Note that the key has to change, so the next message in the group
        // (or change of members) makes a new one: the ledger now lists someone
        // who isn't in the group.
        debugPrint("Couldn't change our key in $groupId: $e");
        await ledger.save(groupId, {rotatePending});
      }
    }
  }

  Future<void> _keepKeyInStep(
    String groupId,
    List<GroupMemberInfo> members,
  ) async {
    final others = {
      for (final m in members)
        if (_id(m.userId) != _id(myId())) _id(m.userId),
    };
    var held = await ledger.recipients(groupId);
    if (held != null && !await keys.crypto.hasOwnKey(groupId)) {
      held = null; // the key is gone (a reset): hand out a new one
    }

    if (held == null) {
      final sent = await keys.shareWith(groupId, others);
      await ledger.save(groupId, sent.toSet());
      return;
    }
    final unsent = {
      for (final h in held)
        if (h.startsWith(_undelivered)) h.substring(_undelivered.length),
    };
    held = {
      for (final h in held)
        if (!h.startsWith(_undelivered)) h,
    };
    if (held.difference(others).isNotEmpty) {
      // Someone who has our key is no longer in the group: they know it, so
      // make a new one and give it to everyone who remains.
      await keys.crypto.rotate(groupId);
      final sent = await keys.shareWith(groupId, others);
      await ledger.save(groupId, sent.toSet());
      return;
    }
    // Hand it to anyone who joined, and retry anyone it didn't reach before.
    final missing = {
      ...others.difference(held),
      ...unsent.intersection(others),
    };
    if (missing.isEmpty) return;
    final sent = await keys.shareWith(groupId, missing);
    await ledger.save(groupId, {
      ...held,
      ...sent,
      for (final u in unsent.intersection(others))
        if (!sent.contains(u)) '$_undelivered$u',
    });
  }

  /// Forgets what we know, at sign-out.
  Future<void> reset() async {
    _cache.clear();
    await ledger.clear();
  }
}
