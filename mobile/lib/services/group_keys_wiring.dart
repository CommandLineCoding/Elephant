import 'package:mobile/services/api_services.dart';
import 'package:mobile/services/group_keys.dart';
import 'package:mobile/services/signal_service.dart';
import 'package:mobile/services/ws_service.dart';
import 'package:uuid/uuid.dart';

/// [GroupKeys] on the app's Signal state, server and WebSocket.
GroupKeys createGroupKeys({
  required String Function() myId,
  void Function(String groupId, String senderId)? onKeyAccepted,
  Future<void> Function(String userId)? catchUp,
}) {
  final keys = GroupKeys(
    crypto: SignalGroupKeyCrypto(myId),
    sendDirect: _sendSilentDirect,
    membersOf: _membersOf,
    myId: myId,
    onKeyAccepted: onKeyAccepted,
    catchUp: catchUp,
  );
  // A group message we can't read yet: ask its sender for their key.
  SignalService().onGroupKeyMissing = (groupId, senderId) =>
      keys.requestFrom(groupId, senderId);
  return keys;
}

/// The group key operations, on [SignalService].
class SignalGroupKeyCrypto implements GroupKeyCrypto {
  SignalGroupKeyCrypto(this._myId);

  final String Function() _myId;

  @override
  Future<String> distribution(String groupId) =>
      SignalService().groupKeyDistribution(groupId, _myId());

  @override
  Future<void> accept(String groupId, String senderId, String key) =>
      SignalService().acceptGroupKey(groupId, senderId, key);

  @override
  Future<bool> hasKeyFrom(String groupId, String senderId) =>
      SignalService().hasGroupKeyFrom(groupId, senderId);

  @override
  Future<bool> hasOwnKey(String groupId) =>
      SignalService().hasOwnGroupKey(groupId, _myId());

  @override
  Future<void> rotate(String groupId) =>
      SignalService().rotateGroupKey(groupId, _myId());
}

const _uuid = Uuid();

/// Key messages live 28 days: long enough for a member who was away, short
/// enough not to pile up.
const _keyMessageLife = Duration(days: 28);

Future<bool> _sendSilentDirect(String userId, String text) async {
  if (!await SignalService().establishSessionIfNeeded(userId)) return false;
  final content = await SignalService().encryptDirect(userId, text);
  return WebSocketService().emit(
    WebSocketService.chatFrame(
      messageId: _uuid.v4(),
      receiverId: userId,
      content: content,
      silent: true,
      expiresIn: _keyMessageLife,
    ),
  );
}

Future<List<GroupMemberInfo>> _membersOf(String groupId) async {
  final rows = ApiService.dataList(
    (await ApiService().getGroupMembers(groupId)).data,
  );
  return [
    for (final row in rows)
      if (row is Map && row['user_id'] != null)
        GroupMemberInfo(
          row['user_id'].toString(),
          supportsGroupE2EE: row['group_e2ee'] == true,
        ),
  ];
}
