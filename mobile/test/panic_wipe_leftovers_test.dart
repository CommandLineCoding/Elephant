import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile/controllers/auth_state.dart';
import 'package:mobile/services/auth_service.dart';
import 'package:mobile/services/db_services.dart';
import 'package:mobile/services/panic_wipe.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_sqlcipher/sqflite.dart';

import 'chat_harness.dart';

/// A database that only remembers which tables still have rows. Every table
/// the app creates starts with some.
class TableLedger implements Database {
  final Set<String> withRows = {};

  /// What happened, in order: a delete from a table, or a statement run.
  final List<String> log = [];

  @override
  Future<void> execute(String sql, [List<Object?>? arguments]) async {
    log.add('execute $sql');
    final created = RegExp(r'CREATE TABLE (\w+)').firstMatch(sql);
    if (created != null) withRows.add(created[1]!);
  }

  @override
  Future<int> delete(
    String table, {
    String? where,
    List<Object?>? whereArgs,
  }) async {
    log.add('delete $table');
    if (where == null) withRows.remove(table);
    return 0;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(mockPlatformChannels);

  test('a wipe leaves only how the phone is set up', () async {
    // Every setting the app saves, with one group for the keys made per group.
    SharedPreferences.setMockInitialValues({
      'app_theme': 1,
      // Which device this was and who else has which, from linking devices.
      'device_number': 2,
      'device_directory': '{"u1":[1,2]}',
      'reduce_motion': 'on',
      'message_text_size': 'large',
      'chat_wallpaper': 'dots',
      'chat_wallpapers': '{"c1":"waves"}',
      'link_previews': false,
      'unarchive_on_message': true,
      'app_lock': true,
      'app_lock_after_seconds': 60,
      'screen_security': true,
      'incognito_keyboard': true,
      'asked_bluetooth_connect': true,
      'push_enabled': true,
      'push_enabled_at': 1,
      'push_show_names': false,
      'push_endpoint': 'https://push.example/up/abc',
      'push_last_notified': '{"c1":1}',
      'push_missed_calls_notified': <String>['call1'],
      'panic_wipe': true,
      'panic_wipe_ask_first': true,
      'panic_wipe_other_devices': false,
      'read_receipts': false,
      'status_muted': <String>['u2'],
      'signal_next_prekey_id': 101,
      'group_key_recipients:g1': <String>['u2', 'u3'],
    });
    FlutterSecureStorage.setMockInitialValues({
      'access_token': 'a',
      'refresh_token': 'r',
      'cached_user_profile': '{}',
      'last_user_id': 'me',
      'custom_host': 'chat.example',
      'custom_port': '443',
      'custom_use_tls': 'true',
      'db_encryption_key': 'k',
    });

    final db = TableLedger();
    await DatabaseHelper.instance.createTablesForTests(db);
    DatabaseHelper.useForTests(db);
    addTearDown(() => DatabaseHelper.useForTests(null));
    expect(db.withRows, contains('signal_sender_keys'));
    final tables = db.withRows.length;

    final cache = await Directory.systemTemp.createTemp('cache');
    addTearDown(() => cache.delete(recursive: true));
    cacheFolder = () async => cache;
    addTearDown(() => cacheFolder = getTemporaryDirectory);
    // Where the share sheet gets an export: a copy in a folder of its own,
    // and the one handed to the other app.
    await File('${cache.path}/3f2a/chats.html').create(recursive: true);
    await File('${cache.path}/share_plus/chats.json').create(recursive: true);

    await AuthState().eraseThisDevice();

    expect(db.withRows, isEmpty, reason: 'of $tables tables');
    expect(cache.listSync(), isEmpty);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getKeys(), {
      'app_theme',
      'reduce_motion',
      'message_text_size',
      'chat_wallpaper',
      'link_previews',
      'unarchive_on_message',
      'app_lock',
      'app_lock_after_seconds',
      'screen_security',
      'incognito_keyboard',
      'asked_bluetooth_connect',
      'push_enabled',
      'push_enabled_at',
      'push_show_names',
      // Signing out takes this phone off the server's push list with it,
      // then forgets it.
      'push_endpoint',
      'panic_wipe',
      'panic_wipe_ask_first',
      'panic_wipe_other_devices',
    });

    // Signing out, which follows, drops the sign-in.
    await AuthService().logout();
    expect((await const FlutterSecureStorage().readAll()).keys.toSet(), {
      'custom_host',
      'custom_port',
      'custom_use_tls',
      // Opens the database, which is empty now.
      'db_encryption_key',
    });
  });

  test('a wipe rewrites the database file after the deletes', () async {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    final db = TableLedger();
    await DatabaseHelper.instance.createTablesForTests(db);
    DatabaseHelper.useForTests(db);
    addTearDown(() => DatabaseHelper.useForTests(null));
    final cache = await Directory.systemTemp.createTemp('cache');
    addTearDown(() => cache.delete(recursive: true));
    cacheFolder = () async => cache;
    addTearDown(() => cacheFolder = getTemporaryDirectory);
    db.log.clear();

    await AuthState().eraseThisDevice();

    // Deleted rows stay in the file's free pages until it is rewritten, so
    // the rewrite must come after the last delete.
    final rewrite = db.log.indexOf('execute VACUUM');
    expect(rewrite, isNonNegative, reason: 'the file is never rewritten');
    expect(
      db.log.lastIndexWhere((e) => e.startsWith('delete ')),
      lessThan(rewrite),
    );
    expect(db.log.where((e) => e == 'execute VACUUM'), hasLength(1));
  });
}
