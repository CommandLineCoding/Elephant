import 'dart:convert';

/// Ids of the buttons on an incoming call's notification.
const answerCallAction = 'answer_call';
const declineCallAction = 'decline_call';

/// The call a notification is about, from its payload (`{"call": "<id>"}`).
String? callIdFromPayload(String? payload) {
  if (payload == null || payload.isEmpty) return null;
  try {
    final id = (jsonDecode(payload) as Map<String, dynamic>)['call'];
    return id is String && id.isNotEmpty ? id : null;
  } catch (_) {
    return null;
  }
}

/// A call the person missed while the app was closed.
class MissedCallNotice {
  final String id;
  final String callerId;
  final String callerName;
  final DateTime at;

  const MissedCallNotice({
    required this.id,
    required this.callerId,
    required this.callerName,
    required this.at,
  });
}

/// Reads `GET /api/calls/missed`. Entries that aren't well formed are left out.
List<MissedCallNotice> missedCallsFromResponse(dynamic body) {
  if (body is! Map || body['data'] is! List) return const [];
  return [
    for (final raw in body['data'] as List)
      if (raw is Map &&
          (raw['call_id']?.toString() ?? '').isNotEmpty &&
          (raw['caller_id']?.toString() ?? '').isNotEmpty)
        MissedCallNotice(
          id: raw['call_id'].toString(),
          callerId: raw['caller_id'].toString(),
          callerName: raw['caller_display_name']?.toString() ?? '',
          at: DateTime.tryParse(raw['at']?.toString() ?? '') ?? DateTime.now(),
        ),
  ];
}

/// The missed calls that haven't had a notification yet, oldest first, and no
/// more than [limit] of them so a long absence isn't a wall of notifications.
List<MissedCallNotice> missedCallsToNotify(
  List<MissedCallNotice> missed,
  Set<String> alreadyNotified, {
  int limit = 5,
}) {
  final due = [
    for (final m in missed)
      if (!alreadyNotified.contains(m.id)) m,
  ]..sort((a, b) => a.at.compareTo(b.at));
  return due.length > limit ? due.sublist(due.length - limit) : due;
}

/// Text for a missed call. With names hidden, it doesn't say who.
({String title, String body}) missedCallText(
  String callerName, {
  required bool showName,
}) {
  if (!showName || callerName.isEmpty) {
    return (title: 'Elephant', body: 'Missed voice call');
  }
  return (title: callerName, body: 'Missed voice call');
}

/// A tap on "Answer" that is waiting for the call to arrive. Answering starts
/// the app, which then has to connect before the call is there to answer.
class AnswerRequest {
  AnswerRequest({this.life = const Duration(seconds: 60)});

  /// The app's own.
  static AnswerRequest instance = AnswerRequest();

  /// How long a request is good for: a call only rings for a minute.
  final Duration life;

  String? _callId;
  DateTime? _at;

  void request(String callId, {DateTime? now}) {
    _callId = callId;
    _at = now ?? DateTime.now();
  }

  /// Whether the person asked to answer [callId]. A request is used up by the
  /// first call it matches, and an old one is ignored.
  bool take(String callId, {DateTime? now}) {
    final at = _at;
    final matches = _callId == callId;
    final fresh = at != null && (now ?? DateTime.now()).difference(at) <= life;
    if (matches) {
      _callId = null;
      _at = null;
    }
    return matches && fresh;
  }
}

/// What to do with a tap on a call notification's button that doesn't open the
/// app. Only "Decline" is one: it is sent to the server so the caller stops
/// ringing. Returns whether it was one.
Future<bool> handleCallAction({
  required String? actionId,
  required String? payload,
  required Future<void> Function(String callId) decline,
}) async {
  if (actionId != declineCallAction) return false;
  final id = callIdFromPayload(payload);
  if (id == null) return false;
  await decline(id);
  return true;
}
