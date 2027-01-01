import 'package:mobile/core/message_envelope.dart';
import 'package:mobile/services/signal_service.dart';

/// A direct message as it arrives: a Signal envelope, here with [text] itself
/// as its body.
String directMessage(String text) => MessageEnvelope(2, text).encode();

/// Lets [directMessage] be read without a Signal session.
void readDirectMessages() => SignalService().directReader = (body) => body;
