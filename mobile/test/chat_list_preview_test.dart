import 'package:flutter_test/flutter_test.dart';
import 'package:mobile/controllers/chat/inbox_controller.dart';

String preview({
  bool deleted = false,
  String? local,
  bool mine = false,
  bool isGroup = false,
}) => chatListPreview(
  deleted: deleted,
  local: local,
  mine: mine,
  isGroup: isGroup,
);

void main() {
  group('what the chat list shows as the last message', () {
    test('the readable copy on this phone', () {
      expect(preview(local: 'Meet at seven'), 'Meet at seven');
      expect(preview(local: 'Meet at seven', mine: true), 'Meet at seven');
    });

    test('a deleted message, whatever else there is', () {
      expect(
        preview(local: 'y', deleted: true, mine: true),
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
  });
}
