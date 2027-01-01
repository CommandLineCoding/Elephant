import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile/controllers/auth_state.dart';
import 'package:mobile/services/api_services.dart';
import 'package:mobile/services/auth_service.dart';
import 'package:mobile/services/db_services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'fake_db.dart';

/// Answers the profile request as whoever `user` says, and anything else with
/// an empty success.
class _Server implements HttpClientAdapter {
  String user = 'bob';

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async => ResponseBody.fromString(
    jsonEncode({
      'success': true,
      'data': options.path.endsWith('/users/me')
          ? {'id': user, 'username': '$user.1234', 'display_name': user}
          : <String, dynamic>{},
    }),
    200,
    headers: {
      'content-type': ['application/json'],
    },
  );

  @override
  void close({bool force = false}) {}
}

/// Records whether anything was erased.
class _Db extends FakeDb {
  int erased = 0;

  @override
  Future<int> delete(String table, {String? where, List<Object?>? whereArgs}) {
    if (table == 'messages' && where == null) erased++;
    return super.delete(table, where: where, whereArgs: whereArgs);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const storage = FlutterSecureStorage();
  late _Db db;
  late Uri opened;
  late AuthState auth;
  late List<String?> asked;

  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    SharedPreferences.setMockInitialValues({});
    await AuthService().logout();
    db = _Db();
    DatabaseHelper.useForTests(db);
    ApiService().adapterForTests = _Server();
    asked = [];
    auth = AuthState(
      openBrowser: (url) async {
        opened = url;
        return true;
      },
    );
  });

  tearDown(() => DatabaseHelper.useForTests(null));

  Uri link({String? state}) => Uri(
    scheme: 'elephant',
    host: 'oauth-callback',
    queryParameters: {
      'access_token': 'a',
      'refresh_token': 'r',
      'app_state': ?state,
    },
  );

  Future<String> start() async {
    await auth.handleOAuthLogin('github');
    return opened.queryParameters['app_state']!;
  }

  Future<void> expectSignedOut() async {
    expect(auth.token, isNull);
    expect(await storage.read(key: 'access_token'), isNull);
    expect(db.erased, 0);
  }

  test('a link nobody asked for is ignored', () async {
    await storage.write(key: 'last_user_id', value: 'alice');
    expect(await auth.handleOAuthCallback(link(state: 'made-up')), isFalse);
    expect(await auth.handleOAuthCallback(link()), isFalse);
    expect(auth.errorMessage, isNull);
    await expectSignedOut();
  });

  test('each sign-in sends its own value', () async {
    final first = await start();
    expect(first.length, greaterThanOrEqualTo(32));
    expect(await start(), isNot(first));
  });

  test('a link with the wrong value is ignored, the right one works', () async {
    final state = await start();
    expect(await auth.handleOAuthCallback(link(state: 'wrong')), isFalse);
    await expectSignedOut();
    expect(await auth.handleOAuthCallback(link(state: state)), isTrue);
    expect(auth.currentUser?.id, 'bob');
    expect(await storage.read(key: 'access_token'), 'a');
  });

  test(
    'a link is ignored when signed in, even before that is loaded',
    () async {
      final state = await start();
      await storage.write(key: 'access_token', value: 'mine');
      expect(await auth.handleOAuthCallback(link(state: state)), isFalse);
      expect(await storage.read(key: 'access_token'), 'mine');
      expect(db.erased, 0);
    },
  );

  test('a value works only once, and not after ten minutes', () async {
    final state = await start();
    expect(await auth.handleOAuthCallback(link(state: state)), isTrue);
    auth.logoutSilently();
    await AuthService().logout();
    expect(await auth.handleOAuthCallback(link(state: state)), isFalse);

    final old = DateTime.now().subtract(const Duration(minutes: 11));
    await storage.write(
      key: 'oauth_pending',
      value: 'aged ${old.millisecondsSinceEpoch}',
    );
    expect(await auth.handleOAuthCallback(link(state: 'aged')), isFalse);
  });

  test('a server that sends no value back is named', () async {
    await start();
    expect(await auth.handleOAuthCallback(link()), isFalse);
    expect(auth.errorMessage, contains('server has to be updated'));
    await expectSignedOut();
  });

  test('another account asks first, and no leaves everything', () async {
    await storage.write(key: 'last_user_id', value: 'alice');
    auth.confirmReplace = (name) async {
      asked.add(name);
      return false;
    };
    final state = await start();
    expect(await auth.handleOAuthCallback(link(state: state)), isFalse);
    expect(asked, ['bob.1234']);
    expect(await storage.read(key: 'last_user_id'), 'alice');
    await expectSignedOut();
  });

  test('with nobody to ask, nothing is erased', () async {
    await storage.write(key: 'last_user_id', value: 'alice');
    final state = await start();
    expect(await auth.handleOAuthCallback(link(state: state)), isFalse);
    await expectSignedOut();
  });

  test('yes erases and signs in', () async {
    await storage.write(key: 'last_user_id', value: 'alice');
    auth.confirmReplace = (_) async => true;
    final state = await start();
    expect(await auth.handleOAuthCallback(link(state: state)), isTrue);
    expect(db.erased, greaterThan(0));
    expect(await storage.read(key: 'last_user_id'), 'bob');
  });

  test('the same account is not asked', () async {
    await storage.write(key: 'last_user_id', value: 'bob');
    auth.confirmReplace = (name) async {
      asked.add(name);
      return false;
    };
    final state = await start();
    expect(await auth.handleOAuthCallback(link(state: state)), isTrue);
    expect(asked, isEmpty);
    expect(db.erased, 0);
  });
}
