import 'dart:typed_data';

import 'package:pointycastle/digests/sha256.dart';

/// What a new phone shows, as a QR code, so a phone that is already signed in
/// can approve it (see docs/MULTI_DEVICE.md). It holds the request's ID and the
/// server it was made on. It never holds the secret the new phone keeps, so a
/// photo of the code can't be used to collect the login.
class LinkCode {
  final String id;

  /// The server, as `host` or `host:port` (see [serverIdFor]).
  final String server;

  const LinkCode(this.id, this.server);
}

final _uuid = RegExp(
  r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$',
);
final _server = RegExp(r'^[a-z0-9.-]{1,253}(:[0-9]{1,5})?$');

/// How the app names the server it is on: the host, plus the port unless it is
/// the usual 443.
String serverIdFor(String host, String port) {
  final h = host.trim().toLowerCase();
  final p = port.trim();
  return p.isEmpty || p == '443' ? h : '$h:$p';
}

/// The QR code text for a link request.
String linkQrFor({required String server, required String linkId}) => Uri(
  scheme: 'elephant',
  host: 'link',
  queryParameters: {'id': linkId.toLowerCase(), 'server': server.toLowerCase()},
).toString();

/// The link request a QR code points to, or null for any other code.
LinkCode? parseLinkQr(String text) {
  final uri = Uri.tryParse(text.trim());
  if (uri == null || uri.scheme != 'elephant' || uri.host != 'link') {
    return null;
  }
  final id = uri.queryParameters['id']?.toLowerCase();
  final server = uri.queryParameters['server']?.toLowerCase();
  if (id == null || server == null) return null;
  if (!_uuid.hasMatch(id) || !_server.hasMatch(server)) return null;
  return LinkCode(id, server);
}

/// A short code both phones work out from the new phone's identity key and show,
/// so the person can see they are approving the phone in front of them: eight
/// digits, `1234 5678`. A different key gives a different code.
String shortCodeFor(Uint8List identityKey) {
  final digest = SHA256Digest().process(identityKey);
  final n =
      (digest[0] << 24 | digest[1] << 16 | digest[2] << 8 | digest[3]) %
      100000000;
  final digits = n.toString().padLeft(8, '0');
  return '${digits.substring(0, 4)} ${digits.substring(4)}';
}
