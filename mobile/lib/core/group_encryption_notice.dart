import 'package:mobile/models/group.dart';

/// What the group's privacy note says. A group is end-to-end encrypted when
/// every member's app supports it, and until then its messages are not.
String groupEncryptionNotice(List<GroupMember> members, String? myId) {
  final me = myId?.toLowerCase();
  final waiting = members
      .where((m) => m.userId.toLowerCase() != me && !m.supportsGroupE2EE)
      .length;
  if (members.isEmpty) {
    return 'Group messages are end-to-end encrypted when everyone in the '
        'group has the latest version of Elephant.';
  }
  if (waiting == 0) {
    return 'Messages in this group are end-to-end encrypted: only its '
        'members can read them, not the server.';
  }
  final who = waiting == 1 ? '1 member needs' : '$waiting members need';
  return '$who to update Elephant. Until then this group is not '
      'end-to-end encrypted and the server can read its messages. Use a '
      'direct chat for sensitive conversations.';
}
