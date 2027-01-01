import 'privacy_settings.dart';

/// One line on the privacy dashboard: what is true now, in plain words, and
/// where to change it.
class PrivacyLine {
  final String title;
  final String sentence;
  final String? destination;

  const PrivacyLine({
    required this.title,
    required this.sentence,
    this.destination,
  });
}

/// The dashboard's lines, from the current settings. Nothing here is decided
/// by the screen: it only says what the settings already are.
List<PrivacyLine> privacyDashboardLines({
  required PrivacySettings settings,
  required int chatsWithOwnChoices,
  required int blocked,
}) {
  final online = switch (settings.onlineStatus) {
    Audience.everyone =>
      'Everyone, including people you have not chatted with.',
    Audience.contacts =>
      'Only people you chat with can see that you are online.',
    Audience.nobody => 'Nobody can see that you are online.',
  };
  final receipts = settings.readReceipts
      ? 'People you message see when you have read their messages.'
      : 'Nobody sees when you have read their messages.';
  final adds = switch (settings.groupAdds) {
    Audience.everyone => 'Anyone can add you to a group.',
    Audience.contacts => 'Only people you chat with can add you to a group.',
    Audience.nobody => 'Nobody can add you to a group.',
  };
  return [
    PrivacyLine(
      title: 'Online status',
      sentence: online,
      destination: 'privacy',
    ),
    PrivacyLine(
      title: 'Read receipts',
      sentence: receipts,
      destination: 'privacy',
    ),
    PrivacyLine(title: 'Groups', sentence: adds, destination: 'privacy'),
    PrivacyLine(
      title: 'Per person',
      sentence: chatsWithOwnChoices == 0
          ? 'Everyone follows these settings. No one has their own.'
          : chatsWithOwnChoices == 1
          ? 'One person has their own choices.'
          : '$chatsWithOwnChoices people have their own choices.',
      destination: 'chats',
    ),
    PrivacyLine(
      title: 'Blocked',
      sentence: blocked == 0
          ? 'You have not blocked anyone.'
          : blocked == 1
          ? 'You have blocked one person.'
          : 'You have blocked $blocked people.',
      destination: 'blocked',
    ),
    const PrivacyLine(
      title: 'Messages',
      sentence:
          'Direct messages are end-to-end encrypted. Group messages are too, and everyone in the group needs the latest Elephant.',
    ),
  ];
}
