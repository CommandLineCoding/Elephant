import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:libsignal_protocol_dart/libsignal_protocol_dart.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:mobile/models/linked_device.dart';
import 'package:mobile/core/device_notice.dart';
import 'package:mobile/core/message_envelope.dart';
import 'package:mobile/services/group_crypto.dart';
import 'package:mobile/core/message_padding.dart';
import 'package:mobile/services/group_encryption.dart';
import 'package:mobile/services/sqlite_signal_store.dart';
import 'package:mobile/services/db_services.dart';
import 'package:mobile/services/signal/device_directory.dart';
import 'package:mobile/services/signal/own_device.dart';

import 'api_services.dart';

/// Result of a contact-verification lookup.
class VerificationInfo {
  /// The number for the contact's first device (the one most people have).
  final String safetyNumber;
  final bool isVerified;

  /// A number for each device the contact has, lowest first: each device has an
  /// identity of its own, so each pair of devices has its own number.
  final List<({int device, String number})> devices;

  /// The devices that haven't been checked since they were added.
  final List<int> unverifiedDevices;

  const VerificationInfo({
    required this.safetyNumber,
    required this.isVerified,
    this.devices = const [],
    this.unverifiedDevices = const [],
  });
}

/// A direct message ready to send: one ciphertext when it is for one device,
/// or one for each device of the person and of our own other devices.
class DirectPayload {
  /// The ciphertext, when only one device is to read it.
  final String? content;

  /// One entry per device (`user_id`, `device`, `content`) for the several-
  /// device case; null otherwise.
  final List<Map<String, Object>>? copies;

  const DirectPayload.single(String this.content) : copies = null;
  const DirectPayload.fanOut(List<Map<String, Object>> this.copies)
    : content = null;

  bool get isFanOut => copies != null;
}

/// Client side of the Signal Protocol. The server (`/api/e2ee/*`) only stores
/// public keys; every private key stays in the local encrypted database.
class SignalService {
  static final SignalService _instance = SignalService._internal();
  factory SignalService() => _instance;

  final ApiService _api = ApiService();

  /// Which device of the account this phone is.
  final OwnDevice ownDevice = OwnDevice();

  /// Which devices each contact has, as last learned.
  final DeviceDirectory deviceDirectory = DeviceDirectory();

  /// Told when a contact turns out to have a device we hadn't heard of (not our
  /// own account's: that one is told another way), with its number(s).
  void Function(String userId, List<int> added)? onContactDevicesAdded;

  /// Told when one of our own account's devices has been removed: it held the
  /// group keys we gave out, so they have to be changed.
  void Function(List<int> removed)? onOwnDevicesRemoved;

  late SQLiteSignalStore _store;
  bool _isInitialized = false;

  /// Bundle fetches consume a one-time prekey on the server, so concurrent
  /// session setups for the same contact share one request.
  final Map<String, Future<List<int>>> _pendingSessions = {};

  static const int _initialPreKeyCount = 100;
  static const int _refillPreKeyCount = 50;
  static const int _signedPreKeyId = 0;
  static const String _nextPreKeyIdPref = 'signal_next_prekey_id';

  /// Signal state is a ratchet: every encrypt/decrypt mutates it, so all
  /// operations run one at a time.
  Future<void> _queue = Future.value();

  Future<T> _serial<T>(Future<T> Function() task) {
    final result = _queue.then((_) => task());
    _queue = result.then((_) {}, onError: (_) {});
    return result;
  }

  SignalService._internal();

  Future<void> initStore() async {
    if (_isInitialized) return;
    _store = SQLiteSignalStore();
    _isInitialized = true;
  }

  /// A device of a person. Each device has its own identity and sessions.
  SignalProtocolAddress _getAddress(String userId, [int device = 1]) =>
      SignalProtocolAddress(userId, device);

  // --- Key lifecycle ---

  /// Makes sure this device has an identity and that the server holds its
  /// public keys, topping up one-time prekeys when the server reports < 10.
  Future<void> ensureKeysPublished() async {
    await initStore();
    try {
      final generated = await _ensureIdentity();
      final requiresRefill = await _upload(includeLocalPreKeys: generated);
      if (requiresRefill) {
        await _refillPreKeys();
      }
    } catch (e) {
      debugPrint("E2EE: failed to publish keys: $e");
    }
  }

  /// Generates a fresh identity if none exists. Returns true when it did.
  Future<bool> _ensureIdentity() async {
    final db = await DatabaseHelper.instance.database;
    final existingKeys = await db.query('signal_local_keys', where: 'id = 1');
    if (existingKeys.isNotEmpty) return false;

    debugPrint("E2EE: generating a new identity");
    final identityKeyPair = generateIdentityKeyPair();
    final registrationId = generateRegistrationId(false);
    await _store.storeLocalData(identityKeyPair, registrationId);

    final signedPreKey = generateSignedPreKey(identityKeyPair, _signedPreKeyId);
    await _store.storeSignedPreKey(signedPreKey.id, signedPreKey);

    for (final preKey in generatePreKeys(0, _initialPreKeyCount)) {
      await _store.storePreKey(preKey.id, preKey);
    }

    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(_nextPreKeyIdPref, _initialPreKeyCount);
    return true;
  }

  /// Uploads identity and signed prekey. One-time prekeys are only sent when
  /// [includeLocalPreKeys] or [preKeys] is given, because the server appends
  /// them and re-sending would create duplicates.
  Future<bool> _upload({
    bool includeLocalPreKeys = false,
    List<PreKeyRecord>? preKeys,
  }) async {
    final res = await _api.uploadPrekeys({
      'device_id': await ownDevice.id(),
      ...await _publicKeys(
        includeLocalPreKeys: includeLocalPreKeys,
        preKeys: preKeys,
      ),
    });

    return ApiService.dataMap(res.data)['requires_refill'] == true;
  }

  /// This device's public keys, as the server takes them: the identity, the
  /// signed prekey and its signature, the one-time prekeys asked for, and what
  /// this app can do.
  Future<Map<String, dynamic>> _publicKeys({
    bool includeLocalPreKeys = false,
    List<PreKeyRecord>? preKeys,
  }) async {
    final identityKeyPair = await _store.getIdentityKeyPair();
    final signedPreKey = await _store.loadSignedPreKey(_signedPreKeyId);

    List<PreKeyRecord> oneTime = preKeys ?? [];
    if (includeLocalPreKeys) {
      final db = await DatabaseHelper.instance.database;
      final rows = await db.query('signal_prekeys');
      oneTime = rows
          .map(
            (row) =>
                PreKeyRecord.fromBuffer(base64Decode(row['record'] as String)),
          )
          .toList();
    }

    return {
      'identity_key': base64Encode(identityKeyPair.getPublicKey().serialize()),
      'signed_prekey': base64Encode(
        signedPreKey.getKeyPair().publicKey.serialize(),
      ),
      'signature': base64Encode(signedPreKey.signature),
      // What this app can do, said on every start so the server's copy follows
      // an update. Group encryption is why members can be added to groups.
      'features': ['group_e2ee'],
      'one_time_prekeys': oneTime
          .map(
            (k) => {
              'id': k.id,
              'content': base64Encode(k.getKeyPair().publicKey.serialize()),
            },
          )
          .toList(),
    };
  }

  /// What a new phone sends to ask to be linked to an account: its own public
  /// keys, made here and kept on this phone, and a name. The identity is made
  /// now if there isn't one, which is why a phone that has keys from another
  /// account must be wiped first.
  Future<Map<String, dynamic>> buildLinkRequest(String deviceName) async {
    await initStore();
    await _ensureIdentity();
    return {
      'name': deviceName,
      ...await _publicKeys(includeLocalPreKeys: true),
    };
  }

  Future<void> _refillPreKeys() async {
    final prefs = await SharedPreferences.getInstance();
    int nextId = prefs.getInt(_nextPreKeyIdPref) ?? 0;

    // Installs from before the counter existed: start past every used id.
    if (nextId < _initialPreKeyCount) {
      final db = await DatabaseHelper.instance.database;
      final maxRow = await db.rawQuery(
        'SELECT MAX(key_id) AS max_id FROM signal_prekeys',
      );
      final maxLocal = (maxRow.first['max_id'] as int?) ?? 0;
      nextId = maxLocal + 1 > _initialPreKeyCount
          ? maxLocal + 1
          : _initialPreKeyCount;
    }

    final batch = generatePreKeys(nextId, _refillPreKeyCount);
    for (final preKey in batch) {
      await _store.storePreKey(preKey.id, preKey);
    }
    await prefs.setInt(_nextPreKeyIdPref, nextId + _refillPreKeyCount);
    await _upload(preKeys: batch);
    debugPrint("E2EE: uploaded ${batch.length} new one-time prekeys");
  }

  /// Wipes this account's keys on the server (password re-auth), then
  /// generates and publishes a fresh identity. Existing sessions end.
  Future<void> resetAllKeys(String password) async {
    await initStore();
    await _api.resetEncryptionKeys(password);
    await DatabaseHelper.instance.wipeSignalState();
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_nextPreKeyIdPref);
    await ensureKeysPublished();
  }

  /// Deletes local keys, e.g. when a different account signs in on this device.
  Future<void> wipeLocalKeys() async {
    await DatabaseHelper.instance.wipeSignalState();
    forgetDecoded();
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_nextPreKeyIdPref);
    // Who held our group keys goes with the keys.
    await PrefsGroupKeyLedger().clear();
    // And so does which device this was, and who else has which.
    await ownDevice.reset();
    await deviceDirectory.clear();
  }

  // --- Sessions ---

  /// Makes sure there is a session with at least one device of the person.
  Future<bool> establishSessionIfNeeded(String remoteUserId) async =>
      (await establishSessions(remoteUserId)).isNotEmpty;

  /// Makes sure there is a session with each device the person has, and says
  /// which devices those are (none if they have no keys). The list is the one
  /// this phone last learned: if it is wrong the server says so when a message
  /// goes out, and [refreshDevices] fetches the real one.
  Future<List<int>> establishSessions(String remoteUserId) {
    return _pendingSessions[remoteUserId] ??= _establishSessions(remoteUserId)
        .whenComplete(() {
          _pendingSessions.remove(remoteUserId);
        });
  }

  Future<List<int>> _establishSessions(String remoteUserId) async {
    await initStore();
    final known = await deviceDirectory.devicesOf(remoteUserId);
    if (known != null && known.isNotEmpty) {
      var complete = true;
      for (final device in known) {
        if (!await _store.containsSession(_getAddress(remoteUserId, device))) {
          complete = false;
          break;
        }
      }
      if (complete) return known;
    } else if (await _store.containsSession(_getAddress(remoteUserId, 1))) {
      // A contact from before several devices: assume the one device. If they
      // have more, the server says so with the first message.
      return [1];
    }
    return refreshDevices(remoteUserId);
  }

  /// Asks the server for the person's devices and sets up a session with each
  /// one we don't have. Asking uses up one one-time prekey of each device, so
  /// this is only done when the list is unknown or known to be out of date.
  ///
  /// For our own account, pass [except]: this device's number. It is listed but
  /// gets no session, as there is no session with ourselves.
  Future<List<int>> refreshDevices(String remoteUserId, {int? except}) async {
    await initStore();
    try {
      // What we knew before building any session, or the sessions we are about
      // to build would make a new contact look like one we already had.
      final before = devicesKnownBefore(
        listed: await deviceDirectory.devicesOf(remoteUserId),
        hasFirstSession: await _store.containsSession(
          _getAddress(remoteUserId, 1),
        ),
      );
      final response = await _api.getPrekeyBundles(remoteUserId);
      final list = ApiService.dataMap(response.data)['devices'];
      if (list is! List || list.isEmpty) return [];

      final numbers = <int>[];
      for (final item in list) {
        final data = Map<String, dynamic>.from(item as Map);
        final device = (data['device_number'] as num?)?.toInt() ?? 1;
        if (device != except) {
          final address = _getAddress(remoteUserId, device);
          if (!await _store.containsSession(address)) {
            if (!await _buildSession(address, data)) continue;
          }
        }
        numbers.add(device);
      }
      numbers.sort();
      await deviceDirectory.remember(remoteUserId, numbers);
      final added = devicesAdded(before, numbers);
      if (except == null && added != null && added.isNotEmpty) {
        onContactDevicesAdded?.call(remoteUserId, added);
      }
      final removed = devicesRemoved(before, numbers);
      if (except != null && removed != null && removed.isNotEmpty) {
        onOwnDevicesRemoved?.call(removed);
      }
      return numbers;
    } on DioException catch (e) {
      if (e.response?.statusCode == 404) {
        if (except != null) {
          // Our own account, on a server without the list: just this device.
          await deviceDirectory.remember(remoteUserId, [except]);
          return [except];
        }
        // No keys, or a server that doesn't have the list yet: one device.
        return await _establishSingleSession(remoteUserId) ? [1] : [];
      }
      debugPrint("E2EE: bundle fetch failed for $remoteUserId: ${e.message}");
      return [];
    } catch (e) {
      debugPrint("E2EE: session setup with $remoteUserId failed: $e");
      return [];
    }
  }

  /// The way before several devices: one bundle, for the first device.
  Future<bool> _establishSingleSession(String remoteUserId) async {
    final address = _getAddress(remoteUserId, 1);
    if (await _store.containsSession(address)) return true;
    try {
      final response = await _api.getPrekeyBundle(remoteUserId);
      return await _buildSession(address, ApiService.dataMap(response.data));
    } on DioException catch (e) {
      debugPrint(
        e.response?.statusCode == 404
            ? "E2EE: $remoteUserId has not published keys yet"
            : "E2EE: bundle fetch failed for $remoteUserId: ${e.message}",
      );
      return false;
    } catch (e) {
      debugPrint("E2EE: session setup with $remoteUserId failed: $e");
      return false;
    }
  }

  /// Builds a session with the device [address] from its prekey bundle, as the
  /// server sent it. False if the bundle is incomplete.
  Future<bool> _buildSession(
    SignalProtocolAddress address,
    Map<String, dynamic> data,
  ) async {
    final identityKeyStr = data['identity_key'];
    final signedPreKeyStr = data['signed_prekey'];
    final signatureStr = data['signature'];
    if (identityKeyStr == null ||
        signedPreKeyStr == null ||
        signatureStr == null) {
      debugPrint("E2EE: bundle for ${address.getName()} is incomplete");
      return false;
    }

    // One-time prekeys run out; X3DH still works with the signed prekey.
    final otpBody = data['one_time_prekey_body'] as String?;
    final otpId = data['one_time_prekey_id'] as int?;

    final bundle = PreKeyBundle(
      0,
      address.getDeviceId(),
      otpBody != null ? otpId : null,
      otpBody != null ? Curve.decodePoint(base64Decode(otpBody), 0) : null,
      _signedPreKeyId,
      Curve.decodePoint(base64Decode(signedPreKeyStr), 0),
      base64Decode(signatureStr),
      IdentityKey(Curve.decodePoint(base64Decode(identityKeyStr), 0)),
    );

    await SessionBuilder(
      _store,
      _store,
      _store,
      _store,
      address,
    ).processPreKeyBundle(bundle);
    return true;
  }

  /// Our own other devices (not this one), with a session for each. Asked of
  /// the server once and remembered; the server says when it changes.
  Future<List<int>> _otherOwnDevices(String myId) async {
    final mine = await ownDevice.number();
    var known = await deviceDirectory.devicesOf(myId);
    if (known != null) {
      for (final device in known) {
        if (device != mine &&
            !await _store.containsSession(_getAddress(myId, device))) {
          known = null; // a device we have no session with yet
          break;
        }
      }
    }
    known ??= await refreshDevices(myId, except: mine);
    return known.where((d) => d != mine).toList();
  }

  /// [text] ready to send to [targetId]: one ciphertext if that person and we
  /// each have one device, otherwise one copy for each device of theirs and
  /// each of our own other devices (see docs/MULTI_DEVICE.md). Null if they
  /// have no keys to encrypt to.
  Future<DirectPayload?> prepareDirect(
    String myId,
    String targetId,
    String text,
  ) async {
    await initStore();
    if (targetId.toLowerCase() == myId.toLowerCase()) {
      // To ourselves: a copy for each of our other devices, as the server
      // takes a note to yourself.
      final others = await _otherOwnDevices(myId);
      if (others.isEmpty) return null;
      return DirectPayload.fanOut([
        for (final device in others)
          {
            'user_id': myId,
            'device': device,
            'content': await encryptDirect(myId, text, device: device),
          },
      ]);
    }
    final theirs = await establishSessions(targetId);
    if (theirs.isEmpty) return null;
    final mine = await _otherOwnDevices(myId);

    if (theirs.length == 1 && mine.isEmpty) {
      return DirectPayload.single(
        await encryptDirect(targetId, text, device: theirs.first),
      );
    }
    final copies = <Map<String, Object>>[];
    for (final device in theirs) {
      copies.add({
        'user_id': targetId,
        'device': device,
        'content': await encryptDirect(targetId, text, device: device),
      });
    }
    for (final device in mine) {
      copies.add({
        'user_id': myId,
        'device': device,
        'content': await encryptDirect(myId, text, device: device),
      });
    }
    return DirectPayload.fanOut(copies);
  }

  /// Learns the devices [targetId] and our own account have now, for a message
  /// the server refused because it didn't cover all of them.
  Future<void> refreshFor(String targetId, String myId) async {
    final mine = await ownDevice.number();
    if (targetId.toLowerCase() != myId.toLowerCase()) {
      await refreshDevices(targetId);
    }
    await refreshDevices(myId, except: mine);
  }

  /// The server said which devices [lists] (user ID to device numbers) have
  /// now, because a message was sent to a list that was out of date. Learns
  /// them and sets up a session with each device that is new.
  /// Learns the devices on our own account from the server, and sets up what
  /// changed: a device that was added gets a session, and one that was removed
  /// is noticed (see [onOwnDevicesRemoved]). The list we kept is left in place
  /// until then, which is how a removal is told from a list we never had.
  Future<void> syncOwnDevices(String myId) async {
    try {
      final res = await _api.getLinkedDevices();
      final numbers = <int>[
        for (final entry in ApiService.dataList(res.data))
          if (LinkedDevice.fromJson(entry) case final device?) device.number,
      ];
      if (numbers.isEmpty) return;
      await syncDevices({myId: numbers}, myId);
    } catch (e) {
      // The next send finds out: the server says when the list is out of date.
      debugPrint("E2EE: couldn't load our own devices: $e");
    }
  }

  Future<void> syncDevices(Map<String, List<int>> lists, String myId) async {
    final mine = await ownDevice.number();
    for (final entry in lists.entries) {
      final isMe = entry.key.toLowerCase() == myId.toLowerCase();
      final known = await deviceDirectory.devicesOf(entry.key);
      var current = known != null && _sameDevices(known, entry.value);
      if (current) {
        for (final device in entry.value) {
          if (isMe && device == mine) continue;
          if (!await _store.containsSession(_getAddress(entry.key, device))) {
            current = false;
            break;
          }
        }
      }
      if (current) continue;
      await refreshDevices(entry.key, except: isMe ? mine : null);
    }
  }

  static bool _sameDevices(List<int> a, List<int> b) {
    final x = [...a]..sort(), y = [...b]..sort();
    if (x.length != y.length) return false;
    for (var i = 0; i < x.length; i++) {
      if (x[i] != y[i]) return false;
    }
    return true;
  }

  /// Starts over with a contact: forgets the session and the pinned identity
  /// key (so a reinstalled contact is trusted again), then builds a new one.
  Future<bool> forceResetSession(String remoteUserId) async {
    await initStore();
    await _store.deleteAllSessions(remoteUserId);
    final db = await DatabaseHelper.instance.database;
    await db.delete(
      'signal_identities',
      where: 'address = ? OR address LIKE ?',
      whereArgs: [remoteUserId, '$remoteUserId/%'],
    );
    await deviceDirectory.forget(remoteUserId);
    return establishSessionIfNeeded(remoteUserId);
  }

  Future<void> clearAllSessions() async {
    final db = await DatabaseHelper.instance.database;
    await db.delete('signal_sessions');
  }

  // --- Encryption ---

  /// Encrypts [plaintext] for one device of a contact and returns the wire
  /// envelope. Without [device] it is the contact's first device, which is the
  /// only one for most people.
  Future<String> encryptDirect(
    String remoteUserId,
    String plaintext, {
    int? device,
  }) async {
    final number =
        device ?? (await deviceDirectory.devicesOf(remoteUserId))?.first ?? 1;
    return _serial(() => _encrypt(remoteUserId, number, plaintext));
  }

  Future<String> _encrypt(
    String remoteUserId,
    int device,
    String plaintext,
  ) async {
    await initStore();
    final cipher = SessionCipher(
      _store,
      _store,
      _store,
      _store,
      _getAddress(remoteUserId, device),
    );
    final message = await cipher.encrypt(
      Uint8List.fromList(utf8.encode(MessagePadding.pad(plaintext))),
    );
    return MessageEnvelope(
      message.getType(),
      base64Encode(message.serialize()),
    ).encode();
  }

  /// Tests read direct messages with this, in place of a Signal session.
  @visibleForTesting
  String Function(String body)? directReader;

  /// Tests read group messages with this, in place of sender keys.
  @visibleForTesting
  String Function(String body)? groupReader;

  /// Texts decrypted lately (or being decrypted), by sender and ciphertext. A
  /// ratchet reads a message once, and the same one can arrive live and in a
  /// history page at the same time.
  final Map<String, Future<String>> _decoded = {};
  static const int _decodedKept = 200;

  /// Turns wire content into readable text. Only encrypted content is read: a
  /// Signal envelope in a direct chat (no [groupId]), a sender-key envelope in a
  /// group. Anything else, and any failure, becomes a [MessageEnvelope.locked]
  /// placeholder instead of throwing.
  Future<String> decodeIncoming(
    String senderId,
    String content, {
    String? groupId,
    int senderDevice = 1,
  }) async {
    final envelope = MessageEnvelope.tryParse(content);
    final direct = groupId == null || groupId.isEmpty;
    if (envelope == null ||
        !(direct ? envelope.isSignal : envelope.isSenderKey)) {
      return MessageEnvelope.locked(MessageEnvelope.notEncrypted);
    }

    final key =
        '${senderId.toLowerCase()}/$senderDevice/${groupId?.toLowerCase()}/$content';
    final known = _decoded[key];
    if (known != null) return known;
    final reading = _decode(senderId, envelope, groupId, senderDevice);
    _decoded[key] = reading;
    while (_decoded.length > _decodedKept) {
      _decoded.remove(_decoded.keys.first);
    }
    final text = await reading;
    // A failure may succeed later, once a key arrives.
    if (MessageEnvelope.isUnreadable(text)) _decoded.remove(key);
    return text;
  }

  /// Forgets the decrypted texts held in memory, at sign-out.
  void forgetDecoded() => _decoded.clear();

  Future<String> _decode(
    String senderId,
    MessageEnvelope envelope,
    String? groupId,
    int senderDevice,
  ) async {
    if (envelope.isSenderKey) {
      final reader = groupReader;
      if (reader != null) return reader(envelope.body);
      return _decodeGroup(groupId, senderId, senderDevice, envelope);
    }

    final reader = directReader;
    if (reader != null) return reader(envelope.body);

    try {
      return await _serial(() => _decrypt(senderId, senderDevice, envelope));
    } catch (e) {
      debugPrint("E2EE: decrypt failed from $senderId: $e");
      final error = e.toString();
      if (error.contains('UntrustedIdentity')) {
        return MessageEnvelope.locked(
          'Safety number changed. Reset the secure session to read new messages.',
        );
      }
      if (error.contains('DuplicateMessage')) {
        return MessageEnvelope.locked(
          'Message already decrypted on this device',
        );
      }
      if (error.contains('NoSession') ||
          error.contains('InvalidKeyId') ||
          error.contains('Bad Mac')) {
        return MessageEnvelope.locked('Encrypted for a previous session');
      }
      return MessageEnvelope.locked('Unable to decrypt this message');
    }
  }

  // --- Group messages ---

  /// Told when a group message can't be read because the sender's key hasn't
  /// reached us, so the app can ask for it.
  void Function(String groupId, String senderId)? onGroupKeyMissing;

  GroupCrypto? _groupCrypto;

  /// Tests use group keys held in memory instead of the app's database.
  @visibleForTesting
  void useGroupCrypto(GroupCrypto crypto) => _groupCrypto = crypto;

  Future<GroupCrypto> _group() async {
    await initStore();
    return _groupCrypto ??= GroupCrypto(_store);
  }

  Future<String> _decodeGroup(
    String? groupId,
    String senderId,
    int senderDevice,
    MessageEnvelope envelope,
  ) async {
    if (groupId == null) {
      return MessageEnvelope.locked('Unable to decrypt this message');
    }
    try {
      return MessagePadding.strip(
        await _serial(
          () async => (await _group()).decrypt(
            groupId,
            senderId,
            envelope,
            senderDevice: senderDevice,
          ),
        ),
      );
    } on GroupKeyMissing {
      onGroupKeyMissing?.call(groupId, senderId);
      return MessageEnvelope.locked(MessageEnvelope.waitingForKey);
    } catch (e) {
      debugPrint("E2EE: group decrypt failed from $senderId: $e");
      return MessageEnvelope.locked('Unable to decrypt this message');
    }
  }

  /// Encrypts [plaintext] for the group with our key, making it if we have none.
  Future<String> encryptGroup(String groupId, String myId, String plaintext) =>
      _serial(() async {
        final device = await ownDevice.number();
        return (await _group()).encrypt(
          groupId,
          myId,
          MessagePadding.pad(plaintext),
          device: device,
        );
      });

  /// Our key for the group (base64), to hand to a member. Each of our devices
  /// has a key of its own.
  Future<String> groupKeyDistribution(String groupId, String myId) =>
      _serial(() async {
        final device = await ownDevice.number();
        return (await _group()).distribution(groupId, myId, device: device);
      });

  /// Keeps the key [senderId]'s device [senderDevice] handed us for the group.
  Future<void> acceptGroupKey(
    String groupId,
    String senderId,
    String key, {
    int senderDevice = 1,
  }) => _serial(
    () async => (await _group()).accept(
      groupId,
      senderId,
      key,
      senderDevice: senderDevice,
    ),
  );

  Future<bool> hasGroupKeyFrom(
    String groupId,
    String senderId, {
    int senderDevice = 1,
  }) => _serial(
    () async => (await _group()).hasKeyFrom(
      groupId,
      senderId,
      senderDevice: senderDevice,
    ),
  );

  Future<bool> hasOwnGroupKey(String groupId, String myId) => _serial(() async {
    final device = await ownDevice.number();
    return (await _group()).hasOwnKey(groupId, myId, device: device);
  });

  /// Throws our key for the group away, so the next one is new.
  Future<void> rotateGroupKey(String groupId, String myId) => _serial(() async {
    final device = await ownDevice.number();
    return (await _group()).rotate(groupId, myId, device: device);
  });

  Future<String> _decrypt(
    String senderId,
    int senderDevice,
    MessageEnvelope envelope,
  ) async {
    await initStore();
    final cipher = SessionCipher(
      _store,
      _store,
      _store,
      _store,
      _getAddress(senderId, senderDevice),
    );
    final bytes = base64Decode(envelope.body);

    final Uint8List plaintext;
    if (envelope.type == CiphertextMessage.prekeyType) {
      plaintext = await cipher.decrypt(PreKeySignalMessage(bytes));
    } else {
      plaintext = await cipher.decryptFromSignal(
        SignalMessage.fromSerialized(bytes),
      );
    }
    return MessagePadding.strip(utf8.decode(plaintext));
  }

  // --- Verification ---

  /// Safety number for this pair of users plus the server-side verified flag.
  /// Returns null when no secure session can be established.
  Future<VerificationInfo?> getVerification(
    String localUserId,
    String remoteUserId,
  ) async {
    await initStore();
    if (!await establishSessionIfNeeded(remoteUserId)) return null;

    final devices = await deviceDirectory.devicesOf(remoteUserId) ?? [1];
    final localKeyPair = await _store.getIdentityKeyPair();
    final numbers = <({int device, String number})>[];
    for (final device in devices) {
      final remoteIdentity = await _store.getIdentity(
        _getAddress(remoteUserId, device),
      );
      if (remoteIdentity == null) continue;
      final fingerprint = NumericFingerprintGenerator(5200).createFor(
        1,
        Uint8List.fromList(utf8.encode(localUserId)),
        localKeyPair.getPublicKey(),
        Uint8List.fromList(utf8.encode(remoteUserId)),
        remoteIdentity,
      );
      numbers.add((
        device: device,
        number: fingerprint.displayableFingerprint.getDisplayText(),
      ));
    }
    if (numbers.isEmpty) return null;

    bool serverVerified = false;
    try {
      final res = await _api.getVerification(remoteUserId);
      serverVerified = ApiService.dataMap(res.data)['is_verified'] == true;
    } catch (e) {
      debugPrint("E2EE: verification lookup failed: $e");
    }

    final checked = await _checkedDevices(remoteUserId);
    final state = verificationOf(
      serverVerified: serverVerified,
      devices: [for (final n in numbers) n.device],
      verified: checked,
    );
    return VerificationInfo(
      safetyNumber: numbers.first.number,
      isVerified: state.verified,
      devices: numbers,
      unverifiedDevices: state.unverified,
    );
  }

  static String _checkedKey(String userId) =>
      'verified_devices:${userId.toLowerCase()}';

  /// The devices of a contact the person marked as verified, or null if they
  /// verified before devices were told apart.
  Future<Set<int>?> _checkedDevices(String remoteUserId) async {
    final saved = (await SharedPreferences.getInstance()).getStringList(
      _checkedKey(remoteUserId),
    );
    return saved == null
        ? null
        : {
            for (final s in saved)
              if (int.tryParse(s) case final n?) n,
          };
  }

  Future<void> setVerified(String remoteUserId, bool isVerified) async {
    await _api.setVerification(remoteUserId, isVerified);
    // Marking someone verified covers the devices they have now: one they add
    // later has to be checked on its own.
    final prefs = await SharedPreferences.getInstance();
    if (isVerified) {
      final devices = await deviceDirectory.devicesOf(remoteUserId) ?? [1];
      await prefs.setStringList(_checkedKey(remoteUserId), [
        for (final d in devices) '$d',
      ]);
    } else {
      await prefs.remove(_checkedKey(remoteUserId));
    }
  }
}
