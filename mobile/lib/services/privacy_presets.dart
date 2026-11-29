import 'api_services.dart';
import 'privacy_settings.dart';

/// A ready-made set of the global privacy choices.
class PrivacyPreset {
  final String name;
  final String summary;
  final Audience online;
  final bool readReceipts;
  final Audience groupAdds;

  const PrivacyPreset({
    required this.name,
    required this.summary,
    required this.online,
    required this.readReceipts,
    required this.groupAdds,
  });

  /// The defaults: people you chat with see you are online, others see your
  /// read receipts, anyone can add you to a group.
  static const standard = PrivacyPreset(
    name: 'Standard',
    summary:
        'Friends and chats work as usual, with your status shown to the people you chat with.',
    online: Audience.contacts,
    readReceipts: true,
    groupAdds: Audience.everyone,
  );

  /// Nobody sees you online, nobody sees your read receipts, and only people
  /// you chat with can add you to a group.
  static const strict = PrivacyPreset(
    name: 'Strict',
    summary:
        'Nobody sees when you are online or when you have read their messages, and only people you chat with can add you to groups.',
    online: Audience.nobody,
    readReceipts: false,
    groupAdds: Audience.contacts,
  );
}

/// Applies [preset] through the same setters as the settings screens. Stops at
/// the first failure and returns why, or null when all of it was saved.
Future<String?> applyPrivacyPreset(
  PrivacyPreset preset,
  PrivacySettings settings,
) => applyPrivacyChoices(
  settings,
  online: preset.online,
  readReceipts: preset.readReceipts,
  groupAdds: preset.groupAdds,
);

/// Applies the three global choices, one after another.
Future<String?> applyPrivacyChoices(
  PrivacySettings settings, {
  required Audience online,
  required bool readReceipts,
  required Audience groupAdds,
}) async {
  try {
    if (settings.onlineStatus != online) await settings.setOnlineStatus(online);
    if (settings.readReceipts != readReceipts) {
      await settings.setReadReceipts(readReceipts);
    }
    if (settings.groupAdds != groupAdds) await settings.setGroupAdds(groupAdds);
    return null;
  } catch (e) {
    return ApiService.errorMessage(
      e,
      fallback: "Couldn't save your privacy settings.",
    );
  }
}
