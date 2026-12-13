import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:mobile/services/nicknames.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:mobile/models/inbox_item.dart';
import 'package:mobile/services/push/call_notifications.dart';

/// The conversations that deserve a notification: they have unread messages
/// newer than both the last one we notified about and [since], and aren't
/// [muted] (lowercase chat IDs). A message request never gets one.
List<InboxItem> chatsToNotify(
  List<InboxItem> conversations,
  Map<String, int> lastNotified, {
  required DateTime since,
  Set<String> muted = const {},
}) {
  return [
    for (final chat in conversations)
      if (chat.unreadCount > 0 &&
          !chat.isRequest &&
          !muted.contains(chat.id.toLowerCase()) &&
          chat.timestamp.millisecondsSinceEpoch >
              (lastNotified[chat.id] ?? since.millisecondsSinceEpoch))
        chat,
  ];
}

/// Notification text. It never contains message text: the app can't decrypt in
/// the background, and the text shouldn't go through the notification system.
({String title, String body}) notificationText(
  InboxItem chat, {
  required bool showName,
}) {
  final body = chat.unreadCount > 1
      ? '${chat.unreadCount} new messages'
      : 'New message';
  if (!showName) return (title: 'Elephant', body: body);
  return (
    title: chat.shownTitle.isEmpty
        ? (chat.username ?? 'Elephant')
        : chat.shownTitle,
    body: body,
  );
}

/// Text for an incoming call. With names hidden, it doesn't say who. It says
/// "call", not "voice call": it is shown before the offer can be read, and
/// only the offer says whether there is video.
({String title, String body}) callNotificationText(
  String callerName, {
  required bool showName,
}) {
  if (!showName || callerName.isEmpty) {
    return (title: 'Incoming call', body: 'Tap to answer in Elephant');
  }
  return (title: callerName, body: 'Incoming call · Tap to answer');
}

/// Text for a call going in a group. With names hidden, it doesn't say which
/// group. Opening it connects, and the call rings with Join and Decline.
({String title, String body}) groupCallNotificationText(
  String groupName, {
  required bool showName,
}) {
  if (!showName || groupName.isEmpty) {
    return (title: 'Group call', body: 'Tap to open Elephant and join');
  }
  return (title: groupName, body: 'Group call · Tap to join');
}

/// What a notification's tap hands back to the app.
String chatPayload(InboxItem chat) =>
    jsonEncode({'id': chat.id, 'group': chat.isGroup});

String? chatIdFromPayload(String? payload) {
  if (payload == null || payload.isEmpty) return null;
  try {
    final id = (jsonDecode(payload) as Map<String, dynamic>)['id'];
    return id is String && id.isNotEmpty ? id : null;
  } catch (_) {
    return null;
  }
}

/// Shows and clears local notifications.
class PushNotifier {
  static const channelId = 'messages';
  static const callChannelId = 'incoming_calls';
  static const _callNotificationId = 7002;
  static const _icon = 'ic_stat_notify';

  final FlutterLocalNotificationsPlugin _plugin =
      FlutterLocalNotificationsPlugin();

  Future<void> init({
    DidReceiveNotificationResponseCallback? onTap,
    DidReceiveBackgroundNotificationResponseCallback? onBackgroundTap,
  }) async {
    await _plugin.initialize(
      settings: const InitializationSettings(
        android: AndroidInitializationSettings(_icon),
      ),
      onDidReceiveNotificationResponse: onTap,
      onDidReceiveBackgroundNotificationResponse: onBackgroundTap,
    );
    await _android?.createNotificationChannel(
      const AndroidNotificationChannel(
        channelId,
        'Messages',
        description: 'Alerts for new messages',
        importance: Importance.high,
      ),
    );
    await _android?.createNotificationChannel(
      const AndroidNotificationChannel(
        callChannelId,
        'Incoming calls',
        description: 'Rings when someone calls while Elephant is closed',
        importance: Importance.max,
        sound: UriAndroidNotificationSound(
          'content://settings/system/ringtone',
        ),
        audioAttributesUsage: AudioAttributesUsage.notificationRingtone,
      ),
    );
  }

  AndroidFlutterLocalNotificationsPlugin? get _android => _plugin
      .resolvePlatformSpecificImplementation<
        AndroidFlutterLocalNotificationsPlugin
      >();

  /// Asks for the Android 13+ notification permission. True if granted (or
  /// not needed).
  Future<bool> requestPermission() async {
    final android = _android;
    if (android == null) return true;
    return await android.requestNotificationsPermission() ?? false;
  }

  Future<bool> permissionGranted() async {
    final android = _android;
    if (android == null) return true;
    return await android.areNotificationsEnabled() ?? false;
  }

  /// The chat the app was launched from, if a notification was tapped while
  /// the app wasn't running.
  Future<String?> launchChatId() async {
    final details = await _plugin.getNotificationAppLaunchDetails();
    if (details?.didNotificationLaunchApp != true) return null;
    return chatIdFromPayload(details?.notificationResponse?.payload);
  }

  /// The call the app was started to answer, if "Answer" was tapped on the
  /// call notification while the app wasn't running.
  Future<String?> launchAnswerCallId() async {
    final details = await _plugin.getNotificationAppLaunchDetails();
    if (details?.didNotificationLaunchApp != true) return null;
    final response = details?.notificationResponse;
    if (response?.actionId != answerCallAction) return null;
    return callIdFromPayload(response?.payload);
  }

  Future<void> showChat(InboxItem chat, {required bool showName}) async {
    final text = notificationText(chat, showName: showName);
    try {
      await _plugin.show(
        id: chat.id.hashCode & 0x7fffffff,
        title: text.title,
        body: text.body,
        payload: chatPayload(chat),
        notificationDetails: const NotificationDetails(
          android: AndroidNotificationDetails(
            channelId,
            'Messages',
            channelDescription: 'Alerts for new messages',
            importance: Importance.high,
            priority: Priority.high,
            category: AndroidNotificationCategory.message,
            // Hide the sender on the lock screen until the phone is unlocked.
            visibility: NotificationVisibility.private,
          ),
        ),
      );
    } catch (e) {
      debugPrint('Could not show a notification: $e');
    }
  }

  /// Rings for a call while the app is closed. Opening it (or the screen
  /// coming on, where full-screen notifications are allowed) starts the app,
  /// which connects and shows the call. It stops after the minute a call
  /// rings for.
  Future<void> showIncomingCall(
    String callId,
    String callerName, {
    required bool showName,
    String? groupName,
  }) async {
    final isGroup = groupName != null;
    final text = isGroup
        ? groupCallNotificationText(groupName, showName: showName)
        : callNotificationText(callerName, showName: showName);
    try {
      await _plugin.show(
        id: _callNotificationId,
        title: text.title,
        body: text.body,
        payload: jsonEncode({'call': callId}),
        notificationDetails: NotificationDetails(
          android: AndroidNotificationDetails(
            callChannelId,
            'Incoming calls',
            channelDescription:
                'Rings when someone calls while Elephant is closed',
            importance: Importance.max,
            priority: Priority.max,
            category: AndroidNotificationCategory.call,
            fullScreenIntent: true,
            ongoing: true,
            autoCancel: true,
            timeoutAfter: 60000,
            audioAttributesUsage: AudioAttributesUsage.notificationRingtone,
            // FLAG_INSISTENT: the ringtone repeats until answered or gone.
            additionalFlags: Int32List.fromList([4]),
            visibility: NotificationVisibility.private,
            // A group call has no Answer or Decline here: opening the app
            // connects, and the call rings with Join and Decline.
            actions: isGroup
                ? const []
                : const [
                    // Opens the app, which answers as soon as the call has arrived.
                    AndroidNotificationAction(
                      answerCallAction,
                      'Answer',
                      showsUserInterface: true,
                      cancelNotification: true,
                    ),
                    // Turns the call down without opening the app.
                    AndroidNotificationAction(
                      declineCallAction,
                      'Decline',
                      cancelNotification: true,
                    ),
                  ],
          ),
        ),
      );
    } catch (e) {
      debugPrint('Could not show the incoming call: $e');
    }
  }

  /// Stops the ringing: the call ended before the app connected.
  Future<void> cancelCall() async {
    try {
      await _plugin.cancel(id: _callNotificationId);
    } catch (e) {
      debugPrint('Could not clear the incoming call: $e');
    }
  }

  /// "Missed voice call". Tapping it opens the chat with the caller.
  Future<void> showMissedCall(
    MissedCallNotice call, {
    required bool showName,
  }) async {
    final text = missedCallText(call.callerName, showName: showName);
    try {
      await _plugin.show(
        id: call.id.hashCode & 0x7fffffff,
        title: text.title,
        body: text.body,
        payload: jsonEncode({'id': call.callerId, 'group': false}),
        notificationDetails: const NotificationDetails(
          android: AndroidNotificationDetails(
            channelId,
            'Messages',
            channelDescription: 'Alerts for new messages',
            importance: Importance.high,
            priority: Priority.high,
            category: AndroidNotificationCategory.missedCall,
            visibility: NotificationVisibility.private,
          ),
        ),
      );
    } catch (e) {
      debugPrint('Could not show a missed call: $e');
    }
  }

  Future<void> cancelAll() => _plugin.cancelAll();
}
