import 'package:flutter_test/flutter_test.dart';
import 'package:mobile/controllers/chat/inbox_controller.dart';
import 'package:mobile/models/inbox_item.dart';
import 'package:mobile/services/chat/chat_event_handler.dart';
import 'package:mobile/services/ws_service.dart';

import 'chat_harness.dart';

/// Records which messages were confirmed, instead of touching the database.
class _ConfirmingChat extends TestChat {
  final confirmed = <String>[];

  @override
  Future<void> markMessageAsSynced(String messageId) async =>
      confirmed.add(messageId);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(mockPlatformChannels);

  final ws = WebSocketService();
  tearDown(ws.disconnect);

  group('whether the server confirms messages', () {
    test('not when nothing has been heard from it', () async {
      ws.disconnect();
      expect(await ws.confirmsSends(), isFalse);
    });

    test('yes when its hello offers message_sent', () async {
      ws.noteHello({
        'type': 'hello',
        'features': ['message_sent'],
      });
      expect(await ws.confirmsSends(), isTrue);
    });

    test('no when its hello does not', () async {
      ws.noteHello({'type': 'hello', 'features': <String>[]});
      expect(await ws.confirmsSends(), isFalse);
      ws.noteHello({'type': 'hello'});
      expect(await ws.confirmsSends(), isFalse);
    });

    test('forgotten when the connection closes', () async {
      ws.noteHello({
        'type': 'hello',
        'features': ['message_sent'],
      });
      ws.disconnect();
      expect(await ws.confirmsSends(), isFalse);
    });
  });

  group('the server confirming a message', () {
    ChatEventHandler handlerFor(_ConfirmingChat chat) => ChatEventHandler(
      inboxController: InboxController(),
      activeChatController: chat,
      currentUserIdProvider: () => 'me',
    );

    test('marks it sent', () async {
      final chat = _ConfirmingChat()..currentUserIdProvider = (() => 'me');
      await handlerFor(
        chat,
      ).handleIncomingEvent({'type': 'message_sent', 'message_id': 'm1'});
      expect(chat.confirmed, ['m1']);
    });

    test('without an id does nothing', () async {
      final chat = _ConfirmingChat()..currentUserIdProvider = (() => 'me');
      await handlerFor(chat).handleIncomingEvent({'type': 'message_sent'});
      expect(chat.confirmed, isEmpty);
    });

    test('a hello is read by the connection', () async {
      final chat = _ConfirmingChat()..currentUserIdProvider = (() => 'me');
      await handlerFor(chat).handleIncomingEvent({
        'type': 'hello',
        'features': ['message_sent'],
      });
      expect(await ws.confirmsSends(), isTrue);
    });
  });

  group('the chat list', () {
    InboxItem item(String status, {String sender = 'me'}) => InboxItem(
      id: 'c1',
      title: 'Ava',
      lastMessage: 'Booked the cabin',
      timestamp: DateTime(2027),
      isGroup: false,
      lastMessageSender: sender,
      lastMessageSyncStatus: status,
    );

    test('shows a waiting message as sent once the server has it', () {
      final inbox = InboxController()..inbox = [item('pending')];
      var changes = 0;
      inbox.addListener(() => changes++);
      inbox.markInboxItemAsSent('c1');
      expect(inbox.inbox.single.lastMessageSyncStatus, 'synced');
      expect(changes, 1);
    });

    test('leaves other chats and sent messages alone', () {
      final inbox = InboxController()..inbox = [item('synced')];
      var changes = 0;
      inbox.addListener(() => changes++);
      inbox.markInboxItemAsSent('c1');
      inbox.markInboxItemAsSent('nobody');
      expect(inbox.inbox.single.lastMessageSyncStatus, 'synced');
      expect(changes, 0);
    });
  });
}
