// How a device of an account is named, on the server and in the phone's
// session and identity tables (see docs/MULTI_DEVICE.md).

/// The id the server uses for a device: `main` for the first and `d<number>`
/// for the others.
String deviceIdFor(int number) => number <= 1 ? 'main' : 'd$number';

/// The number of the device with this id, or null if the id isn't one that
/// [deviceIdFor] makes.
int? deviceNumberOf(String id) {
  if (id == 'main') return 1;
  final match = RegExp(r'^d([1-9][0-9]{0,2})$').firstMatch(id);
  final number = match == null ? null : int.parse(match[1]!);
  if (number == null || number < 2 || number > 255) return null;
  return number;
}

/// The key a session or an identity is saved under. Device 1 keeps the name
/// alone, as every row saved before several devices existed has it, so no
/// saved session has to move. Other devices are `name/<number>`.
String storeKeyFor(String name, int device) =>
    device <= 1 ? name : '$name/$device';

/// The device a saved key is for, or null if it belongs to another [name].
int? deviceOfStoreKey(String name, String key) {
  if (key == name) return 1;
  final prefix = '$name/';
  if (!key.startsWith(prefix)) return null;
  final number = int.tryParse(key.substring(prefix.length));
  return number != null && number >= 2 ? number : null;
}
