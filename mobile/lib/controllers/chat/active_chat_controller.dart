import '../../core/device_notice.dart';
import 'dart:async';
import 'dart:convert';
import 'package:dio/dio.dart' show Response;
import 'package:flutter/foundation.dart' show setEquals;
import 'package:flutter/material.dart';
import 'package:mobile/core/constants.dart';
import 'package:mobile/controllers/chat/chat_meta.dart';
import 'package:mobile/core/disappearing.dart';
import 'package:mobile/core/link_preview.dart';
import 'package:mobile/core/message_envelope.dart';
import 'package:mobile/core/message_payload.dart';
import 'package:mobile/core/poll.dart';
import 'package:mobile/core/shared_contact.dart';
import 'package:mobile/core/shared_location.dart';
import 'package:mobile/services/group_encryption.dart';
import 'package:mobile/services/group_keys.dart';
import 'package:mobile/services/group_posting.dart';
import 'package:mobile/services/chat/chat_sync_service.dart';
import 'package:mobile/services/starred_messages.dart';
import 'package:mobile/services/signal_service.dart';
import 'package:sqflite_sqlcipher/sqflite.dart';
import 'package:uuid/uuid.dart';
import '../../models/message.dart';
import '../../services/api_services.dart';
import '../../services/ws_service.dart';
import '../../services/db_services.dart';

class ActiveChatController extends ChangeNotifier {
  final ApiService _api = ApiService();
  final WebSocketService _ws = WebSocketService();
  final Uuid _uuid = const Uuid();

  /// Resolves the signed-in user's ID (set from main.dart).
  String Function() currentUserIdProvider = () => '';
  String get _myId => currentUserIdProvider();

  bool isLoadingMore = false;
  bool hasMoreMessages = true;

  /// Set when loading the chat's history failed, either the latest page or
  /// an older one. Cached messages stay visible; [retryHistory] tries again.
  String? historyError;
  int _currentRequestId = 0;
  List<Message> _activeChat = [];
  List<Message>? _visibleChat;
  ChatMeta? _meta;
  DisappearAfter? _timer;
  String? currentChatUserId;
  bool isPeerTyping = false;
  bool isPeerOnline = false;
  bool isChatHistoryLoading = false;
  bool isCurrentChatGroup = false;
  int chatOpenCount = 0;

  /// Every message of the open chat, oldest first, including actions
  /// (reactions, votes, pins) that aren't shown as messages.
  List<Message> get activeChat => _activeChat;

  set activeChat(List<Message> messages) {
    _activeChat = messages;
    _visibleChat = null;
    _meta = null;
    _timer = null;
  }

  Set<String>? _groupAdmins;

  /// Tells the controller who the open group's admins are (lowercase user IDs),
  /// since only their pins count. Null while unknown.
  void updateGroupAdmins(Set<String>? admins) {
    if (setEquals(admins, _groupAdmins)) return;
    _groupAdmins = admins;
    _meta = null;
    _timer = null;
  }

  /// What the open chat's actions add up to (reactions, pins).
  ChatMeta get meta => _meta ??= ChatMeta.from(
    _activeChat,
    _myId,
    isGroup: isCurrentChatGroup,
    admins: _groupAdmins,
  );

  /// How long new messages in the open chat last: its latest timer message, in
  /// a group only an admin's.
  DisappearAfter get disappearAfter => _timer ??= currentTimer(
    _withTimers(_storedTimers, _activeChat),
    _myId,
    isGroup: isCurrentChatGroup,
    admins: _groupAdmins,
  );

  /// The open chat's timer messages kept on this phone, which may be older
  /// than any message that is loaded.
  List<Message> _storedTimers = [];

  /// Who may post in a group, and so whose timer counts. Tests replace it.
  AdminsOnlyRule postingRule = AdminsOnlyRule.instance;

  /// [stored] and [loaded] messages together, oldest first.
  static List<Message> _withTimers(List<Message> stored, List<Message> loaded) {
    if (stored.isEmpty) return loaded;
    final byId = {
      for (final m in stored) m.id: m,
      for (final m in loaded)
        if (timerOf(m.payload) != null) m.id: m,
    };
    return byId.values.toList()
      ..sort((a, b) => a.createdAt.compareTo(b.createdAt));
  }

  Future<List<Message>> _timerMessages(String chatId) async {
    try {
      final db = await DatabaseHelper.instance.database;
      final rows = await db.query(
        'messages',
        where:
            'chat_id = ? COLLATE NOCASE AND content LIKE ? AND deleted_at IS NULL',
        whereArgs: [chatId, '%elephant:v1:msg:%'],
        orderBy: 'created_at ASC',
      );
      return [
        for (final m in rows.map(Message.fromRow))
          if (timerOf(m.payload) != null) m,
      ];
    } catch (e) {
      debugPrint("Couldn't read a chat's timer: $e");
      return const [];
    }
  }

  /// How long a new message in [chatId] lasts, open or not. Null if it is a
  /// group whose admins can't be learned now.
  Future<DisappearAfter?> timerFor(
    String chatId, {
    required bool isGroup,
  }) async {
    final open = chatId == currentChatUserId;
    final messages = _withTimers(
      await _timerMessages(chatId),
      open ? _activeChat : const [],
    );
    if (!messages.any((m) => timerOf(m.payload) != null)) {
      return DisappearAfter.off;
    }
    Set<String>? admins;
    if (isGroup) {
      admins =
          (open ? _groupAdmins : null) ??
          (await postingRule.rightsIn(chatId))?.admins;
      if (admins == null) return null;
    }
    return currentTimer(messages, _myId, isGroup: isGroup, admins: admins);
  }

  /// Sets the open chat's timer by sending a timer message. Returns an error to
  /// show, or null on success.
  Future<String?> setDisappearing(DisappearAfter after) async {
    final targetId = currentChatUserId;
    if (targetId == null) return null;
    final (data, text) = timerPayload(after);
    final (error, _) = await sendTo(
      targetId,
      isGroup: isCurrentChatGroup,
      text: MessagePayload.encode('timer', data, text: text),
    );
    return error;
  }

  /// Takes the messages that have disappeared out of the open chat.
  void pruneExpired([DateTime? now]) {
    final at = now ?? DateTime.now();
    if (!_activeChat.any((m) => m.isExpired(at))) return;
    activeChat = [
      for (final m in _activeChat)
        if (!m.isExpired(at)) m,
    ];
    notifyListeners();
  }

  /// Whether we can pin or unpin in the open chat: anyone in a direct chat,
  /// admins in a group.
  bool get canPin =>
      !isCurrentChatGroup ||
      (_groupAdmins?.contains(_myId.trim().toLowerCase()) ?? false);

  /// What the message list shows: [activeChat] without the actions and the
  /// silent messages that can't be read.
  List<Message> get visibleChat =>
      _visibleChat ??= _activeChat.where((m) => !m.isHidden).toList();

  void refreshUI() => notifyListeners();

  /// Called after the signed-in user edits a message, so the inbox can show the
  /// new text (set from main.dart).
  Future<void> Function(String chatId, String messageId, String text)?
  onMessageEdited;

  /// Applies an edit someone else made, pushed over the WebSocket, to the open
  /// chat.
  void applyRemoteEdit(String messageId, String content, DateTime editedAt) {
    final updated = withEditApplied(activeChat, messageId, content, editedAt);
    if (identical(updated, activeChat)) return;
    activeChat = _withResolvedQuotes(updated);
    notifyListeners();
  }

  /// Sends the delete request. Tests replace it.
  Future<Response> Function(String messageId, {required bool forEveryone})
  messageDeleter = ApiService().deleteMessage;

  /// Called after a message is deleted, so the chat list can follow (set from
  /// main.dart).
  Future<void> Function(String chatId)? onMessageDeleted;

  /// Handed each group key message (or request for one) found while reading a
  /// direct chat's history, so one that arrived while the app was closed is
  /// still acted on.
  Future<void> Function(
    String senderId,
    MessagePayload payload,
    int senderDevice,
  )?
  onKeyMessage;

  /// Decides whether a group message is encrypted, and keeps our group key in
  /// step with the members. Without it, group messages are sent as plain text.
  GroupEncryption? groupEncryption;

  /// Deletes [message] in the open chat. For [forEveryone] it has to be ours:
  /// it becomes "This message was deleted" for everyone. Otherwise it's only
  /// removed from our own view. Returns an error to show, or null.
  Future<String?> deleteMessage(
    Message message, {
    required bool forEveryone,
  }) async {
    final chatId = currentChatUserId;
    if (chatId == null) return null;
    if (forEveryone && !_isMine(message)) {
      return 'You can only delete your own messages for everyone.';
    }
    try {
      final res = await messageDeleter(message.id, forEveryone: forEveryone);
      if (forEveryone) {
        final at =
            Message.fromJson({
              'deleted_at': ApiService.dataMap(res.data)['deleted_at'],
            }).deletedAt ??
            DateTime.now();
        applyDeletion(message.id, at);
        await _remember(
          () => DatabaseHelper.instance.markMessageDeleted(message.id, at),
        );
      } else {
        unawaited(StarredMessages.instance.forget(message.id));
        activeChat = activeChat.where((m) => m.id != message.id).toList();
        notifyListeners();
        await _remember(
          () => DatabaseHelper.instance.deleteMessageById(message.id),
        );
      }
      await onMessageDeleted?.call(chatId);
      return null;
    } catch (e) {
      debugPrint("Delete message failed: $e");
      return ApiService.errorMessage(
        e,
        fallback: "Couldn't delete the message.",
      );
    }
  }

  /// A cache write that mustn't make a successful delete look like a failure.
  Future<void> _remember(Future<void> Function() write) async {
    try {
      await write();
    } catch (e) {
      debugPrint("Couldn't update the message cache: $e");
    }
  }

  /// Shows our messages [ids] in the open chat as having reached the other
  /// person's phone.
  void applyDelivered(Iterable<String> ids, DateTime at) {
    final wanted = {for (final id in ids) id.toLowerCase()};
    var changed = false;
    activeChat = [
      for (final m in activeChat)
        if (wanted.contains(m.id.toLowerCase()) && m.deliveredAt == null)
          () {
            changed = true;
            return m.copyWith(deliveredAt: at);
          }()
        else
          m,
    ];
    if (changed) notifyListeners();
  }

  /// Tells the other side we have seen the open chat. A message request holds
  /// this back until it is accepted, so the app says it again then.
  void sendReadReceiptForOpenChat() {
    final id = currentChatUserId;
    if (id == null) return;
    _ws.sendReadReceipt(
      receiverId: isCurrentChatGroup ? null : id,
      groupId: isCurrentChatGroup ? id : null,
    );
  }

  /// Tells the server which of the direct messages in [messages] we hadn't yet
  /// said we've received (their senders show a second tick when it does).
  void _acknowledge(List<Message> messages) {
    _ws.sendDelivered(idsToAcknowledge(messages, _myId));
  }

  /// The direct messages in [messages], from someone else, that the server
  /// hasn't yet been told we received. Groups (which have no receiver), our
  /// own messages and deleted ones are left out.
  static List<String> idsToAcknowledge(
    Iterable<Message> messages,
    String myId,
  ) => [
    for (final m in messages)
      if (!m.isFrom(myId) &&
          m.receiverId.isNotEmpty &&
          m.deliveredAt == null &&
          !m.isDeleted)
        m.id,
  ];

  /// Shows [messageId] in the open chat as deleted for everyone. Reactions,
  /// votes and replies that pointed at it carry on pointing at the tombstone.
  void applyDeletion(String messageId, DateTime at) {
    final index = activeChat.indexWhere(
      (m) => m.id.toLowerCase() == messageId.toLowerCase(),
    );
    if (index == -1 || activeChat[index].isDeleted) return;
    // A deleted message can't stay in the starred list.
    unawaited(StarredMessages.instance.forget(messageId));
    final updated = [...activeChat];
    updated[index] = updated[index].copyWith(content: '', deletedAt: at);
    activeChat = _withResolvedQuotes(updated);
    notifyListeners();
  }

  /// Removes [senderId]'s messages up to [upTo] from the open chat, after they
  /// deleted them for everyone.
  void removeMessagesFrom(String senderId, DateTime upTo) {
    // Compare IDs directly: isFrom() also matches our own "me" messages.
    final sender = senderId.trim().toLowerCase();
    final before = activeChat.length;
    activeChat = activeChat
        .where(
          (m) =>
              !(m.senderId.trim().toLowerCase() == sender &&
                  !m.createdAt.isAfter(upTo)),
        )
        .toList();
    if (activeChat.length != before) notifyListeners();
  }

  /// Empties the open chat, e.g. after its group was deleted.
  void clearOpenChat() {
    activeChat = [];
    notifyListeners();
  }

  bool _isMine(Message msg) => msg.isFrom(_myId);

  /// A message we sent from another of our own devices. In a direct chat the
  /// server gives this device a copy made for it, and in a group it is made with
  /// that device's group key, which it shares with this one. Either can be read.
  Future<bool> _sentFromAnotherDevice(Message msg) async =>
      msg.senderDevice != await SignalService().ownDevice.number();

  /// Plaintext byte budget for the open chat.
  int get messageByteLimit => isCurrentChatGroup
      ? ServerLimits.maxGroupMessageBytes
      : ServerLimits.maxDirectMessageBytes;

  // --- Loading ---

  Future<void> openChat(String targetUid, {bool isGroup = false}) async {
    if (targetUid.isEmpty || targetUid == 'null') return;
    final int requestId = ++_currentRequestId;

    if (currentChatUserId != targetUid) {
      activeChat = [];
      _storedTimers = [];
      isChatHistoryLoading = true;
      hasMoreMessages = true;
      chatOpenCount = 0;
    }
    historyError = null;

    chatOpenCount++;
    currentChatUserId = targetUid;
    isCurrentChatGroup = isGroup;
    isPeerTyping = false;
    isPeerOnline = false;
    notifyListeners();

    try {
      final db = await DatabaseHelper.instance.database;
      final localData = await db.query(
        'messages',
        where: 'chat_id = ?',
        whereArgs: [targetUid],
        orderBy: 'created_at DESC',
        limit: ServerLimits.historyPageSize,
      );

      if (localData.isNotEmpty && currentChatUserId == targetUid) {
        activeChat = _withResolvedQuotes(
          localData.map(Message.fromRow).toList().reversed.toList(),
        );
        isChatHistoryLoading = false;
        notifyListeners();
      }
    } catch (e) {
      debugPrint("Local cache read failed: $e");
    }
    final timers = await _timerMessages(targetUid);
    if (currentChatUserId == targetUid && timers.isNotEmpty) {
      _storedTimers = timers;
      _timer = null;
      notifyListeners();
    }

    try {
      final res = await _api.getChatHistory(targetUid, isGroup: isGroup);
      if (requestId != _currentRequestId || currentChatUserId != targetUid) {
        return;
      }

      final rows = ApiService.dataList(res.data);
      final page = await _decodeServerPage(targetUid, rows);
      // Kept even if the chat was left meanwhile: a message is decrypted once.
      await _cache(targetUid, page);
      if (currentChatUserId != targetUid) return;

      hasMoreMessages = rows.length >= ServerLimits.historyPageSize;
      _mergeLatestPage(page);

      _ws.sendReadReceipt(
        receiverId: isGroup ? null : targetUid,
        groupId: isGroup ? targetUid : null,
      );
      if (!isGroup) _ws.sendRequestStatus(targetId: targetUid);
    } catch (e) {
      debugPrint("Chat history fetch failed: $e");
      if (requestId == _currentRequestId && currentChatUserId == targetUid) {
        historyError = "Couldn't load messages";
        // Don't page further back until Try again: an older page would fail
        // too, and replace this error with a misleading one.
        hasMoreMessages = false;
      }
    } finally {
      if (currentChatUserId == targetUid) {
        isChatHistoryLoading = false;
        notifyListeners();
      }
    }
  }

  /// Clears the error, resets paging and loads the chat's latest page
  /// again. Older pages load again as the user scrolls up.
  Future<void> retryHistory() async {
    final target = currentChatUserId;
    if (target == null) return;
    historyError = null;
    hasMoreMessages = true;
    isChatHistoryLoading = activeChat.isEmpty;
    notifyListeners();
    await openChat(target, isGroup: isCurrentChatGroup);
  }

  Future<void> loadMoreMessages() async {
    if (isLoadingMore ||
        isChatHistoryLoading ||
        !hasMoreMessages ||
        currentChatUserId == null ||
        activeChat.isEmpty) {
      return;
    }

    isLoadingMore = true;
    notifyListeners();

    final targetUid = currentChatUserId!;
    try {
      final oldest = activeChat.firstWhere(
        (m) => !m.isPending,
        orElse: () => activeChat.first,
      );
      final res = await _api.getChatHistory(
        targetUid,
        isGroup: isCurrentChatGroup,
        before: oldest.createdAt.toUtc().toIso8601String(),
      );
      if (currentChatUserId != targetUid) return;

      final rows = ApiService.dataList(res.data);
      final page = await _decodeServerPage(targetUid, rows);
      await _cache(targetUid, page);
      if (currentChatUserId != targetUid) return;

      hasMoreMessages = rows.length >= ServerLimits.historyPageSize;
      final knownIds = activeChat.map((m) => m.id).toSet();
      final older = page.where((m) => !knownIds.contains(m.id)).toList();
      activeChat = _withResolvedQuotes([...older, ...activeChat]);
    } catch (e) {
      debugPrint("Failed to load older messages: $e");
      // Stop paging until Try again (or the chat is reopened); otherwise the
      // rebuild below re-triggers this from the scroll listener in a tight
      // retry loop.
      hasMoreMessages = false;
      if (currentChatUserId == targetUid) {
        historyError = "Couldn't load older messages";
      }
    } finally {
      isLoadingMore = false;
      notifyListeners();
    }
  }

  /// Reads [peerId]'s direct chat as opening it would, without showing it:
  /// decrypts what hasn't been read, keeps it, and acts on any group keys in
  /// it. Used to pick up keys that arrived while the app was closed.
  Future<void> catchUpDirectChat(String peerId) async {
    try {
      final res = await _api.getChatHistory(peerId);
      final page = await _decodeServerPage(
        peerId,
        ApiService.dataList(res.data),
        isGroup: false,
      );
      await _cache(peerId, page);
    } catch (e) {
      debugPrint("Couldn't catch up on the chat with $peerId: $e");
    }
  }

  /// Refetches the newest page, e.g. after resuming the app.
  Future<void> syncActiveChatSilently() async {
    final targetUid = currentChatUserId;
    if (targetUid == null) return;

    try {
      final res = await _api.getChatHistory(
        targetUid,
        isGroup: isCurrentChatGroup,
      );
      if (currentChatUserId != targetUid) return;

      final page = await _decodeServerPage(
        targetUid,
        ApiService.dataList(res.data),
      );
      await _cache(targetUid, page);
      if (currentChatUserId != targetUid) return;

      _mergeLatestPage(page);
      notifyListeners();
    } catch (e) {
      debugPrint("Silent chat sync failed: $e");
    }
  }

  /// Converts server rows to readable messages, reusing cached plaintext and
  /// only decrypting what is new or was edited since it was cached.
  Future<List<Message>> _decodeServerPage(
    String chatId,
    List<dynamic> rows, {
    bool? isGroup,
  }) async {
    final inGroup = isGroup ?? isCurrentChatGroup;
    final db = await DatabaseHelper.instance.database;
    final cached = await db.query(
      'messages',
      where: 'chat_id = ?',
      whereArgs: [chatId],
    );
    final Map<String, Message> cachedById = {
      for (final row in cached) row['id'] as String: Message.fromRow(row),
    };

    final List<Message> result = [];
    // Server pages are newest-first; decrypt oldest-first to follow the ratchet.
    for (final json in rows.reversed) {
      final msg = Message.fromJson(Map<String, dynamic>.from(json));
      // Deleted for everyone: nothing to decrypt, and whatever we cached of it
      // has to go.
      if (msg.isDeleted) {
        result.add(msg.copyWith(content: ''));
        continue;
      }
      final local = cachedById[msg.id];
      final localIsReadable =
          local != null && !MessageEnvelope.isUnreadable(local.content);
      final editedSinceCache = Message.isNewerEdit(
        msg.editedAt,
        local?.editedAt,
      );

      String content;
      if (localIsReadable && !editedSinceCache) {
        content = local.content;
      } else if (_isMine(msg) &&
          !(MessageEnvelope.tryParse(msg.content)?.isPlaintext ?? true) &&
          !await _sentFromAnotherDevice(msg)) {
        // Our own DMs are encrypted for the recipient and can't be read back.
        // (One sent from another of our devices comes with a copy for this one.)
        content = localIsReadable
            ? local.content
            : MessageEnvelope.locked('Sent from another device');
      } else {
        content = await SignalService().decodeIncoming(
          msg.senderId,
          msg.content,
          groupId: inGroup ? chatId : null,
          senderDevice: msg.senderDevice,
        );
        // A group key found in a direct chat's history, read for the first time.
        if (!inGroup && (!_isMine(msg) || await _sentFromAnotherDevice(msg))) {
          final payload = MessagePayload.split(content).payload;
          if (payload != null && GroupKeys.isKeyPayload(payload)) {
            await onKeyMessage?.call(msg.senderId, payload, msg.senderDevice);
          }
        }
      }

      final read = msg.copyWith(content: content);
      if (inGroup && !await postingRule.allows(chatId, read)) continue;
      result.add(read);
    }
    // A history page can hold messages that never came to us live.
    _acknowledge(result);
    return result;
  }

  @visibleForTesting
  void mergeLatestPage(List<Message> page) => _mergeLatestPage(page);

  /// Replaces the newest window with [page] while keeping older loaded
  /// messages and unsent ones.
  void _mergeLatestPage(List<Message> page) {
    if (page.isEmpty) return;
    final pageIds = page.map((m) => m.id).toSet();
    final oldestInPage = page.first.createdAt;
    final newestInPage = page.last.createdAt;
    final outside = activeChat.where((m) => !pageIds.contains(m.id));

    final older = outside.where(
      (m) => !m.isPending && m.createdAt.isBefore(oldestInPage),
    );
    // Realtime messages the server hasn't persisted yet, plus unsent ones.
    final newer = outside.where(
      (m) => m.isPending || m.createdAt.isAfter(newestInPage),
    );

    final merged = [...older, ...page, ...newer];
    // Lines made on this phone (a contact added a device) aren't in the
    // server's page, wherever they fall in it: put each back in its place.
    for (final note in outside.where(
      (m) => m.id.startsWith(localNoticePrefix),
    )) {
      if (merged.contains(note)) continue;
      final at = merged.indexWhere((m) => m.createdAt.isAfter(note.createdAt));
      merged.insert(at < 0 ? merged.length : at, note);
    }
    activeChat = _withResolvedQuotes(merged);
  }

  Future<void> _cache(String chatId, List<Message> messages) async {
    try {
      final db = await DatabaseHelper.instance.database;
      final batch = db.batch();
      for (final msg in messages) {
        if (MessageEnvelope.isUnreadable(msg.content)) continue;
        batch.insert(
          'messages',
          msg.toRow(chatId),
          conflictAlgorithm: ConflictAlgorithm.replace,
        );
      }
      await batch.commit(noResult: true);
    } catch (e) {
      debugPrint("Failed to cache messages: $e");
    }
  }

  /// Fills reply previews with readable text from the loaded conversation,
  /// since the server quotes the raw (possibly encrypted) content.
  List<Message> _withResolvedQuotes(List<Message> messages) {
    final byId = {for (final m in messages) m.id: m};
    return messages.map((msg) {
      final replyId = msg.replyToMessageId;
      if (replyId == null) return msg;

      final original = byId[replyId];
      if (original != null) {
        return msg.copyWith(
          quotedMessage: QuotedMessage(
            id: replyId,
            senderId: original.senderId,
            senderDisplayName: msg.quotedMessage?.senderDisplayName ?? '',
            content: original.text,
          ),
        );
      }
      final quoted = msg.quotedMessage;
      if (quoted == null) return msg;
      return msg.copyWith(
        quotedMessage: quoted.copyWith(
          content: MessageEnvelope.preview(quoted.content),
        ),
      );
    }).toList();
  }

  // --- Sending ---

  /// Sends a message. Returns an error to show the user, or null on success.
  ///
  /// With a [preview] of a link in [text], it goes along inside the message,
  /// unless that would make the message too long: then it is left out.
  Future<String?> sendTextMessage(
    String text, {
    Message? replyingTo,
    LinkPreview? preview,
  }) async {
    final targetId = currentChatUserId;
    if (targetId == null) return null;
    var content = text;
    if (preview != null) {
      final withPreview = MessagePayload.encode(
        'preview',
        preview.toData(),
        text: text,
      );
      if (utf8.encode(withPreview).length <= messageByteLimit) {
        content = withPreview;
      }
    }
    final (error, _) = await sendTo(
      targetId,
      isGroup: isCurrentChatGroup,
      text: content,
      replyingTo: replyingTo,
    );
    return error;
  }

  /// Sends a structured message to the open chat: [text] for apps that don't
  /// know [kind], and [data] for ones that do. Actions are sent silently.
  /// Returns an error to show, or null.
  Future<String?> sendPayload(
    String kind,
    Map<String, dynamic> data, {
    required String text,
    Message? replyingTo,
  }) async {
    final targetId = currentChatUserId;
    if (targetId == null) return null;
    final (error, _) = await sendTo(
      targetId,
      isGroup: isCurrentChatGroup,
      text: MessagePayload.encode(kind, data, text: text),
      replyingTo: replyingTo,
      silent: MessagePayload.actionKinds.contains(kind),
    );
    return error;
  }

  /// Shares [location] in the open chat.
  Future<String?> sendLocation(SharedLocation location) {
    final (data, text) = location.toPayload();
    return sendPayload('location', data, text: text);
  }

  /// Shares [contact] in the open chat.
  Future<String?> sendContact(SharedContact contact) {
    final (data, text) = contact.toPayload();
    return sendPayload('contact', data, text: text);
  }

  /// Sends a poll to the open chat.
  Future<String?> sendPoll(PollData poll) {
    final (data, text) = poll.toPayload();
    return sendPayload('poll', data, text: text);
  }

  /// Votes in [poll] (a message in the open chat) for [options], replacing
  /// any earlier vote. An empty set takes the vote back.
  Future<String?> vote(Message poll, Set<int> options) {
    final (data, text) = votePayload(poll.id, options);
    return sendPayload('vote', data, text: text);
  }

  /// Pins or unpins [message] in the open chat for everyone in it.
  Future<String?> setPinned(Message message, bool pinned) {
    if (!canPin) {
      return Future.value('Only admins can pin messages.');
    }
    final (data, text) = ChatMeta.pinPayload(message.id, pinned);
    return sendPayload('pin', data, text: text);
  }

  /// Reacts to [message] with [emoji] in the open chat. Reacting with the
  /// emoji already chosen takes the reaction away.
  Future<String?> react(Message message, String emoji) {
    final chosen = meta.myReactionTo(message.id) == emoji ? '' : emoji;
    final (data, text) = ChatMeta.reactionPayload(message.id, chosen);
    return sendPayload('reaction', data, text: text);
  }

  /// Forwards [text] to each chat in [targets] (chat ID → is a group) as a
  /// new message: encrypted separately for each direct chat, never a copy of
  /// someone's ciphertext. Returns the chats it couldn't be sent to, with why.
  Future<Map<String, String>> forward(
    String text,
    Map<String, bool> targets,
  ) async {
    final failed = <String, String>{};
    for (final MapEntry(key: chatId, value: isGroup) in targets.entries) {
      // One chat failing mustn't stop the others.
      try {
        final (error, _) = await sendTo(chatId, isGroup: isGroup, text: text);
        if (error != null) failed[chatId] = error;
      } catch (e) {
        debugPrint("Forward to $chatId failed: $e");
        failed[chatId] = "Couldn't send the message.";
      }
    }
    return failed;
  }

  /// Encrypts (for a direct chat), queues and sends [text] to [targetId]. If
  /// that chat is open, the message appears in it straight away. Returns an
  /// error to show, or the message that was queued.
  ///
  /// A [silent] message carries an action (see [MessagePayload]): the server
  /// doesn't count it as unread or ping anyone for it.
  Future<(String?, Message?)> sendTo(
    String targetId, {
    required bool isGroup,
    required String text,
    Message? replyingTo,
    bool silent = false,
  }) async {
    final cleanContent = text.trim();
    if (cleanContent.isEmpty) return (null, null);

    // A message in a chat with a timer disappears when it runs out. The timer
    // message itself stays, so there is a record of the change.
    Duration? life;
    if (MessagePayload.split(cleanContent).payload?.kind != 'timer') {
      final timer = await timerFor(targetId, isGroup: isGroup);
      if (timer == null) {
        return ("Couldn't check who is in this group. Try again.", null);
      }
      life = timer.duration;
    }

    final byteLimit = isGroup
        ? ServerLimits.maxGroupMessageBytes
        : ServerLimits.maxDirectMessageBytes;
    if (utf8.encode(cleanContent).length > byteLimit) {
      return ('Message is too long.', null);
    }

    // What goes out: for a group, one payload; for a person, one ciphertext, or
    // a copy for each device when they (or we) have several.
    String? securePayload;
    DirectPayload? direct;
    if (isGroup) {
      try {
        securePayload = await _groupPayload(targetId, cleanContent);
      } on GroupNeedsUpdate {
        return (GroupNeedsUpdate.message, null);
      } catch (e) {
        debugPrint("Couldn't prepare a group message: $e");
        return ("Couldn't check who is in this group. Try again.", null);
      }
    } else {
      try {
        direct = await SignalService().prepareDirect(
          _myId,
          targetId,
          cleanContent,
        );
      } catch (e) {
        debugPrint("Encryption failed: $e");
        return (
          "Couldn't encrypt this message. Try resetting the secure session.",
          null,
        );
      }
      if (direct == null) {
        return (
          "This contact hasn't set up encryption yet. Try again once they've opened Elephant.",
          null,
        );
      }
      securePayload = direct.content;
    }

    final clientMessageId = _uuid.v4();
    final frame = WebSocketService.chatFrame(
      messageId: clientMessageId,
      receiverId: isGroup ? null : targetId,
      groupId: isGroup ? targetId : null,
      content: securePayload,
      copies: direct?.copies,
      replyToMessageId: replyingTo?.id,
      silent: silent,
      expiresIn: life,
    );
    final frameLimit = WebSocketService.frameLimit(
      'chat',
      withCopies: direct?.isFanOut ?? false,
    );
    if (WebSocketService.frameSize(frame) > frameLimit) {
      return ('Message is too long.', null);
    }

    final optimisticMsg = Message(
      id: clientMessageId,
      senderId: "me",
      receiverId: targetId,
      content: cleanContent,
      createdAt: DateTime.now(),
      isRead: false,
      replyToMessageId: replyingTo?.id,
      quotedMessage: replyingTo == null
          ? null
          : QuotedMessage(
              id: replyingTo.id,
              senderId: replyingTo.senderId,
              senderDisplayName: '',
              content: replyingTo.text,
            ),
      syncStatus: 'pending',
      expiresAt: life == null ? null : DateTime.now().add(life),
    );

    if (currentChatUserId == targetId) {
      activeChat = [...activeChat, optimisticMsg];
      notifyListeners();
    }

    try {
      await DatabaseHelper.instance.insertMessage(
        optimisticMsg.toRow(targetId),
      );
      await DatabaseHelper.instance.queueAction(
        clientMessageId,
        isGroup ? 'send_group_chat' : 'send_chat',
        {
          'messageId': clientMessageId,
          'receiverId': isGroup ? null : targetId,
          'groupId': isGroup ? targetId : null,
          'content': securePayload,
          'copies': direct?.copies,
          'replyToMessageId': replyingTo?.id,
          'silent': silent,
          'expiresIn': life?.inSeconds,
        },
      );

      // A server that confirms what it stores says so with message_sent;
      // until then the message stays queued, and is sent again after
      // reconnecting if the connection had died without anyone noticing.
      if (_ws.emit(frame) && !await _ws.confirmsSends()) {
        await markMessageAsSynced(clientMessageId);
      }
    } catch (e) {
      debugPrint("Immediate send failed, message stays queued: $e");
    }
    return (null, optimisticMsg);
  }

  /// Puts a line in a chat that only this phone has (nothing is sent), such as
  /// "Asha added a device". It is kept with the chat's messages.
  Future<void> addNotice(String chatId, String content) async {
    final notice = Message(
      id: '$localNoticePrefix${_uuid.v4()}',
      senderId: 'system',
      receiverId: chatId,
      content: content,
      createdAt: DateTime.now(),
      isRead: true,
    );
    try {
      await DatabaseHelper.instance.insertMessage(notice.toRow(chatId));
    } catch (e) {
      debugPrint("Couldn't save a chat notice: $e");
    }
    if (currentChatUserId == chatId) {
      activeChat = [...activeChat, notice];
      notifyListeners();
    }
  }

  /// How often a group message may be refused before it is no longer tried.
  static const int _maxGroupRefusals = 3;
  final Map<String, int> _groupRefusals = {};

  /// A message the server couldn't take: it shows as not sent, and is
  /// encrypted again and sent when the connection is next made. One for a group
  /// ([groupId]) that keeps being refused (we may no longer be allowed to post)
  /// stays as not sent, without being tried again.
  Future<void> holdUnsent(String messageId, {String? groupId}) async {
    final refusals = groupId == null
        ? 0
        : _groupRefusals[messageId] = (_groupRefusals[messageId] ?? 0) + 1;
    activeChat = [
      for (final m in activeChat)
        m.id == messageId ? m.copyWith(syncStatus: 'pending') : m,
    ];
    notifyListeners();
    try {
      final db = await DatabaseHelper.instance.database;
      await db.update(
        'messages',
        {'sync_status': 'pending'},
        where: 'id = ?',
        whereArgs: [messageId],
      );
      await DatabaseHelper.instance.removeQueuedAction(messageId);
      if (refusals > _maxGroupRefusals) return;
      await DatabaseHelper.instance.queueAction(
        messageId,
        groupId == null
            ? ChatSyncService.resendAction
            : ChatSyncService.resendGroupAction,
        {'messageId': messageId, 'groupId': groupId},
      );
    } catch (e) {
      debugPrint("Couldn't keep an unsent message for later: $e");
    }
  }

  /// Tries a held group message again. True when there is nothing left to do
  /// with it: it was sent, or it is gone or ran out.
  Future<bool> resendGroup(String messageId, String groupId) async {
    final db = await DatabaseHelper.instance.database;
    final rows = await db.query(
      'messages',
      where: 'id = ?',
      whereArgs: [messageId],
    );
    if (rows.isEmpty) return true;
    final message = Message.fromRow(rows.first);
    final life = message.expiresAt?.difference(DateTime.now());
    if (message.isDeleted || (life != null && life <= Duration.zero)) {
      return true;
    }
    return _ws.emit(
      WebSocketService.chatFrame(
        messageId: messageId,
        groupId: groupId,
        content: await _groupPayload(groupId, message.content),
        replyToMessageId: message.replyToMessageId,
        silent: message.isAction,
        expiresIn: life,
      ),
    );
  }

  /// Forgets the open chat, when the session ends.
  void reset() {
    _currentRequestId++;
    currentChatUserId = null;
    chatOpenCount = 0;
    isPeerTyping = false;
    isPeerOnline = false;
    isCurrentChatGroup = false;
    historyError = null;
    _groupAdmins = null;
    _storedTimers = [];
    _groupRefusals.clear();
    activeChat = [];
    notifyListeners();
  }

  /// The server refused a message we sent (a group that needs encryption our
  /// members' apps can't do yet): forget it, so it isn't kept and retried.
  Future<void> dropRefusedSend(String messageId) async {
    activeChat = activeChat.where((m) => m.id != messageId).toList();
    notifyListeners();
    try {
      await DatabaseHelper.instance.removeQueuedAction(messageId);
      await DatabaseHelper.instance.deleteMessageById(messageId);
    } catch (e) {
      debugPrint("Couldn't forget a refused message: $e");
    }
  }

  /// [text] as it goes to the group, encrypted with our group key. Throws
  /// [GroupNeedsUpdate] when a member's app can't read that: nothing is sent
  /// unencrypted.
  Future<String> _groupPayload(String groupId, String text) async {
    final encryption = groupEncryption;
    if (encryption != null && await encryption.prepare(groupId)) {
      return SignalService().encryptGroup(groupId, _myId, text);
    }
    throw const GroupNeedsUpdate();
  }

  /// Edits one of our messages via `PUT /api/messages/{id}`. Returns an error
  /// to show, or null on success. The other side sees the edit on next sync.
  Future<String?> editMessage(Message msg, String newText) async {
    final targetId = currentChatUserId;
    final text = newText.trim();
    if (targetId == null || text.isEmpty) return null;
    if (text == msg.content) return null;
    if (!msg.canEdit(_myId)) {
      return 'Messages can only be edited for 15 minutes after sending.';
    }
    if (utf8.encode(text).length > messageByteLimit) {
      return 'Message is too long.';
    }

    try {
      final String content;
      if (isCurrentChatGroup) {
        content = await _groupPayload(targetId, text);
      } else {
        if (!await SignalService().establishSessionIfNeeded(targetId)) {
          return "Couldn't reach this contact's encryption keys.";
        }
        content = await SignalService().encryptDirect(targetId, text);
      }

      final res = await _api.editMessage(msg.id, content);
      final editedAt =
          Message.fromJson(ApiService.dataMap(res.data)).editedAt ??
          DateTime.now();

      final updated = msg.copyWith(content: text, editedAt: editedAt);
      activeChat = _withResolvedQuotes(
        activeChat.map((m) => m.id == msg.id ? updated : m).toList(),
      );
      notifyListeners();

      final db = await DatabaseHelper.instance.database;
      await db.update(
        'messages',
        {'content': text, 'edited_at': editedAt.millisecondsSinceEpoch},
        where: 'id = ?',
        whereArgs: [msg.id],
      );
      await onMessageEdited?.call(targetId, msg.id, text);
      return null;
    } on GroupNeedsUpdate {
      return GroupNeedsUpdate.message;
    } catch (e) {
      debugPrint("Edit message failed: $e");
      return ApiService.errorMessage(e, fallback: "Couldn't edit the message.");
    }
  }

  void sendTypingNotification(bool typing) {
    final target = currentChatUserId;
    if (target == null) return;
    _ws.sendTyping(
      receiverId: isCurrentChatGroup ? null : target,
      groupId: isCurrentChatGroup ? target : null,
      isTyping: typing,
    );
  }

  // --- Realtime updates (called by ChatEventHandler) ---

  void receiveIncoming(Message msg) {
    if (activeChat.any((m) => m.id == msg.id)) return;
    activeChat = _withResolvedQuotes([...activeChat, msg]);
    isPeerTyping = false;
    notifyListeners();
  }

  /// The peer read our messages.
  void applyReadReceipt() {
    bool changed = false;
    activeChat = activeChat.map((m) {
      if (_isMine(m) && !m.isRead) {
        changed = true;
        return m.copyWith(isRead: true);
      }
      return m;
    }).toList();
    if (changed) notifyListeners();
  }

  Future<void> markMessageAsSynced(String messageId) async {
    final index = activeChat.indexWhere((m) => m.id == messageId);
    if (index != -1) {
      final newList = List<Message>.from(activeChat);
      newList[index] = newList[index].copyWith(syncStatus: 'synced');
      activeChat = newList;
      notifyListeners();
    }

    try {
      final db = await DatabaseHelper.instance.database;
      await db.update(
        'messages',
        {'sync_status': 'synced'},
        where: 'id = ?',
        whereArgs: [messageId],
      );
      await db.delete('action_queue', where: 'id = ?', whereArgs: [messageId]);
      final chat = await db.query(
        'messages',
        columns: ['chat_id'],
        where: 'id = ?',
        whereArgs: [messageId],
        limit: 1,
      );
      if (chat.isEmpty) return;
      final chatId = chat.first['chat_id'] as String;
      final waiting = await db.query(
        'messages',
        columns: ['id'],
        where: 'chat_id = ? AND sync_status = ?',
        whereArgs: [chatId, 'pending'],
        limit: 1,
      );
      if (waiting.isEmpty) onChatSent?.call(chatId);
    } catch (e) {
      debugPrint("Failed to update DB sync status: $e");
    }
  }

  /// Called when the server has every message sent in a chat, so the chat list
  /// can show it as sent (set from main.dart).
  void Function(String chatId)? onChatSent;

  /// Whether a message sent in the open chat still waits for the server.
  bool get hasUnsent => _activeChat.any((m) => m.isPending);

  void closeChat(String closedChatId) {
    if (currentChatUserId != closedChatId) return;
    chatOpenCount--;
    if (chatOpenCount <= 0) {
      currentChatUserId = null;
      isPeerTyping = false;
      isPeerOnline = false;
      activeChat = [];
      chatOpenCount = 0;
    }
    notifyListeners();
  }

  /// Every cached message of a chat, oldest first, for in-chat search.
  Future<List<Message>> getLocalMessagesForChat(String chatId) async {
    try {
      final db = await DatabaseHelper.instance.database;
      final rows = await db.query(
        'messages',
        where: 'chat_id = ? COLLATE NOCASE',
        whereArgs: [chatId],
        orderBy: 'created_at ASC',
      );
      final now = DateTime.now();
      return rows
          .map(Message.fromRow)
          .where(
            (m) =>
                !MessageEnvelope.isUnreadable(m.content) && !m.isExpired(now),
          )
          .toList();
    } catch (e) {
      debugPrint("Error reading local messages: $e");
      return [];
    }
  }
}

/// [chat] with the message [messageId] replaced by its edited version, or [chat]
/// itself if there is no such message.
@visibleForTesting
List<Message> withEditApplied(
  List<Message> chat,
  String messageId,
  String content,
  DateTime editedAt,
) {
  final id = messageId.toLowerCase();
  if (!chat.any((m) => m.id.toLowerCase() == id)) return chat;
  return [
    for (final m in chat)
      m.id.toLowerCase() == id
          ? m.copyWith(content: content, editedAt: editedAt)
          : m,
  ];
}
