import 'package:flutter_test/flutter_test.dart';
import 'package:mobile/controllers/chat/inbox_controller.dart';

String preview({
  String serverPreview = '',
  bool deleted = false,
  String? local,
  bool mine = false,
  bool isGroup = false,
}) => chatListPreview(
  serverPreview: serverPreview,
  deleted: deleted,
  local: local,
  mine: mine,
  isGroup: isGroup,
);

void main() {
  group('what the chat list shows as the last message', () {
    test('a message the server could read', () {
      expect(
        preview(serverPreview: 'Meet at seven', mine: true),
        'Meet at seven',
      );
    });

    test(
      'the readable copy on this phone, when the server only has ciphertext',
      () {
        expect(preview(local: 'Meet at seven'), 'Meet at seven');
        expect(preview(local: 'Meet at seven', mine: true), 'Meet at seven');
      },
    );

    test('a deleted message, whatever else there is', () {
      expect(
        preview(serverPreview: 'x', local: 'y', deleted: true, mine: true),
        'This message was deleted',
      );
    });

    test('your own message with no copy left says what the chat says', () {
      expect(preview(mine: true), '🔒 Sent from another device');
    });

    test("someone else's message that can't be read is encrypted", () {
      expect(preview(), '🔒 Encrypted message');
    });

    test('a group message has no such thing as sent from another device', () {
      expect(preview(mine: true, isGroup: true), '🔒 Encrypted message');
    });

    test('the server preview wins over an older local copy', () {
      expect(preview(serverPreview: 'new', local: 'old'), 'new');
    });
  });
}
