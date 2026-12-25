import 'dart:convert';

/// Pads what we encrypt so its size says less about what it is (#407).
///
/// The server sees the size of every encrypted message. Without padding, a
/// reaction, a short reply and a long text each have a telling size. Before
/// encrypting, the text is filled with trailing spaces up to the next bucket;
/// after decrypting, trailing spaces are removed.
///
/// Spaces keep older apps working: everything we encrypt is either chat text
/// (Markdown drops trailing spaces), a hidden payload line (read with its
/// trailing whitespace trimmed) or JSON (which allows trailing whitespace).
class MessagePadding {
  /// Sizes in UTF-8 bytes. Most messages fit in the first one. Above the last,
  /// nothing is added, so a long message never grows past the server's limit
  /// for a chat frame.
  static const buckets = [256, 512, 1024, 2048];

  /// [text] with spaces added up to the next bucket.
  static String pad(String text) {
    final size = utf8.encode(text).length;
    for (final bucket in buckets) {
      if (size <= bucket) return text + ' ' * (bucket - size);
    }
    return text;
  }

  static final _trailingSpaces = RegExp(r' +$');

  /// [text] without the trailing spaces [pad] adds. Text from apps that
  /// don't pad passes through, minus any trailing spaces of its own, which
  /// nothing shows.
  static String strip(String text) => text.replaceFirst(_trailingSpaces, '');
}
