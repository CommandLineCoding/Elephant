import 'package:mobile/models/group.dart';

/// What the group's privacy note says. Messages are only sent encrypted, so a
/// member whose app can't read them holds the group up.
String groupEncryptionNotice(List<GroupMember> members, String? myId) {
  final me = myId?.toLowerCase();
  final waiting = members
      .where((m) => m.userId.toLowerCase() != me && !m.supportsGroupE2EE)
      .length;
  if (members.isEmpty) {
    return 'Group messages are end-to-end encrypted, and everyone in the '
        'group needs the latest version of Elephant.';
  }
  if (waiting == 0) {
    return 'Messages in this group are end-to-end encrypted: only its '
        'members can read them, not the server.';
  }
  final who = waiting == 1 ? '1 member needs' : '$waiting members need';
  return '$who to update Elephant. Until then messages can\'t be sent in this '
      'group.';
}
