import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:intl/intl.dart';
import 'package:share_plus/share_plus.dart';

import '../core/mention.dart';
import '../core/message_envelope.dart';
import '../core/message_payload.dart';
import '../core/message_summary.dart';
import 'api_services.dart';
import 'backup.dart';
import 'db_services.dart';

/// The tables an export reads: the chats on this phone and the names that go
/// with them. Unlike a backup it is for reading, not for putting back, so it
/// has every message, sent or not, and the group members' names.
const exportTables = [
  'messages',
  'inbox',
  'call_log',
  'contact_nicknames',
  'group_members',
];

/// Where the chats are read from. The app uses its database; tests use memory.
abstract class ExportStore {
  Future<BackupTables> dump();
}

class DatabaseExportStore implements ExportStore {
  const DatabaseExportStore();

  @override
  Future<BackupTables> dump() async {
    final db = await DatabaseHelper.instance.database;
    return {for (final table in exportTables) table: await db.query(table)};
  }
}

/// What the server keeps about the person (GET /api/users/me/export). A
/// class so a test can stand in for the server.
abstract class AccountExportApi {
  Future<Map<String, dynamic>> load();
}

class ServerAccountExportApi implements AccountExportApi {
  const ServerAccountExportApi();

  /// The most the server sends in one page, so a big account takes the
  /// fewest requests.
  static const pageSize = 2000;

  @override
  Future<Map<String, dynamic>> load() {
    final api = ApiService();
    return loadAccountExport(
      first: () async => ApiService.dataMap(
        (await api.getAccountExport(limit: pageSize)).data,
      ),
      page: (after) async => ApiService.dataMap(
        (await api.getAccountExportMessages(after, limit: pageSize)).data,
      ),
    );
  }
}

/// The export with every message in it. The server sends the first page of
/// messages with the export and a `messages_next` cursor for the rest
/// (GET /api/users/me/export/messages); this follows it until it is null, so
/// the saved file is whole and says so (`messages_truncated` false).
///
/// Pages are rate limited, so a `429` waits for `Retry-After` (2 seconds if
/// the server doesn't say) and asks again, up to [retries] times in a row. A
/// cursor that comes back twice is an error rather than a loop.
Future<Map<String, dynamic>> loadAccountExport({
  required Future<Map<String, dynamic>> Function() first,
  required Future<Map<String, dynamic>> Function(String after) page,
  Future<void> Function(Duration) wait = Future<void>.delayed,
  int retries = 5,
}) async {
  final export = await first();
  final messages = [...?(export['messages'] as List?)];
  var next = export['messages_next'] as String?;
  final seen = <String>{};
  var tries = 0;
  while (next != null) {
    if (!seen.add(next)) {
      throw StateError('The server sent the same messages_next twice.');
    }
    final Map<String, dynamic> body;
    try {
      body = await page(next);
    } on DioException catch (e) {
      if (e.response?.statusCode != 429 || tries >= retries) rethrow;
      tries++;
      seen.remove(next);
      await wait(retryAfter(e.response?.headers.value('retry-after')));
      continue;
    }
    tries = 0;
    messages.addAll((body['messages'] as List?) ?? const []);
    next = body['messages_next'] as String?;
  }
  export['messages'] = messages;
  export['messages_next'] = null;
  export['messages_truncated'] = false;
  return export;
}

/// How long a `Retry-After` header asks to wait, in whole seconds. Anything
/// else (missing, a date, nonsense) waits 2 seconds, the server's page rate.
Duration retryAfter(String? header) {
  final seconds = int.tryParse(header?.trim() ?? '');
  if (seconds == null || seconds < 0) return const Duration(seconds: 2);
  return Duration(seconds: seconds > 60 ? 60 : seconds);
}

/// What to tell the person when the account data couldn't be fetched, so
/// they know whether to wait a minute, wait for a connection or give up.
String accountExportProblem(Object error) {
  const lead = 'Exported your chats, but not your account data.';
  if (error is DioException) {
    final status = error.response?.statusCode;
    if (status == 429) {
      return '$lead The server allows a few exports at a time. Try again in a '
          'minute.';
    }
    if ((status == 404 || status == 405) && error.response?.data is! Map) {
      return "$lead This server can't export account data yet.";
    }
    switch (error.type) {
      case DioExceptionType.connectionTimeout:
      case DioExceptionType.receiveTimeout:
      case DioExceptionType.sendTimeout:
        return '$lead The server took too long to answer. Try again later.';
      case DioExceptionType.connectionError:
        return "$lead Can't reach the server. Try again when you're online.";
      default:
        break;
    }
  }
  return '$lead Something went wrong on the server. Try again later.';
}

/// One file of an export.
class ExportFile {
  final String name;
  final String mimeType;
  final String text;

  const ExportFile(this.name, this.mimeType, this.text);

  Uint8List get bytes => utf8.encode(text);
}

/// Hands the files to another app: the system share sheet.
abstract class ExportSharer {
  Future<void> share(List<ExportFile> files);
}

class SystemExportSharer implements ExportSharer {
  const SystemExportSharer();

  @override
  Future<void> share(List<ExportFile> files) async {
    await SharePlus.instance.share(
      ShareParams(
        subject: 'My Elephant data',
        files: [
          for (final f in files)
            XFile.fromData(f.bytes, mimeType: f.mimeType, name: f.name),
        ],
        fileNameOverrides: [for (final f in files) f.name],
      ),
    );
  }
}

/// The chats on this phone, ready to save: a page to read and a JSON file for
/// programs. The format is in docs/EXPORT.md.
class ChatExport {
  final ExportFile html;
  final ExportFile json;
  final int messages;
  final int chats;

  const ChatExport({
    required this.html,
    required this.json,
    required this.messages,
    required this.chats,
  });
}

/// One message as the export shows it.
class _Line {
  final Map<String, Object?> row;
  final String text;
  final MessagePayload? payload;

  _Line(this.row, this.text, this.payload);

  bool get isAction => payload?.isAction ?? false;
}

/// Makes exports of the chats on this phone.
class DataExporter {
  DataExporter({ExportStore? store})
    : _store = store ?? const DatabaseExportStore();

  final ExportStore _store;

  static const app = 'elephant';
  static const format = 1;

  /// The chats of [userId], as an HTML page and a JSON file named for [now].
  Future<ChatExport> create({
    required String userId,
    required String userName,
    DateTime? now,
  }) async {
    return buildChatExport(
      await _store.dump(),
      userId: userId,
      userName: userName,
      now: now ?? DateTime.now(),
    );
  }
}

/// [DataExporter.create] for [tables] already read.
ChatExport buildChatExport(
  BackupTables tables, {
  required String userId,
  required String userName,
  required DateTime now,
}) {
  final me = userId.toLowerCase();
  final inbox = {
    for (final row in tables['inbox'] ?? const <Map<String, Object?>>[])
      '${row['id']}'.toLowerCase(): row,
  };
  final nicknames = {
    for (final row
        in tables['contact_nicknames'] ?? const <Map<String, Object?>>[])
      '${row['user_id']}'.toLowerCase(): '${row['nickname']}',
  };
  final members = <String, Map<String, String>>{};
  for (final row in tables['group_members'] ?? const <Map<String, Object?>>[]) {
    final name = row['display_name'];
    if (name is String && name.isNotEmpty) {
      members.putIfAbsent(
        '${row['group_id']}'.toLowerCase(),
        () => {},
      )['${row['user_id']}'.toLowerCase()] = name;
    }
  }

  final byChat = <String, List<_Line>>{};
  for (final row in tables['messages'] ?? const <Map<String, Object?>>[]) {
    final (text, payload) = _readable('${row['content'] ?? ''}');
    byChat
        .putIfAbsent('${row['chat_id']}'.toLowerCase(), () => [])
        .add(_Line(row, text, payload));
  }
  final callsByChat = <String, List<Map<String, Object?>>>{};
  for (final row in tables['call_log'] ?? const <Map<String, Object?>>[]) {
    callsByChat
        .putIfAbsent('${row['chat_id']}'.toLowerCase(), () => [])
        .add(row);
  }

  // Every chat with something in it, the most recent first, as in the list.
  final ids = {...inbox.keys, ...byChat.keys, ...callsByChat.keys}.toList();
  int latest(String id) => [
    _int(inbox[id]?['timestamp']) ?? 0,
    for (final l in byChat[id] ?? const <_Line>[])
      _int(l.row['created_at']) ?? 0,
    for (final c in callsByChat[id] ?? const []) _int(c['started_at']) ?? 0,
  ].fold(0, (a, b) => a > b ? a : b);
  ids.sort((a, b) => latest(b).compareTo(latest(a)));
  for (final lines in byChat.values) {
    lines.sort(
      (a, b) => (_int(a.row['created_at']) ?? 0).compareTo(
        _int(b.row['created_at']) ?? 0,
      ),
    );
  }

  String titleOf(String id) {
    final title = inbox[id]?['title'];
    if (nicknames[id] case final nick?) return nick;
    if (title is String && title.isNotEmpty) return title;
    return id;
  }

  bool isGroup(String id) => _int(inbox[id]?['is_group']) == 1;

  String senderName(String chat, String sender) {
    if (sender == me) return 'You';
    if (nicknames[sender] case final nick?) return nick;
    if (members[chat]?[sender] case final name?) return name;
    if (!isGroup(chat) && sender == chat) return titleOf(chat);
    return sender;
  }

  var messageCount = 0;
  final chats = <Map<String, Object?>>[];
  for (final id in ids) {
    final lines = byChat[id] ?? const <_Line>[];
    messageCount += lines.where((l) => !l.isAction).length;
    chats.add({
      'id': id,
      'title': titleOf(id),
      'username': inbox[id]?['username'],
      'is_group': isGroup(id),
      'messages': [
        for (final l in lines)
          {
            'id': l.row['id'],
            'sender_id': '${l.row['sender_id']}'.toLowerCase(),
            'sender_name': senderName(
              id,
              '${l.row['sender_id']}'.toLowerCase(),
            ),
            'text': l.text,
            'kind': l.payload?.kind,
            'data': l.payload?.data,
            'created_at': _iso(l.row['created_at']),
            'edited_at': _iso(l.row['edited_at']),
            'deleted_at': _iso(l.row['deleted_at']),
            'delivered_at': _iso(l.row['delivered_at']),
            'expires_at': _iso(l.row['expires_at']),
            'is_read': _int(l.row['is_read']) == 1,
            'reply_to_id': l.row['reply_to_id'],
            'sent': l.row['sync_status'] == 'synced',
          },
      ],
      'calls': [
        for (final c in callsByChat[id] ?? const <Map<String, Object?>>[])
          {
            'id': c['id'],
            'outgoing': _int(c['outgoing']) == 1,
            'outcome': c['outcome'],
            'started_at': _iso(c['started_at']),
            'duration_seconds': _int(c['duration_seconds']) ?? 0,
          },
      ],
    });
  }

  final stamp = _fileDate(now);
  final document = {
    'app': DataExporter.app,
    'format': DataExporter.format,
    'user_id': me,
    'exported_at': now.toUtc().toIso8601String(),
    'chats': chats,
  };
  return ChatExport(
    json: ExportFile(
      'elephant-chats-$stamp.json',
      'application/json',
      const JsonEncoder.withIndent('  ').convert(document),
    ),
    html: ExportFile(
      'elephant-chats-$stamp.html',
      'text/html',
      _html(chats, me: me, userName: userName, now: now),
    ),
    messages: messageCount,
    chats: chats.length,
  );
}

/// The readable text of stored message [content], and its payload if it has
/// one. Mentions become plain `@Name`.
(String, MessagePayload?) _readable(String content) {
  final envelope = MessageEnvelope.tryParse(content);
  if (envelope != null && !envelope.isPlaintext) {
    return ('${MessageEnvelope.lockedPrefix}Encrypted message', null);
  }
  final parts = MessagePayload.split(envelope?.body ?? content);
  return (plainMentions(parts.text), parts.payload);
}

int? _int(Object? v) => v is int ? v : (v is num ? v.toInt() : null);

String? _iso(Object? millis) {
  final ms = _int(millis);
  return ms == null
      ? null
      : DateTime.fromMillisecondsSinceEpoch(ms, isUtc: true).toIso8601String();
}

/// ["elephant-account-2026-11-25.json"]: what the server keeps, as it sent it.
String accountExportFileName(DateTime when) =>
    'elephant-account-${_fileDate(when)}.json';

String _fileDate(DateTime when) {
  String two(int n) => n.toString().padLeft(2, '0');
  return '${when.year}-${two(when.month)}-${two(when.day)}';
}

const _escape = HtmlEscape(HtmlEscapeMode.element);

String _when(String? iso) {
  final at = iso == null ? null : DateTime.tryParse(iso)?.toLocal();
  return at == null ? '' : DateFormat.yMMMd().add_jm().format(at);
}

String _duration(int seconds) =>
    '${seconds ~/ 60}:${(seconds % 60).toString().padLeft(2, '0')}';

/// A page that opens in any browser, with nothing loaded from elsewhere.
String _html(
  List<Map<String, Object?>> chats, {
  required String me,
  required String userName,
  required DateTime now,
}) {
  final out = StringBuffer()
    ..writeln('<!DOCTYPE html>')
    ..writeln('<html lang="en">')
    ..writeln('<head>')
    ..writeln('<meta charset="utf-8">')
    ..writeln(
      '<meta name="viewport" content="width=device-width, initial-scale=1">',
    )
    ..writeln('<title>Elephant chats</title>')
    ..writeln('<style>$_css</style>')
    ..writeln('</head>')
    ..writeln('<body>')
    ..writeln('<h1>Elephant chats</h1>')
    ..writeln(
      '<p class="meta">${_escape.convert(userName)}, exported '
      '${_escape.convert(DateFormat.yMMMd().add_jm().format(now))}</p>',
    );

  if (chats.isEmpty) out.writeln('<p>No chats on this phone.</p>');
  out.writeln('<ul class="index">');
  for (final (i, chat) in chats.indexed) {
    out.writeln(
      '<li><a href="#chat-$i">${_escape.convert('${chat['title']}')}</a></li>',
    );
  }
  out.writeln('</ul>');

  for (final (i, chat) in chats.indexed) {
    out
      ..writeln('<section id="chat-$i">')
      ..writeln('<h2>${_escape.convert('${chat['title']}')}</h2>');

    final entries = <(String, String)>[];
    for (final m in chat['messages'] as List<Map<String, Object?>>) {
      final kind = m['kind'] as String?;
      // Reactions, votes and pins change a message; they aren't one.
      if (kind != null && MessagePayload.actionKinds.contains(kind)) continue;
      final at = m['created_at'] as String?;
      final mine = m['sender_id'] == me;
      final text = m['deleted_at'] != null
          ? '<em>This message was deleted</em>'
          : _escape.convert(
              summarizeMessage(
                m['text'] as String,
                kind == null
                    ? null
                    : MessagePayload(kind, m['data'] as Map<String, dynamic>),
              ),
            );
      final edited = m['edited_at'] != null ? ' · edited' : '';
      entries.add((
        at ?? '',
        '<div class="msg${mine ? ' me' : ''}">'
            '<div class="who">${_escape.convert('${m['sender_name']}')}</div>'
            '<div class="text">$text</div>'
            '<div class="when">${_escape.convert(_when(at))}$edited</div>'
            '</div>',
      ));
    }
    for (final c in chat['calls'] as List<Map<String, Object?>>) {
      final at = c['started_at'] as String?;
      final way = c['outgoing'] == true ? 'Outgoing call' : 'Incoming call';
      final seconds = c['duration_seconds'] as int;
      final how = seconds > 0
          ? _duration(seconds)
          : _escape.convert('${c['outcome']}');
      entries.add((
        at ?? '',
        '<div class="call">$way, $how · ${_escape.convert(_when(at))}</div>',
      ));
    }
    entries.sort((a, b) => a.$1.compareTo(b.$1));
    for (final (_, html) in entries) {
      out.writeln(html);
    }
    out.writeln('</section>');
  }
  out
    ..writeln('</body>')
    ..writeln('</html>');
  return out.toString();
}

const _css =
    'body{font-family:system-ui,sans-serif;max-width:46rem;margin:0 auto;'
    'padding:1rem;line-height:1.4}'
    '.meta,.when,.call{color:#666;font-size:.85rem}'
    'section{border-top:1px solid #ccc;margin-top:2rem}'
    '.msg{margin:.6rem 0;padding:.4rem .6rem;border-radius:.5rem;'
    'background:#f1f1f1;max-width:85%}'
    '.msg.me{margin-left:auto;background:#dcefe2}'
    '.who{font-weight:600;font-size:.85rem}'
    '.text{white-space:pre-wrap;overflow-wrap:anywhere}'
    '.call{text-align:center;margin:.6rem 0}';
