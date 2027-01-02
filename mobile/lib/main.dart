import 'core/device_notice.dart';

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import 'package:mobile/l10n/l10n.dart';
import 'package:mobile/providers/group_controller_provider.dart';
import 'package:mobile/themes/theme_provider.dart';
import 'package:mobile/widgets/app_lock_gate.dart';
import 'package:mobile/widgets/ui/surfaces.dart';

import 'core/constants.dart';
import 'services/auth_service.dart';
import 'services/push/push_service.dart';
import 'services/app_lock.dart';
import 'services/panic_wipe.dart';
import 'services/db_services.dart';
import 'models/message.dart';
import 'pages/settings/linked_devices.dart';
import 'services/chat/direct_resender.dart';
import 'services/signal_service.dart';
import 'services/ws_service.dart';
import 'services/expiry_sweeper.dart';
import 'services/chat_appearance.dart';
import 'services/privacy_settings.dart';
import 'services/statuses.dart';
import 'services/screen_security.dart';
import 'pages/auth/login_page.dart';
import 'pages/home/home_page.dart';
import 'pages/settings/accounts.dart' show panicWipe;
import 'controllers/auth_state.dart';

import 'controllers/chat/active_chat_controller.dart';
import 'controllers/chat/chat_connection_controller.dart';
import 'controllers/chat/chat_search_controller.dart';
import 'controllers/chat/group_details_controller.dart';
import 'controllers/chat/inbox_controller.dart';
import 'services/chat/chat_event_handler.dart';
import 'controllers/call/call_controller.dart';
import 'controllers/call/group_call_controller.dart';
import 'pages/call/call_page.dart';
import 'pages/call/group_call_page.dart';
import 'widgets/adaptive_shell.dart';
import 'widgets/date_locale.dart';
import 'services/calls/call_wiring.dart';
import 'services/group_encryption.dart';
import 'services/language_settings.dart';
import 'services/motion_settings.dart';
import 'services/proxy_settings.dart';
import 'services/group_keys.dart';
import 'services/group_keys_wiring.dart';
import 'widgets/ui/feedback.dart';

/// Lets an incoming call open the call screen from anywhere in the app.
final appNavigatorKey = GlobalKey<NavigatorState>();

final _callRoutes = CallRouteObserver();

Future<void> main(List<String> args) async {
  WidgetsFlutterBinding.ensureInitialized();
  await Env.init();
  await ProxySettings.instance.load();
  await AuthService().initTokens();
  await PushService.instance.init(args);

  // A push can start the app without anyone opening it. Then there's no UI to
  // build: the push service handles the message and that's all.
  if (args.contains(PushService.backgroundArg)) return;

  await ScreenSecurity.load();
  await AppLock.instance.load();
  await PanicWipe.instance.load();
  await PrivacySettings.instance.loadLocal();
  await ChatAppearance.instance.load();
  await MotionSettings.instance.load();
  await LanguageSettings.instance.load();

  final themeProvider = ThemeProvider();
  await themeProvider.load();

  final authState = AuthState();
  String currentUserId() => authState.currentUser?.id ?? '';

  final groupDetailsController = GroupDetailsController();
  final inboxController = InboxController()
    ..currentUserIdProvider = currentUserId;
  final activeChatController = ActiveChatController()
    ..currentUserIdProvider = currentUserId
    ..onMessageEdited = inboxController.updatePreviewForEdit
    ..onChatSent = inboxController.markInboxItemAsSent
    ..onMessageDeleted = (_) => inboxController.loadInbox();

  authState.confirmReplace = confirmReplacingPhone;
  authState.onSessionEnded = () {
    inboxController.clearInbox();
    activeChatController.reset();
    groupDetailsController.clearCache();
  };

  ExpirySweeper(
    deleteExpired: DatabaseHelper.instance.deleteExpiredMessages,
    onSweep: activeChatController.pruneExpired,
    onDeleted: inboxController.loadInbox,
  ).start();

  final callController = createCallController(inboxController);
  CallController.instance = callController;
  callController.onIncoming = () {
    appNavigatorKey.currentState?.push(CallPage.route(callController));
  };

  final groupCallController = createGroupCallController(
    inboxController,
    myId: currentUserId,
  );
  GroupCallController.instance = groupCallController;
  groupCallController.onIncoming = () {
    appNavigatorKey.currentState?.push(
      GroupCallPage.route(groupCallController),
    );
  };

  final groupKeys = createGroupKeys(
    myId: currentUserId,
    // A key arrived: a chat that was waiting for it reads again.
    catchUp: activeChatController.catchUpDirectChat,
    onKeyAccepted: (groupId, _) {
      if (activeChatController.currentChatUserId?.toLowerCase() ==
          groupId.toLowerCase()) {
        unawaited(activeChatController.openChat(groupId, isGroup: true));
      }
    },
  );

  activeChatController.onKeyMessage = (senderId, payload, device) =>
      groupKeys.handle(senderId, payload, senderDevice: device);
  final groupEncryption = GroupEncryption(
    keys: groupKeys,
    ledger: PrefsGroupKeyLedger(),
    myId: currentUserId,
  );
  activeChatController.groupEncryption = groupEncryption;

  // One of our own devices was removed: it holds the group keys our other
  // devices gave out, so each of our keys is changed.
  SignalService().onOwnDevicesRemoved = (_) {
    unawaited(groupEncryption.ownDeviceRemoved());
  };

  // A contact added a device: say so in their chat, so the person can check
  // their safety number.
  SignalService().onContactDevicesAdded = (userId, added) {
    unawaited(
      activeChatController.addNotice(
        userId.toLowerCase(),
        deviceAddedContent(added),
      ),
    );
  };

  // A message sent to devices that have changed is sent again for the devices
  // there are now, from the text this phone kept.
  final directResender = DirectResender(
    myId: currentUserId,
    loadMessage: (id) async {
      final db = await DatabaseHelper.instance.database;
      final rows = await db.query(
        'messages',
        where: 'id = ? COLLATE NOCASE',
        whereArgs: [id],
      );
      return rows.isEmpty
          ? SentKeyMessages.instance.find(id)
          : Message.fromRow(rows.first);
    },
    syncDevices: SignalService().syncDevices,
    prepare: SignalService().prepareDirect,
    emit: WebSocketService().emit,
    requeue: (id, payload) async {
      await DatabaseHelper.instance.removeQueuedAction(id);
      await DatabaseHelper.instance.queueAction(id, 'send_chat', payload);
    },
    refreshDevices: SignalService().refreshFor,
    hold: (message) async {
      final payload = message.payload;
      if (!GroupKeys.isKeyPayload(payload)) {
        await activeChatController.holdUnsent(message.id);
        return;
      }
      // A group key that didn't get there goes again with our next message.
      final group = payload!.field<String>('group');
      if (group != null) {
        await groupEncryption.keyNotDelivered(group, message.receiverId);
      }
    },
  );

  runApp(
    MultiProvider(
      providers: [
        ChangeNotifierProvider.value(value: themeProvider),
        ChangeNotifierProvider.value(value: authState),
        ChangeNotifierProvider(create: (_) => GroupController()),
        ChangeNotifierProvider.value(value: inboxController),
        ChangeNotifierProvider.value(value: activeChatController),
        ChangeNotifierProvider.value(value: callController),
        ChangeNotifierProvider(create: (_) => ChatSearchController()),
        ChangeNotifierProvider.value(value: groupDetailsController),
        ChangeNotifierProvider(
          create: (_) => ChatConnectionController(
            eventHandler: ChatEventHandler(
              inboxController: inboxController,
              activeChatController: activeChatController,
              currentUserIdProvider: currentUserId,
              onGroupUpdated: groupDetailsController.refreshInfo,
              groupKeys: groupKeys,
              groupEncryption: groupEncryption,
              onUpdateRequired: (messageId, reason) {
                unawaited(activeChatController.dropRefusedSend(messageId));
                final context = appNavigatorKey.currentContext;
                if (context != null) {
                  showSnack(
                    context,
                    reason.isEmpty
                        ? 'Some members need to update Elephant before this group can be used.'
                        : reason,
                    isError: true,
                  );
                }
              },
              onDevicesChanged: (messageId, devices) =>
                  directResender.resend(messageId, devices),
              onDirectRefused: directResender.resendRefused,
              onSendFailed: directResender.failed,
              resendUnsent: directResender.retry,
              onDeviceListChanged: () {
                // Our own devices changed: relearn them (noticing one that was
                // removed), and refresh the list if it is open.
                unawaited(SignalService().syncOwnDevices(currentUserId()));
                LinkedDevicesChanges.instance.changed();
                final context = appNavigatorKey.currentContext;
                if (context != null) {
                  showSnack(context, 'The devices on your account changed');
                }
              },
              onStatusChanged: () =>
                  unawaited(Statuses.instance.refresh(currentUserId())),
            ),
          ),
        ),
      ],
      child: const MyApp(),
    ),
  );
}

class MyApp extends StatelessWidget {
  const MyApp({super.key});

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge([
        MotionSettings.instance,
        LanguageSettings.instance,
      ]),
      builder: (context, _) {
        final phoneAsks = WidgetsBinding
            .instance
            .platformDispatcher
            .accessibilityFeatures
            .disableAnimations;
        final reduced = MotionSettings.instance.reduced(phoneAsks: phoneAsks);
        return MaterialApp(
          title: 'Elephant',
          navigatorKey: appNavigatorKey,
          navigatorObservers: [_callRoutes],
          locale: LanguageSettings.instance.locale,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          debugShowCheckedModeBanner: false,
          theme: context.watch<ThemeProvider>().themeData,
          themeAnimationDuration: reduced
              ? Duration.zero
              : const Duration(milliseconds: 350),
          // Screens without an app bar (sign-in, the home tabs) still need the
          // status bar to match the theme.
          builder: (context, child) {
            final media = MediaQuery.of(context);
            final theme = Theme.of(context);
            // With motion reduced, screens appear without sliding, and every
            // screen can tell through MediaQuery.disableAnimations.
            return MediaQuery(
              data: media.copyWith(
                disableAnimations: MotionSettings.instance.reduced(
                  phoneAsks: media.disableAnimations,
                ),
              ),
              child: Theme(
                data: reduced
                    ? theme.copyWith(pageTransitionsTheme: noMotionTransitions)
                    : theme,
                child: AnnotatedRegion<SystemUiOverlayStyle>(
                  value: theme.appBarTheme.systemOverlayStyle!,
                  child: DateLocale(
                    child: AppLockGate(
                      // The lock screen sits above the app's navigator.
                      onPanicWipe: () => panicWipe(
                        context,
                        navigator: appNavigatorKey.currentState,
                      ),
                      child: child!,
                    ),
                  ),
                ),
              ),
            );
          },
          home: const SessionGateway(),
        );
      },
    );
  }
}

/// Asks before the chats and keys on this phone are erased for another account.
Future<bool> confirmReplacingPhone(String? newUsername) async {
  // A sign-in link can open the app before its first screen is up.
  for (var i = 0; i < 100 && appNavigatorKey.currentContext == null; i++) {
    await Future<void>.delayed(const Duration(milliseconds: 100));
  }
  final context = appNavigatorKey.currentContext;
  if (context == null || !context.mounted) return false;
  final who = newUsername ?? 'another account';
  return confirmAction(
    context,
    title: 'Erase the chats on this phone?',
    message:
        'Someone used Elephant on this phone before. Continuing with $who '
        'erases their chats and encryption keys from it. This can\'t be undone.',
    confirmLabel: 'Erase and continue',
    destructive: true,
  );
}

class SessionGateway extends StatefulWidget {
  const SessionGateway({super.key});

  @override
  State<SessionGateway> createState() => _SessionGatewayState();
}

class _SessionGatewayState extends State<SessionGateway> {
  bool _hasCheckedAutoLogin = false;
  String? _lastInitializedToken;

  @override
  void initState() {
    super.initState();
    _performInitialAutoLoginCheck();
  }

  void _initChatSession() {
    context.read<ChatConnectionController>().connectWebSocket();
    context.read<InboxController>().loadInbox();
  }

  void _performInitialAutoLoginCheck() async {
    final token = await context.read<AuthState>().checkAutoLogin();

    if (token != null && mounted) {
      _lastInitializedToken = token;
      _initChatSession();
    }

    if (mounted) setState(() => _hasCheckedAutoLogin = true);
  }

  @override
  Widget build(BuildContext context) {
    if (!_hasCheckedAutoLogin) return const _Splash();

    final authState = context.watch<AuthState>();
    final token = authState.token;

    if (token != null && _lastInitializedToken == null) {
      _lastInitializedToken = token;
      WidgetsBinding.instance.addPostFrameCallback((_) => _initChatSession());
    } else if (token == null) {
      _lastInitializedToken = null;
    }

    return AnimatedSwitcher(
      duration: context.motion(const Duration(milliseconds: 400)),
      child: token != null
          ? const AdaptiveShell(key: ValueKey('home'), child: HomePage())
          : const LoginPage(key: ValueKey('login')),
    );
  }
}

class _Splash extends StatelessWidget {
  const _Splash();

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: ScreenBackground(
        child: Center(
          child: Image.asset(
            'assets/launcher/elephant.png',
            width: 96,
            height: 96,
          ),
        ),
      ),
    );
  }
}
