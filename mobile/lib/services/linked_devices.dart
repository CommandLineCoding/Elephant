import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';

import '../models/linked_device.dart';
import 'api_services.dart';

/// The server doesn't let devices be linked (its `MULTI_DEVICE` setting is off).
class LinkingUnavailable implements Exception {
  const LinkingUnavailable();

  @override
  String toString() => 'This server doesn\'t let you link devices.';
}

/// The account already has as many devices as it can.
class DeviceLimitReached implements Exception {
  const DeviceLimitReached();

  @override
  String toString() => 'Your account already has the most devices it can have.';
}

/// What a signed-in device sees of a new phone's request.
class LinkRequestView {
  final String name;

  /// The new phone's identity key. The short code is made from it.
  final Uint8List identityKey;
  final DateTime expiresAt;

  const LinkRequestView({
    required this.name,
    required this.identityKey,
    required this.expiresAt,
  });
}

/// The server calls behind the Linked devices screens, on a signed-in phone. A
/// class so a test can stand in for the server.
abstract class LinkedDevicesApi {
  Future<List<LinkedDevice>> list();
  Future<void> remove(int number);

  /// The request behind a scanned code. Throws if there is none (it ran out, or
  /// was approved already).
  Future<LinkRequestView> look(String linkId);
  Future<void> approve(String linkId);
}

/// Turns the server's refusals into the exceptions above.
Never _rethrow(Object error) {
  if (error is DioException) {
    final data = error.response?.data;
    final code = data is Map ? data['error_code'] : null;
    if (code == 'multi_device_off') throw const LinkingUnavailable();
    if (code == 'device_limit') throw const DeviceLimitReached();
  }
  throw error;
}

class ServerLinkedDevicesApi implements LinkedDevicesApi {
  const ServerLinkedDevicesApi();

  @override
  Future<List<LinkedDevice>> list() async {
    final res = await ApiService().getLinkedDevices();
    return [
      for (final entry in ApiService.dataList(res.data))
        if (LinkedDevice.fromJson(entry) case final device?) device,
    ];
  }

  @override
  Future<void> remove(int number) async {
    await ApiService().removeLinkedDevice(number);
  }

  @override
  Future<LinkRequestView> look(String linkId) async {
    try {
      final data = ApiService.dataMap(
        (await ApiService().getLink(linkId)).data,
      );
      return LinkRequestView(
        name: data['name']?.toString() ?? '',
        identityKey: base64Decode(data['identity_key'].toString()),
        expiresAt:
            DateTime.tryParse(
              data['expires_at']?.toString() ?? '',
            )?.toLocal() ??
            DateTime.now().add(const Duration(minutes: 5)),
      );
    } catch (e) {
      _rethrow(e);
    }
  }

  @override
  Future<void> approve(String linkId) async {
    try {
      await ApiService().approveLink(linkId);
    } catch (e) {
      _rethrow(e);
    }
  }
}
