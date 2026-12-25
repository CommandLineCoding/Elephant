import 'dart:async';
import 'dart:convert';

import 'package:mobile/controllers/linking_controller.dart';
import 'package:flutter/material.dart';
import 'package:dio/dio.dart';
import 'package:mobile/services/proxy_settings.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:mobile/services/api_services.dart';
import 'package:mobile/services/blocked_users.dart';
import 'package:mobile/controllers/call/call_controller.dart';
import 'package:mobile/controllers/call/group_call_controller.dart';
import 'package:mobile/services/calls/call_log.dart';
import 'package:mobile/services/broadcast_lists.dart';
import 'package:mobile/services/chat_privacy.dart';
import 'package:mobile/services/statuses.dart';
import 'package:mobile/services/chat_folders.dart';
import 'package:mobile/services/chat_appearance.dart';
import 'package:mobile/services/drafts.dart';
import 'package:mobile/services/panic_wipe.dart';
import 'package:mobile/services/nicknames.dart';
import 'package:mobile/services/peer_profiles.dart';
import 'package:mobile/services/privacy_settings.dart';
import 'package:mobile/services/starred_messages.dart';
import 'package:mobile/services/db_services.dart';
import 'package:mobile/services/push/push_prefs.dart';
import 'package:mobile/services/push/push_service.dart';
import 'package:mobile/services/signal_service.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:app_links/app_links.dart';
import 'package:mobile/models/user.dart';

import '../core/constants.dart';
import '../core/profile_limits.dart';
import '../core/invite_links.dart';
import '../core/username.dart';
import '../core/profile_links.dart';
import '../services/auth_service.dart';

class AuthState extends ChangeNotifier {
  final AuthService _authService = AuthService();
  final AppLinks _appLinks = AppLinks();
  final FlutterSecureStorage _storage = const FlutterSecureStorage();
  StreamSubscription<Uri>? _linkSubscription;

  String? _token;
  bool _isLoading = false;
  String? _errorMessage;
  UserModel? _currentUser;
  bool _registrationClosed = false;
  int _registrationCheck = 0;

  /// Full username (with discriminator) assigned at registration, shown once
  /// so the user knows what to log in with.
  String? newlyRegisteredUsername;

  String? get token => _token;
  bool get isLoading => _isLoading;
  String? get errorMessage => _errorMessage;
  UserModel? get currentUser => _currentUser;

  /// Whether the selected server has said it isn't accepting new accounts.
  /// False until it says so, so an older server or a failed check shows
  /// everything as before.
  bool get registrationClosed => _registrationClosed;

  bool _signedInBefore = false;

  /// Whether someone has signed in on this device before, so the sign-in
  /// screen can say "Welcome back" only to returning users.
  bool get hasSignedInBefore => _signedInBefore;

  /// Loads [hasSignedInBefore]. The device remembers the last user until
  /// their account is deleted, so it survives signing out.
  Future<void> loadSignInHistory() async {
    final before = await _storage.read(key: "last_user_id") != null;
    if (before == _signedInBefore) return;
    _signedInBefore = before;
    notifyListeners();
  }

  final Dio _healthClient;

  /// [healthClient] is for tests; the app uses the default.
  AuthState({@visibleForTesting Dio? healthClient})
    : _healthClient =
          healthClient ??
          ProxySettings.instance.route(
            Dio(
              BaseOptions(
                connectTimeout: const Duration(seconds: 6),
                receiveTimeout: const Duration(seconds: 6),
              ),
            ),
          ) {
    AuthService.onSessionExpired = logoutSilently;
    _initDeepLinks();
  }

  // --- Validation (mirrors the server's rules) ---

  static String? validateUsername(String? value, {required bool isRegister}) {
    final text = (value ?? '').trim().toLowerCase();
    if (text.isEmpty) return 'Enter your username';
    if (!isRegister) return null;
    if (text.length < ServerLimits.usernameMin ||
        text.length > ServerLimits.usernameMax) {
      return 'Use ${ServerLimits.usernameMin}–${ServerLimits.usernameMax} characters';
    }
    if (!RegExp(r'^[a-z0-9]+$').hasMatch(text)) {
      return 'Only letters and numbers';
    }
    return null;
  }

  static String? validatePassword(String? value, {required bool isRegister}) {
    final text = value ?? '';
    if (text.isEmpty) return 'Enter your password';
    if (isRegister && text.length < ServerLimits.passwordMin) {
      return 'Use at least ${ServerLimits.passwordMin} characters';
    }
    return null;
  }

  static String? validateDisplayName(String? value) {
    return (value ?? '').trim().isEmpty ? 'Enter a display name' : null;
  }

  /// Reads `data.registration` from a `/api/health` response body.
  static bool isRegistrationClosed(dynamic body) =>
      body is Map &&
      body['data'] is Map &&
      body['data']['registration'] == 'closed';

  /// Asks the selected server whether it accepts new accounts. Any failure
  /// leaves registration available, and an answer from a server the user has
  /// since switched away from is ignored.
  Future<void> refreshRegistrationStatus() async {
    final check = ++_registrationCheck;
    var closed = false;
    try {
      final res = await _healthClient.get(
        Env.buildUrl(
          host: Env.host,
          port: Env.port,
          tls: Env.useTls,
          path: '/api/health',
        ),
      );
      closed = isRegistrationClosed(res.data);
    } catch (_) {}
    if (check != _registrationCheck || closed == _registrationClosed) return;
    _registrationClosed = closed;
    notifyListeners();
  }

  void clearError() {
    if (_errorMessage != null) {
      _errorMessage = null;
      notifyListeners();
    }
  }

  // --- Deep links (OAuth handoff) ---

  Future<void> _initDeepLinks() async {
    try {
      final initialUri = await _appLinks.getInitialLink();
      if (initialUri != null) _handleIncomingUri(initialUri);
    } catch (e) {
      debugPrint("Error reading initial deep link: $e");
    }

    _linkSubscription = _appLinks.uriLinkStream.listen(
      _handleIncomingUri,
      onError: (err) => debugPrint("Deep link stream error: $err"),
    );
  }

  void _handleIncomingUri(Uri uri) {
    if (uri.scheme == 'elephant' && uri.host == 'oauth-callback') {
      handleOAuthCallback(uri);
    } else {
      // A profile or group link waits until someone is signed in.
      if (!ProfileLinks.instance.open(uri)) InviteLinks.instance.open(uri);
    }
  }

  // --- Session ---

  Future<void> loadUserProfile() async {
    if (_token == null) return;

    try {
      final res = await ApiService().getMe();
      final userData = ApiService.dataMap(res.data);
      _currentUser = UserModel.fromJson(userData);
      await _authService.saveUserProfile(jsonEncode(userData));
    } catch (e) {
      debugPrint("Profile fetch failed, using cached profile: $e");
      final cachedData = await _authService.getCachedUserProfile();
      if (cachedData != null) {
        _currentUser = UserModel.fromJson(jsonDecode(cachedData));
      }
    }
    notifyListeners();
  }

  /// Changes the signed-in user's display name. Returns an error message, or
  /// null on success. The new name shows everywhere in the app straight away.
  Future<String?> updateDisplayName(String name) async {
    final error = validateDisplayName(name);
    if (error != null) return error;
    try {
      final res = await ApiService().updateMe(displayName: name.trim());
      final userData = ApiService.dataMap(res.data);
      _currentUser = UserModel.fromJson(userData);
      await _authService.saveUserProfile(jsonEncode(userData));
      notifyListeners();
      return null;
    } catch (e) {
      return ApiService.errorMessage(
        e,
        fallback: "Couldn't change your display name.",
      );
    }
  }

  /// Changes the username to [prefix] and a new four digit number, once every
  /// 30 days. Returns an error message, or null on success. Chats are
  /// unaffected, since they use user IDs; sign-in needs the new username.
  Future<String?> changeUsername(String prefix) async {
    final problem = usernamePrefixProblem(prefix);
    if (problem != null) return problem;
    final wait = nextUsernameChange(
      _currentUser?.usernameChangedAt,
      DateTime.now(),
    );
    if (wait != null) return 'You can change it again after ${_day(wait)}.';
    try {
      final res = await ApiService().updateMe(
        username: prefix.trim().toLowerCase(),
      );
      final userData = ApiService.dataMap(res.data);
      _currentUser = UserModel.fromJson(userData);
      await _authService.saveUserProfile(jsonEncode(userData));
      notifyListeners();
      return null;
    } catch (e) {
      return ApiService.errorMessage(
        e,
        fallback: "Couldn't change your username.",
      );
    }
  }

  /// Saves the "about" text and/or custom status. Pass [statusEmoji] and
  /// [statusText] empty to clear the status; [statusExpiresIn] is how long it
  /// lasts (null for no end). Returns an error message, or null on success.
  Future<String?> updateProfile({
    String? bio,
    String? statusEmoji,
    String? statusText,
    Duration? statusExpiresIn,
  }) async {
    if (bio != null && bio.trim().runes.length > profileBioMax) {
      return 'Keep your about text to $profileBioMax characters.';
    }
    final settingStatus = statusEmoji != null || statusText != null;
    if (settingStatus &&
        (statusText ?? '').trim().runes.length > profileStatusMax) {
      return 'Keep your status to $profileStatusMax characters.';
    }
    try {
      final res = await ApiService().updateMe(
        bio: bio?.trim(),
        status: settingStatus
            ? {
                'emoji': (statusEmoji ?? '').trim(),
                'text': (statusText ?? '').trim(),
                if (statusExpiresIn != null)
                  'expires_in': statusExpiresIn.inSeconds,
              }
            : null,
      );
      final userData = ApiService.dataMap(res.data);
      _currentUser = UserModel.fromJson(userData);
      await _authService.saveUserProfile(jsonEncode(userData));
      notifyListeners();
      return null;
    } catch (e) {
      return ApiService.errorMessage(
        e,
        fallback: "Couldn't save your profile.",
      );
    }
  }

  static String _day(DateTime d) => '${d.day}/${d.month}/${d.year}';

  Future<String?> checkAutoLogin() async {
    _token = await _authService.getToken();

    if (_token != null) {
      await loadUserProfile();
      if (_currentUser != null) {
        unawaited(SignalService().ensureKeysPublished());
        unawaited(PrivacySettings.instance.refresh());
      }
    }

    notifyListeners();
    return _token;
  }

  /// Stores the token pair, loads the profile and publishes E2EE keys.
  Future<bool> _completeSignIn(String accessToken, String refreshToken) async {
    await _authService.saveTokens(accessToken, refreshToken);
    _token = accessToken;
    await loadUserProfile();

    if (_currentUser == null) {
      _errorMessage = "Signed in, but your profile couldn't be loaded.";
      _token = null;
      await _authService.logout();
      return false;
    }

    // Keys on this device belong to whoever signed in last.
    final lastUserId = await _storage.read(key: "last_user_id");
    if (lastUserId != null && lastUserId != _currentUser!.id) {
      await SignalService().wipeLocalKeys();
      await DatabaseHelper.instance.wipeChatData();
    }
    await _storage.write(key: "last_user_id", value: _currentUser!.id);

    await SignalService().ensureKeysPublished();
    unawaited(PushService.instance.onSignedIn());
    unawaited(PrivacySettings.instance.refresh());
    return true;
  }

  /// Before a new phone asks to be linked to an account: nothing of any other
  /// account may be left on it, because the keys it is about to make are the
  /// ones the other phone approves.
  Future<void> prepareToLink() async {
    await SignalService().wipeLocalKeys();
    await DatabaseHelper.instance.wipeChatData();
    await _storage.delete(key: "last_user_id");
  }

  /// Signs in a phone whose link request was approved: it is the device the
  /// server numbered, with the keys it made before asking.
  Future<bool> completeLinkedSignIn(LinkApproval approval) async {
    _isLoading = true;
    _errorMessage = null;
    notifyListeners();
    await SignalService().ownDevice.set(approval.deviceNumber);
    final ok = await _completeSignIn(
      approval.accessToken,
      approval.refreshToken,
    );
    if (!ok) await SignalService().ownDevice.reset();
    _isLoading = false;
    notifyListeners();
    return ok;
  }

  Future<bool> _runAuthRequest(
    Future<Response> Function() request,
    String fallbackError,
  ) async {
    _isLoading = true;
    _errorMessage = null;
    notifyListeners();

    bool success = false;
    try {
      final res = await request();
      final data = ApiService.dataMap(res.data);
      final tokens = data['tokens'];
      if (data['two_factor_required'] == true && data['challenge'] is String) {
        // The password was right; a code from the authenticator app is next.
        twoFactorChallenge = data['challenge'] as String;
      } else if (tokens is Map &&
          tokens['access_token'] != null &&
          tokens['refresh_token'] != null) {
        final user = data['user'];
        if (user is Map) {
          newlyRegisteredUsername = res.statusCode == 201
              ? user['username']?.toString()
              : null;
        }
        success = await _completeSignIn(
          tokens['access_token'],
          tokens['refresh_token'],
        );
      } else {
        _errorMessage = fallbackError;
      }
    } catch (e) {
      _errorMessage = ApiService.errorMessage(e, fallback: fallbackError);
    }

    _isLoading = false;
    notifyListeners();
    return success;
  }

  /// Set after a right password for an account with two-step sign-in: the
  /// sign-in waits for a code. Cleared when it finishes or is cancelled.
  String? twoFactorChallenge;

  /// Gives the code for [twoFactorChallenge]. If the sign-in step ran out
  /// (the server says so), it goes back to the password.
  Future<bool> handleTwoFactor(String code) async {
    final challenge = twoFactorChallenge;
    if (challenge == null) return false;
    final ok = await _runAuthRequest(
      () => _authService.loginTwoFactor(challenge, code.trim()),
      "That code didn't work",
    );
    if (ok) {
      twoFactorChallenge = null;
    } else if ((_errorMessage ?? '').contains('Start again')) {
      twoFactorChallenge = null;
      notifyListeners();
    }
    return ok;
  }

  /// Goes back from the code step to the password.
  void cancelTwoFactor() {
    twoFactorChallenge = null;
    _errorMessage = null;
    notifyListeners();
  }

  Future<bool> handleLogin(String username, String password) {
    return _runAuthRequest(
      () => _authService.login(username.trim().toLowerCase(), password),
      "Couldn't sign you in",
    );
  }

  Future<bool> handleRegister(
    String username,
    String displayName,
    String password,
  ) {
    return _runAuthRequest(
      () => _authService.register(
        username.trim().toLowerCase(),
        displayName.trim(),
        password,
      ),
      "Couldn't create your account",
    );
  }

  Future<void> handleOAuthLogin(String provider) async {
    _errorMessage = null;
    notifyListeners();

    try {
      final launched = await launchUrl(
        Uri.parse("${Env.httpBaseUrl}/auth/$provider"),
        mode: LaunchMode.externalApplication,
      );
      if (!launched) {
        _errorMessage = "Couldn't open the browser for $provider sign-in.";
        notifyListeners();
      }
    } catch (e) {
      _errorMessage = "Couldn't start $provider sign-in.";
      notifyListeners();
    }
  }

  Future<bool> handleOAuthCallback(Uri uri) async {
    final accessToken = uri.queryParameters['access_token'];
    final refreshToken = uri.queryParameters['refresh_token'];

    if (accessToken == null || refreshToken == null) {
      _errorMessage =
          uri.queryParameters['error'] ?? "Sign-in was cancelled or failed.";
      notifyListeners();
      return false;
    }

    _isLoading = true;
    _errorMessage = null;
    notifyListeners();

    final success = await _completeSignIn(accessToken, refreshToken);

    _isLoading = false;
    notifyListeners();
    return success;
  }

  Future<void> logout() async {
    // Needs the token, so before it's dropped.
    await PushService.instance.onSigningOut();
    await _endThisSession();
    BlockedUsers.instance.clear();
    CallController.instance?.hangUp();
    GroupCallController.instance?.hangUp();
    CallLog.instance.clear();
    StarredMessages.instance.clear();
    Drafts.instance.reset();
    ChatFolders.instance.reset();
    BroadcastLists.instance.reset();
    Statuses.instance.reset();
    Nicknames.instance.reset();
    PeerProfiles.instance.reset();
    PrivacySettings.instance.reset();
    ChatPrivacy.instance.reset();
    ChatAppearance.instance.forgetChats();
    _token = null;
    _currentUser = null;
    await _authService.logout();
    notifyListeners();
  }

  /// Tells the server this device signed out, so it leaves the person's list
  /// of signed-in devices and its sign-in can't be used again. If the server
  /// can't be reached, the device is still signed out here, and the entry goes
  /// when its sign-in expires.
  Future<void> _endThisSession() async {
    final id = _authService.sessionId;
    if (id == null) return;
    try {
      await ApiService().signOutSession(id).timeout(const Duration(seconds: 4));
    } catch (e) {
      debugPrint("Couldn't end this device's session on the server: $e");
    }
  }

  /// Deletes the account on the server and erases this device's keys and
  /// chat cache. Returns an error message, or null on success. The caller
  /// then signs out as usual.
  Future<String?> deleteAccount() async {
    try {
      await ApiService().deleteAccount();
    } catch (e) {
      debugPrint("Delete account failed: $e");
      return ApiService.errorMessage(
        e,
        fallback: "Couldn't delete your account.",
      );
    }
    await eraseThisDevice();
    // The server removed the endpoint with the account. Forget it here, so
    // signing out doesn't try to remove it with a token that's now invalid.
    await PushPrefs.setEndpoint(null);
    return null;
  }

  /// Erases this device's keys and chat cache, forgets who signed in last,
  /// and removes the account's saved settings and the cache folder. Each
  /// step is tried even if one before it fails; the first error is thrown at
  /// the end. The caller then signs out as usual.
  Future<void> eraseThisDevice() => runEveryStep([
    SignalService().wipeLocalKeys,
    DatabaseHelper.instance.wipeChatData,
    // After both sets of deletes: the rows they removed stay in the file until
    // it is rewritten.
    DatabaseHelper.instance.compact,
    () => _storage.delete(key: "last_user_id"),
    forgetAccountSettings,
    emptyCache,
  ]);

  void logoutSilently() {
    if (_token != null) {
      BlockedUsers.instance.clear();
      CallController.instance?.hangUp();
      GroupCallController.instance?.hangUp();
      CallLog.instance.clear();
      StarredMessages.instance.clear();
      Drafts.instance.reset();
      ChatFolders.instance.reset();
      BroadcastLists.instance.reset();
      Statuses.instance.reset();
      Nicknames.instance.reset();
      PeerProfiles.instance.reset();
      PrivacySettings.instance.reset();
      ChatPrivacy.instance.reset();
      ChatAppearance.instance.forgetChats();
      _token = null;
      _currentUser = null;
      _errorMessage = "Your session expired. Please sign in again.";
      _authService.logout();
      notifyListeners();
    }
  }

  @override
  void dispose() {
    _linkSubscription?.cancel();
    super.dispose();
  }
}
