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
    sendDirect: (userId, text) => _sendSilentDirect(myId(), userId, text),
    membersOf: _membersOf,
    myId: myId,
    myDevice: SignalService().ownDevice.number,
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
  Future<void> accept(
    String groupId,
    String senderId,
    String key, {
    int senderDevice = 1,
  }) => SignalService().acceptGroupKey(
    groupId,
    senderId,
    key,
    senderDevice: senderDevice,
  );

  @override
  Future<bool> hasKeyFrom(
    String groupId,
    String senderId, {
    int senderDevice = 1,
  }) => SignalService().hasGroupKeyFrom(
    groupId,
    senderId,
    senderDevice: senderDevice,
  );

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

/// Sends [text] to [userId] as a silent message, for every device of theirs
/// and every other device of ours. To ourselves, it goes to our other devices.
Future<bool> _sendSilentDirect(String myId, String userId, String text) async {
  final payload = await SignalService().prepareDirect(myId, userId, text);
  if (payload == null) return false;
  return WebSocketService().emit(
    WebSocketService.chatFrame(
      messageId: _uuid.v4(),
      receiverId: userId,
      content: payload.content,
      copies: payload.copies,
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
