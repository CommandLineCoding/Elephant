import 'package:libsignal_protocol_dart/libsignal_protocol_dart.dart';
import 'package:mobile/services/group_crypto.dart';
import 'package:mobile/services/group_encryption.dart';
import 'package:mobile/services/signal_service.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:flutter_test/flutter_test.dart';

class _ReadyGroup extends Fake implements GroupEncryption {
  _ReadyGroup(this.everyoneUpdated);
  final bool everyoneUpdated;

  @override
  Future<bool> prepare(String groupId) async => everyoneUpdated;
}

/// A group whose members can all read encrypted messages, or not all of them,
/// with sender keys held in memory.
GroupEncryption testGroup({bool everyoneUpdated = true}) {
  SharedPreferences.setMockInitialValues({});
  SignalService().useGroupCrypto(GroupCrypto(InMemorySenderKeyStore()));
  return _ReadyGroup(everyoneUpdated);
}
