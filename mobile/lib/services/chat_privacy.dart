import 'package:flutter/foundation.dart';

import 'api_services.dart';
import 'privacy_settings.dart';

/// What one person lets another see of them. A null field follows the global
/// setting, as the server does.
class ChatPrivacyOverride {
  final Audience? onlineStatus;
  final bool? readReceipts;
  final bool? typing;

  const ChatPrivacyOverride({
    this.onlineStatus,
    this.readReceipts,
    this.typing,
  });

  bool get isEmpty =>
      onlineStatus == null && readReceipts == null && typing == null;

  static ChatPrivacyOverride fromJson(Map<String, dynamic> json) =>
      ChatPrivacyOverride(
        onlineStatus: json['online_status'] is String
            ? Audience.from(json['online_status'], Audience.contacts)
            : null,
        readReceipts: json['read_receipts'] is bool
            ? json['read_receipts'] as bool
            : null,
        typing: json['typing'] is bool ? json['typing'] as bool : null,
      );

  Map<String, dynamic> toJson() => {
    'online_status': onlineStatus?.wire,
    'read_receipts': readReceipts,
    'typing': typing,
  };

  ChatPrivacyOverride copyWith({
    Object? onlineStatus = _keep,
    Object? readReceipts = _keep,
    Object? typing = _keep,
  }) => ChatPrivacyOverride(
    onlineStatus: identical(onlineStatus, _keep)
        ? this.onlineStatus
        : onlineStatus as Audience?,
    readReceipts: identical(readReceipts, _keep)
        ? this.readReceipts
        : readReceipts as bool?,
    typing: identical(typing, _keep) ? this.typing : typing as bool?,
  );

  static const _keep = Object();
}

/// The server calls behind the per-person settings. A class so a test can
/// stand in for the server.
abstract class ChatPrivacyApi {
  Future<List<Map<String, dynamic>>> list();
  Future<void> save(String userId, ChatPrivacyOverride override);
  Future<void> remove(String userId);
}

class ServerChatPrivacyApi implements ChatPrivacyApi {
  const ServerChatPrivacyApi();

  @override
  Future<List<Map<String, dynamic>>> list() async {
    final rows = ApiService.dataList(
      (await ApiService().getChatPrivacy()).data,
    );
    return [
      for (final r in rows)
        if (r is Map) Map<String, dynamic>.from(r),
    ];
  }

  @override
  Future<void> save(String userId, ChatPrivacyOverride override) async {
    await ApiService().putChatPrivacy(userId, override.toJson());
  }

  @override
  Future<void> remove(String userId) async {
    await ApiService().deleteChatPrivacy(userId);
  }
}

/// How one person's view of you is decided for a chat: the override for that
/// person, or the global setting where there is none.
class EffectivePrivacy {
  final Audience online;
  final bool readReceipts;
  final bool typing;
  final bool overridden;

  const EffectivePrivacy({
    required this.online,
    required this.readReceipts,
    required this.typing,
    required this.overridden,
  });
}

/// The per-person settings on this phone. The server enforces them; this is
/// the copy the app shows and acts on.
class ChatPrivacy extends ChangeNotifier {
  ChatPrivacy({ChatPrivacyApi? api})
    : _api = api ?? const ServerChatPrivacyApi();

  /// The app's copy. Tests replace it.
  static ChatPrivacy instance = ChatPrivacy();

  final ChatPrivacyApi _api;
  final Map<String, ChatPrivacyOverride> _byPeer = {};
  Future<void>? _loading;

  /// Reads the saved overrides once.
  Future<void> load() => _loading ??= _read();

  Future<void> _read() async {
    try {
      final rows = await _api.list();
      _byPeer.clear();
      for (final row in rows) {
        final id = row['user_id']?.toString().toLowerCase();
        if (id == null || id.isEmpty) continue;
        final o = ChatPrivacyOverride.fromJson(row);
        if (!o.isEmpty) _byPeer[id] = o;
      }
      notifyListeners();
    } catch (e) {
      debugPrint("Couldn't read the chat settings: $e");
      _loading = null;
    }
  }

  /// How many people have an override.
  int get count => _byPeer.length;

  /// The override for [userId], or null if none is set.
  ChatPrivacyOverride? of(String userId) => _byPeer[userId.toLowerCase()];

  /// What [userId] sees of the person, with the global settings filled in.
  EffectivePrivacy effectiveFor(String userId) {
    final o = of(userId);
    final global = PrivacySettings.instance;
    return EffectivePrivacy(
      online: o?.onlineStatus ?? global.onlineStatus,
      readReceipts: o?.readReceipts ?? global.readReceipts,
      typing: o?.typing ?? true,
      overridden: o != null,
    );
  }

  /// Saves [override] for [userId]. Returns an error to show, or null.
  Future<String?> set(String userId, ChatPrivacyOverride override) async {
    final id = userId.toLowerCase();
    final previous = _byPeer[id];
    if (override.isEmpty) {
      return remove(userId);
    }
    _byPeer[id] = override;
    notifyListeners();
    try {
      await _api.save(userId, override);
      return null;
    } catch (e) {
      if (previous == null) {
        _byPeer.remove(id);
      } else {
        _byPeer[id] = previous;
      }
      notifyListeners();
      return ApiService.errorMessage(
        e,
        fallback: "Couldn't save that setting.",
      );
    }
  }

  /// Goes back to the global settings for [userId]. Returns an error or null.
  Future<String?> remove(String userId) async {
    final id = userId.toLowerCase();
    final previous = _byPeer.remove(id);
    notifyListeners();
    try {
      await _api.remove(userId);
      return null;
    } catch (e) {
      if (previous != null) _byPeer[id] = previous;
      notifyListeners();
      return ApiService.errorMessage(
        e,
        fallback: "Couldn't reset that setting.",
      );
    }
  }

  /// Forgets everything, at sign-out.
  void reset() {
    _byPeer.clear();
    _loading = null;
    notifyListeners();
  }
}
