import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';

import '../core/link_codes.dart';
import '../services/api_services.dart';
import '../services/linked_devices.dart';

/// What the server gave a new phone when its request was approved: its login,
/// and which device of the account it is.
class LinkApproval {
  final String accessToken;
  final String refreshToken;
  final int deviceNumber;

  const LinkApproval({
    required this.accessToken,
    required this.refreshToken,
    required this.deviceNumber,
  });
}

/// A request that was made: its ID, the secret only this phone keeps, and when
/// it runs out.
class LinkCreated {
  final String id;
  final String secret;
  final DateTime expiresAt;

  const LinkCreated(this.id, this.secret, this.expiresAt);
}

/// How a poll for the answer came out.
enum LinkPollStatus { pending, approved, over, unknown }

class LinkPoll {
  final LinkPollStatus status;
  final LinkApproval? approval;

  const LinkPoll(this.status, [this.approval]);
}

/// The server calls a new phone makes, with no sign-in. A class so a test can
/// stand in for the server.
abstract class LinkRequestApi {
  Future<LinkCreated> create(Map<String, dynamic> body);
  Future<LinkPoll> poll(String id, String secret);
}

class ServerLinkRequestApi implements LinkRequestApi {
  const ServerLinkRequestApi();

  @override
  Future<LinkCreated> create(Map<String, dynamic> body) async {
    try {
      final data = ApiService.dataMap(
        (await ApiService().createLink(body)).data,
      );
      return LinkCreated(
        data['link_id'].toString(),
        data['secret'].toString(),
        DateTime.tryParse(data['expires_at']?.toString() ?? '')?.toLocal() ??
            DateTime.now().add(const Duration(minutes: 5)),
      );
    } on DioException catch (e) {
      final data = e.response?.data;
      if (data is Map && data['error_code'] == 'multi_device_off') {
        throw const LinkingUnavailable();
      }
      rethrow;
    }
  }

  @override
  Future<LinkPoll> poll(String id, String secret) async {
    try {
      final data = ApiService.dataMap(
        (await ApiService().pollLink(id, secret)).data,
      );
      if (data['status'] != 'approved') {
        return const LinkPoll(LinkPollStatus.pending);
      }
      final tokens = data['tokens'];
      final number = data['device_number'];
      if (tokens is! Map || number is! num) {
        return const LinkPoll(LinkPollStatus.unknown);
      }
      return LinkPoll(
        LinkPollStatus.approved,
        LinkApproval(
          accessToken: tokens['access_token'].toString(),
          refreshToken: tokens['refresh_token'].toString(),
          deviceNumber: number.toInt(),
        ),
      );
    } on DioException catch (e) {
      final code = e.response?.statusCode;
      if (code == 410) return const LinkPoll(LinkPollStatus.over);
      if (code == 404) return const LinkPoll(LinkPollStatus.unknown);
      rethrow;
    }
  }
}

enum LinkingStage {
  /// Not started.
  idle,

  /// Making the keys and asking the server.
  starting,

  /// Showing the code, waiting for another phone to approve it.
  waiting,

  /// Approved, and the login was handed over.
  approved,

  /// Nobody approved it in time, or it was ended. Start again.
  expired,

  /// The server doesn't let devices be linked.
  unavailable,

  /// Something went wrong; [LinkingController.error] says what.
  failed,
}

/// A new phone asking to be linked to an account: it makes its keys, asks the
/// server, shows a QR code and a short code for a signed-in phone to approve,
/// and waits for the answer (docs/MULTI_DEVICE.md).
class LinkingController extends ChangeNotifier {
  final LinkRequestApi api;

  /// The request body: this phone's name and public keys.
  final Future<Map<String, dynamic>> Function() buildRequest;

  /// The server this phone is on, as in [serverIdFor].
  final String serverId;

  /// Called once with the login when the request is approved. True if the phone
  /// is now signed in.
  final Future<bool> Function(LinkApproval approval) onApproved;

  /// How often to ask whether it was approved.
  final Duration pollEvery;

  /// Waits; a test replaces it.
  final Future<void> Function(Duration) wait;
  final DateTime Function() now;

  LinkingStage stage = LinkingStage.idle;
  String? error;
  String? qrText;
  String? shortCode;
  DateTime? expiresAt;

  int _run = 0;

  LinkingController({
    required this.api,
    required this.buildRequest,
    required this.serverId,
    required this.onApproved,
    this.pollEvery = const Duration(seconds: 2),
    this.wait = _delay,
    this.now = DateTime.now,
  });

  static Future<void> _delay(Duration d) => Future<void>.delayed(d);

  void _set(LinkingStage next, {String? message}) {
    stage = next;
    error = message;
    notifyListeners();
  }

  /// Starts, or starts again with a new request after one ran out.
  Future<void> start() async {
    final run = ++_run;
    qrText = null;
    shortCode = null;
    _set(LinkingStage.starting);

    final LinkCreated created;
    try {
      final body = await buildRequest();
      shortCode = shortCodeFor(base64Decode(body['identity_key'] as String));
      created = await api.create(body);
    } on LinkingUnavailable {
      if (run == _run) _set(LinkingStage.unavailable);
      return;
    } catch (e) {
      if (run == _run) {
        _set(
          LinkingStage.failed,
          message: ApiService.errorMessage(
            e,
            fallback: 'Couldn\'t start linking. Check your connection.',
          ),
        );
      }
      return;
    }
    if (run != _run) return;

    expiresAt = created.expiresAt;
    qrText = linkQrFor(server: serverId, linkId: created.id);
    _set(LinkingStage.waiting);
    await _waitForApproval(run, created);
  }

  Future<void> _waitForApproval(int run, LinkCreated created) async {
    while (run == _run && now().isBefore(created.expiresAt)) {
      await wait(pollEvery);
      if (run != _run) return;

      final LinkPoll poll;
      try {
        poll = await api.poll(created.id, created.secret);
      } catch (_) {
        continue; // a bad moment for the network: keep trying until it runs out
      }
      if (run != _run) return;

      switch (poll.status) {
        case LinkPollStatus.pending:
          continue;
        case LinkPollStatus.approved:
          await _finish(run, poll.approval!);
          return;
        case LinkPollStatus.over:
        case LinkPollStatus.unknown:
          _set(LinkingStage.expired);
          return;
      }
    }
    if (run == _run) _set(LinkingStage.expired);
  }

  Future<void> _finish(int run, LinkApproval approval) async {
    bool signedIn;
    try {
      signedIn = await onApproved(approval);
    } catch (_) {
      signedIn = false;
    }
    if (run != _run) return;
    if (signedIn) {
      _set(LinkingStage.approved);
    } else {
      _set(
        LinkingStage.failed,
        message:
            'The other phone approved this one, but signing in failed. '
            'Remove this device from the other phone and try again.',
      );
    }
  }

  /// Stops waiting. The request is left to run out on the server.
  void cancel() {
    _run++;
    if (stage == LinkingStage.waiting || stage == LinkingStage.starting) {
      stage = LinkingStage.idle;
      notifyListeners();
    }
  }

  @override
  void dispose() {
    _run++;
    super.dispose();
  }
}
