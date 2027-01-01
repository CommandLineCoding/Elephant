import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// Folders and files under lib/ whose strings are not in lib/l10n/app_en.arb
/// yet. Each area PR moves its strings and takes its entry off this list.
const notMovedYet = [
  'lib/controllers',
  'lib/core',
  'lib/main.dart',
  'lib/pages/call',
  'lib/pages/chat/chat_details_page.dart',
  'lib/pages/chat/chat_page.dart',
  'lib/pages/home',
  'lib/pages/new chat',
  'lib/pages/settings',
  'lib/pages/status',
  'lib/services',
  'lib/widgets',
];

/// Names that read the same in every language, so they stay in the code.
const _names = {'Elephant', 'GitHub', 'Google'};

/// A string literal passed where the person reads it: the text of a Text
/// widget, a tooltip, a hint, a dialog title, a snack bar and so on.
final _userVisible = RegExp(
  r'''(?:\b(?:Text|SelectableText)\(\s*'''
  r'''|\b(?:tooltip|hintText|labelText|helperText|errorText|semanticLabel|semanticsLabel|label|title|message|confirmLabel|cancelLabel)\s*:\s*'''
  r'''|\bshowSnack\(\s*\w+\s*,\s*)'''
  r'''r?('|")((?:\\.|(?!\1).)*)\1''',
);

final _comment = RegExp(r'^[ \t]*//.*$', multiLine: true);
final _interpolation = RegExp(r'\$\{[^}]*\}|\$\w+');
final _letter = RegExp('[A-Za-z]');

/// The hard-coded strings in [source] a person would read, with their line.
/// A literal made only of interpolations, like '$count', is not one.
/// It doesn't see a literal inside a ternary, a TextSpan or a validator;
/// review catches those.
List<({int line, String text})> hardCodedStrings(String source) {
  final code = source.replaceAll(_comment, '');
  return [
    for (final match in _userVisible.allMatches(code))
      if (!_names.contains(match.group(2)) &&
          _letter.hasMatch(match.group(2)!.replaceAll(_interpolation, '')))
        (
          line: '\n'.allMatches(code.substring(0, match.start)).length + 1,
          text: match.group(2)!,
        ),
  ];
}

bool _notMovedYet(String path) =>
    notMovedYet.any((entry) => path == entry || path.startsWith('$entry/'));

/// The path with forward slashes, so the list matches on Windows too.
String _slashes(String path) => path.replaceAll(r'\', '/');

Iterable<File> _dartFiles() => Directory('lib')
    .listSync(recursive: true)
    .whereType<File>()
    .where((f) => f.path.endsWith('.dart'))
    // Generated from the ARB files by flutter gen-l10n.
    .where((f) => !_slashes(f.path).startsWith('lib/l10n/app_localizations'));

void main() {
  test('moved folders read every string from the ARB file', () {
    final found = <String>[];
    for (final file in _dartFiles().where(
      (f) => !_notMovedYet(_slashes(f.path)),
    )) {
      for (final s in hardCodedStrings(file.readAsStringSync())) {
        found.add('${_slashes(file.path)}:${s.line}  ${s.text}');
      }
    }
    expect(
      found,
      isEmpty,
      reason:
          'Move these to lib/l10n/app_en.arb and read them with '
          'context.l10n:\n${found.join('\n')}',
    );
  });

  test('every entry on the not moved list still has strings to move', () {
    for (final entry in notMovedYet) {
      final exists =
          FileSystemEntity.typeSync(entry) != FileSystemEntityType.notFound;
      expect(exists, isTrue, reason: '$entry no longer exists');
      final left = _dartFiles()
          .map((f) => (file: f, path: _slashes(f.path)))
          .where((f) => f.path == entry || f.path.startsWith('$entry/'))
          .expand((f) => hardCodedStrings(f.file.readAsStringSync()));
      expect(
        left,
        isNotEmpty,
        reason: '$entry has no hard-coded strings left, take it off the list',
      );
    }
  });

  group('hardCodedStrings', () {
    List<String> texts(String source) =>
        hardCodedStrings(source).map((s) => s.text).toList();

    test('finds strings a person reads', () {
      expect(
        texts('''
          Text('Hello'),
          const Text(
            "Two lines",
          ),
          IconButton(tooltip: 'More'),
          InputDecoration(hintText: 'Message to \$name'),
          showSnack(context, 'Sent'),
          confirmAction(context, title: 'Delete?', confirmLabel: 'Delete'),
        '''),
        [
          'Hello',
          'Two lines',
          'More',
          r'Message to $name',
          'Sent',
          'Delete?',
          'Delete',
        ],
      );
    });

    test('reports the line of each string', () {
      expect(hardCodedStrings("a;\nb;\nText('Hi')").single.line, 3);
      expect(hardCodedStrings("a;\n\n\n  // c\nText('Hi')").single.line, 5);
    });

    test('leaves out names on their own, not inside a sentence', () {
      expect(
        texts('''
          Text('Elephant'),
          _OAuthButton(label: 'GitHub'),
          Text('Sign in to Elephant'),
        '''),
        ['Sign in to Elephant'],
      );
    });

    test('leaves out variables, interpolations, keys and comments', () {
      expect(
        texts(r'''
          Text(name),
          Text('$count'),
          Text('${list.members.length}'),
          Text(context.l10n.broadcastListsTitle),
          PopupMenuItem(value: 'edit'),
          // Text('An example in a comment'),
        '''),
        isEmpty,
      );
    });
  });
}
