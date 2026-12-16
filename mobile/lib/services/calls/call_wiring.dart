import '../../controllers/call/call_controller.dart';
import '../../controllers/call/group_call_controller.dart';
import '../../controllers/chat/inbox_controller.dart';
import '../../core/message_envelope.dart';
import '../api_services.dart';
import '../signal_service.dart';
import '../ws_service.dart';
import 'call_log.dart';
import 'call_media.dart';
import 'call_sounds.dart';

/// The app's [GroupCallController], on the same WebRTC, WebSocket and Signal.
GroupCallController createGroupCallController(
  InboxController inbox, {
  required String Function() myId,
}) {
  return GroupCallController(
    createMedia: WebRtcCallMedia.new,
    sounds: CallSounds(),
    send: WebSocketService().emit,
    encrypt: _encrypt,
    decrypt: decryptCallSignal,
    iceServers: ApiService().iceServers,
    nameOf: (id) => _nameOf(inbox, id),
    myId: myId,
    inOtherCall: () => CallController.instance?.isActive ?? false,
  );
}

/// The app's [CallController], on WebRTC, the WebSocket and Signal.
CallController createCallController(InboxController inbox) {
  return CallController(
    createMedia: WebRtcCallMedia.new,
    sounds: CallSounds(),
    log: CallLog.instance,
    send: WebSocketService().emit,
    encrypt: _encrypt,
    decrypt: decryptCallSignal,
    sealOffer: _sealOffer,
    iceServers: ApiService().iceServers,
    nameOf: (id) => _nameOf(inbox, id),
  );
}

/// Encrypts for one of the contact's devices (their first, if none is named).
Future<String> _encrypt(String peerId, String text, {int? device}) async {
  if (!await SignalService().establishSessionIfNeeded(peerId)) {
    throw StateError("Couldn't reach this contact's encryption keys");
  }
  return SignalService().encryptDirect(peerId, text, device: device);
}

/// Seals the offer for every device the contact has, so each rings with an
/// offer it can read. A person with one device, their first, gets it as before.
Future<OfferSeal> _sealOffer(String peerId, String text) async {
  final devices = await SignalService().establishSessions(peerId);
  if (devices.isEmpty) {
    throw StateError("Couldn't reach this contact's encryption keys");
  }
  if (devices.length == 1 && devices.first == 1) {
    return OfferSeal.single(await SignalService().encryptDirect(peerId, text));
  }
  return OfferSeal.copies([
    for (final device in devices)
      {
        'user_id': peerId,
        'device': device,
        'content': await SignalService().encryptDirect(
          peerId,
          text,
          device: device,
        ),
      },
  ]);
}

/// Decrypts call setup from one of [peerId]'s devices. Only a Signal message is accepted:
/// anything sent in the clear could have come from the server, which must
/// not be able to set up (and so listen in on) a call.
Future<String?> decryptCallSignal(
  String peerId,
  String content, {
  int device = 1,
}) async {
  final envelope = MessageEnvelope.tryParse(content);
  if (envelope == null || envelope.isPlaintext) return null;
  final text = await SignalService().decodeIncoming(
    peerId,
    content,
    senderDevice: device,
  );
  return MessageEnvelope.isUnreadable(text) ? null : text;
}

Future<String> _nameOf(InboxController inbox, String userId) async {
  for (final item in inbox.inbox) {
    if (!item.isGroup && item.id.toLowerCase() == userId.toLowerCase()) {
      return item.title;
    }
  }
  try {
    final response = await ApiService().getUser(userId);
    final data = ApiService.dataMap(response.data);
    final name =
        data['display_name']?.toString() ?? data['username']?.toString();
    if (name != null && name.isNotEmpty) return name;
  } catch (_) {}
  return 'Someone';
}
