/// A device that can read the account's messages (it has keys of its own), as
/// `GET /api/users/me/devices` lists it. Not the same as a signed-in session.
class LinkedDevice {
  /// The number its Signal address is built from. The first device is 1.
  final int number;

  /// What the device called itself, or empty.
  final String name;
  final DateTime? addedAt;

  /// The device that is asking.
  final bool isCurrent;

  const LinkedDevice({
    required this.number,
    required this.name,
    required this.addedAt,
    required this.isCurrent,
  });

  /// Null if the server's entry has no device number.
  static LinkedDevice? fromJson(Object? json) {
    if (json is! Map) return null;
    final number = json['device_number'];
    if (number is! num || number < 1 || number > 255) return null;
    return LinkedDevice(
      number: number.toInt(),
      name: json['name']?.toString().trim() ?? '',
      addedAt: DateTime.tryParse(json['added_at']?.toString() ?? '')?.toLocal(),
      isCurrent: json['current'] == true,
    );
  }

  /// What to call it in a list.
  String get title => name.isNotEmpty
      ? name
      : (number == 1 ? 'First device' : 'Device $number');
}

/// When a device was added, for a list: "Added today", "Added 3 days ago".
String describeAdded(DateTime? added, DateTime now) {
  if (added == null) return 'Added a while ago';
  final days = DateTime(
    now.year,
    now.month,
    now.day,
  ).difference(DateTime(added.year, added.month, added.day)).inDays;
  if (days <= 0) return 'Added today';
  if (days == 1) return 'Added yesterday';
  if (days < 30) return 'Added $days days ago';
  const months = [
    'Jan',
    'Feb',
    'Mar',
    'Apr',
    'May',
    'Jun',
    'Jul',
    'Aug',
    'Sep',
    'Oct',
    'Nov',
    'Dec',
  ];
  return 'Added ${added.day} ${months[added.month - 1]} ${added.year}';
}
