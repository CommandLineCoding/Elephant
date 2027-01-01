import 'package:mobile/core/message_envelope.dart';
import 'package:mobile/services/signal_service.dart';

/// A direct message as it arrives: a Signal envelope, here with [text] itself
/// as its body.
String directMessage(String text) => MessageEnvelope(2, text).encode();

/// A group message as it arrives: a sender-key envelope, here with [text]
/// itself as its body.
String groupMessage(String text) => MessageEnvelope(4, text).encode();

/// Lets [groupMessage] be read without sender keys.
void readGroupMessages() => SignalService().groupReader = (body) => body;

/// Lets [directMessage] be read without a Signal session.
void readDirectMessages() => SignalService().directReader = (body) => body;
