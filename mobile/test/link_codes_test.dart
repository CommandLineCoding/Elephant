import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:mobile/core/link_codes.dart';

void main() {
  const id = '0e3d666e-78fa-4405-b96b-6a157e2554aa';

  group('the server a code was made on', () {
    test('is the host, with the port unless it is the usual one', () {
      expect(
        serverIdFor('Elephant.Example.org', '443'),
        'elephant.example.org',
      );
      expect(serverIdFor('chat.example.org', ''), 'chat.example.org');
      expect(serverIdFor('chat.example.org', '3000'), 'chat.example.org:3000');
      expect(serverIdFor(' 10.0.0.5 ', ' 8080 '), '10.0.0.5:8080');
    });
  });

  group('a link QR code', () {
    test('goes back to what it was made from', () {
      final text = linkQrFor(server: 'chat.example.org:3000', linkId: id);
      final code = parseLinkQr(text)!;
      expect(code.id, id);
      expect(code.server, 'chat.example.org:3000');
    });

    test('is the same whatever the letter case', () {
      final code = parseLinkQr(
        linkQrFor(server: 'Chat.Example.ORG', linkId: id.toUpperCase()),
      )!;
      expect(code.id, id);
      expect(code.server, 'chat.example.org');
    });

    test('holds the request and the server and nothing else', () {
      final uri = Uri.parse(linkQrFor(server: 'a.example', linkId: id));
      expect(uri.queryParameters.keys.toSet(), {'id', 'server'});
      expect(uri.scheme, 'elephant');
    });

    test('is ignored if it is not one', () {
      for (final text in [
        '',
        'hello',
        'https://elephant.example/link?id=$id&server=a.example',
        'elephant://profile?id=$id&server=a.example',
        'elephant://link',
        'elephant://link?id=$id',
        'elephant://link?server=a.example',
        'elephant://link?id=not-a-uuid&server=a.example',
        'elephant://link?id=$id&server=',
        'elephant://link?id=$id&server=a b',
        'elephant://link?id=$id&server=a.example/x',
        'elephant://link?id=$id&server=${'a' * 300}',
        'elephant://link?id=${id}0&server=a.example',
      ]) {
        expect(parseLinkQr(text), isNull, reason: text);
      }
    });

    test('is found with whitespace around it', () {
      final text = linkQrFor(server: 'a.example', linkId: id);
      expect(parseLinkQr('  $text\n'), isNotNull);
    });
  });

  group('the short code', () {
    Uint8List key(int seed) =>
        Uint8List.fromList([for (var i = 0; i < 33; i++) (seed + i) & 0xff]);

    test('is eight digits in two groups', () {
      for (var seed = 0; seed < 50; seed++) {
        expect(shortCodeFor(key(seed)), matches(RegExp(r'^\d{4} \d{4}$')));
      }
    });

    test('is the same for the same key, and differs for another', () {
      expect(shortCodeFor(key(1)), shortCodeFor(key(1)));
      final codes = {
        for (var seed = 0; seed < 200; seed++) shortCodeFor(key(seed)),
      };
      expect(
        codes.length,
        greaterThan(195),
        reason: 'codes should rarely clash',
      );
    });

    test('keeps leading zeros', () {
      // Find a key whose code starts with 0 to be sure padding is kept.
      for (var seed = 0; seed < 5000; seed++) {
        final code = shortCodeFor(key(seed));
        if (code.startsWith('0')) {
          expect(code.length, 9);
          return;
        }
      }
      fail('no code starting with 0 in 5000 keys');
    });

    test('is one known value, so both phones agree', () {
      // SHA-256 of a single zero byte starts 6e340b9c, which is 1848904604;
      // mod 10^8 is 48904604.
      expect(shortCodeFor(Uint8List.fromList([0])), '4890 4604');
    });
  });
}
