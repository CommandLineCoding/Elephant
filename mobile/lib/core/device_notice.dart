import 'message_payload.dart';

/// Ids of the notices made on this phone start with this: the server has no
/// row for them, so a reload of the chat's history must not drop them.
const String localNoticePrefix = 'notice-';

/// A line in a chat saying a contact added a device: "Asha added a device".
/// It is made on this phone when it learns of the new device, and is never
/// sent to anyone, so the other person's chat is not touched.
const String deviceAddedKind = 'device_added';

/// The text of the notice message (shown by anything that doesn't know it), with
/// the numbers of the devices as its payload. The chat names the contact itself.
String deviceAddedContent(List<int> devices) => MessagePayload.encode(
  deviceAddedKind,
  {'devices': devices},
  text: devices.length == 1
      ? 'A device was added. Check the safety number.'
      : '${devices.length} devices were added. Check the safety number.',
);

/// What the notice says.
String deviceAddedText(String who, int count) => count == 1
    ? '$who added a device. Check their safety number.'
    : '$who added $count devices. Check their safety number.';

/// The device numbers a `device_added` payload carries, or null for any other
/// message.
List<int>? deviceAddedOf(MessagePayload? payload) {
  if (payload == null || payload.kind != deviceAddedKind) return null;
  final raw = payload.data['devices'];
  if (raw is! List) return null;
  return [
    for (final n in raw)
      if (n is int && n >= 1 && n <= 255) n,
  ];
}

/// The devices of a contact the phone knew of before it fetched their list:
/// the list it kept, else the first device if it already has a session with
/// them (a contact from before devices were told apart), else none (a contact
/// it is meeting now, who has no devices that were "added").
List<int>? devicesKnownBefore({
  required List<int>? listed,
  required bool hasFirstSession,
}) => listed ?? (hasFirstSession ? [1] : null);

/// The devices that are in [after] and weren't in [before], lowest first. Null
/// if the phone had no list [before]: it learned them for the first time, so
/// nothing was "added".
List<int>? devicesAdded(List<int>? before, List<int> after) {
  if (before == null) return null;
  final known = before.toSet();
  return [
    for (final d in after.toSet())
      if (!known.contains(d)) d,
  ]..sort();
}

/// The devices that were in [before] and aren't in [after], lowest first. Null
/// if the phone had no list [before].
List<int>? devicesRemoved(List<int>? before, List<int> after) {
  if (before == null) return null;
  final now = after.toSet();
  return [
    for (final d in before.toSet())
      if (!now.contains(d)) d,
  ]..sort();
}

/// Whether a contact counts as verified: the server says so, and every device
/// they have now was checked. Someone verified before several devices existed
/// has no list of what was checked ([verified] null), which means device 1.
({bool verified, List<int> unverified}) verificationOf({
  required bool serverVerified,
  required List<int> devices,
  required Set<int>? verified,
}) {
  final checked = verified ?? {1};
  final unverified = [
    for (final d in devices)
      if (!checked.contains(d)) d,
  ]..sort();
  return (
    verified: serverVerified && unverified.isEmpty,
    // "Added since you last checked" only means something for a contact the
    // person did check.
    unverified: serverVerified ? unverified : const [],
  );
}
