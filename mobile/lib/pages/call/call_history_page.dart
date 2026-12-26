import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:mobile/controllers/call/call_controller.dart';
import 'package:mobile/controllers/chat/inbox_controller.dart';
import 'package:mobile/pages/call/call_page.dart';
import 'package:mobile/pages/call/group_call_launch.dart';
import 'package:mobile/services/calls/call_log.dart';
import 'package:mobile/themes/app_themes.dart';
import 'package:mobile/widgets/ui/components.dart';
import 'package:mobile/widgets/ui/feedback.dart';
import 'package:mobile/widgets/ui/surfaces.dart';
import 'package:provider/provider.dart';

/// Recent calls from every chat, newest first. Tap one to call back.
class CallHistoryPage extends StatefulWidget {
  /// The calls shown, most recent first. The app's is [CallLog.instance].
  final CallLog? log;

  /// Starts a call to [userId]. The app's own opens the call screen.
  final Future<String?> Function(String userId, String name)? onCall;

  /// Whether to read the calls from the database when the page opens. Tests
  /// turn it off and give a [log] to show.
  final bool loadFromDatabase;

  const CallHistoryPage({
    super.key,
    this.log,
    this.onCall,
    this.loadFromDatabase = true,
  });

  @override
  State<CallHistoryPage> createState() => _CallHistoryPageState();
}

class _CallHistoryPageState extends State<CallHistoryPage> {
  CallLog get _log => widget.log ?? CallLog.instance;
  bool _loaded = false;

  @override
  void initState() {
    super.initState();
    if (!widget.loadFromDatabase) {
      _loaded = true;
      return;
    }
    _log.loadAll().whenComplete(() {
      if (mounted) setState(() => _loaded = true);
    });
  }

  Future<void> _callBack(CallLogEntry entry, String name) async {
    final userId = entry.chatId;
    if (entry.group) {
      final error = await openGroupCall(context, userId, name);
      if (error != null && mounted) showSnack(context, error, isError: true);
      return;
    }
    final custom = widget.onCall;
    if (custom != null) {
      final error = await custom(userId, name);
      if (error != null && mounted) showSnack(context, error, isError: true);
      return;
    }
    final calls = CallController.instance;
    if (calls == null) return;
    final navigator = Navigator.of(context, rootNavigator: true);
    navigator.push(CallPage.route(calls));
    if (calls.isActive) return;
    final error = await calls.call(userId, name);
    if (error != null && mounted) showSnack(context, error, isError: true);
  }

  Future<void> _clear() async {
    final ok = await confirmAction(
      context,
      title: 'Clear call history?',
      message:
          'Removes every call from this phone, including the calls shown in '
          'each chat. Your chats stay.',
      confirmLabel: 'Clear',
      destructive: true,
    );
    if (ok && mounted) await _log.deleteAll();
  }

  @override
  Widget build(BuildContext context) {
    final names = {
      for (final item in context.watch<InboxController>().inbox)
        item.id.toLowerCase(): item.title,
    };
    return Scaffold(
      appBar: ElephantAppBar(
        title: const Text('Calls'),
        actions: [
          ListenableBuilder(
            listenable: _log,
            builder: (context, _) => PopupMenuButton<String>(
              tooltip: 'More',
              icon: const Icon(Icons.more_vert_rounded),
              onSelected: (_) => _clear(),
              itemBuilder: (_) => [
                PopupMenuItem(
                  value: 'clear',
                  enabled: _log.recent(limit: 1).isNotEmpty,
                  child: const Text('Clear call history'),
                ),
              ],
            ),
          ),
        ],
      ),
      body: ScreenBackground(
        child: ListenableBuilder(
          listenable: _log,
          builder: (context, _) {
            final calls = _log.recent();
            if (calls.isEmpty) {
              return _loaded
                  ? const EmptyState(
                      icon: Icons.call_outlined,
                      illustration: 'assets/illustrations/no_calls.svg',
                      title: 'No calls yet',
                      message:
                          'Calls you make and receive show up here. Start one from a chat.',
                    )
                  : const SizedBox.shrink();
            }
            return ListView.builder(
              padding: const EdgeInsets.only(
                top: Insets.sm,
                bottom: Insets.xxl,
              ),
              itemCount: calls.length,
              itemBuilder: (context, i) {
                final entry = calls[i];
                final name = names[entry.chatId.toLowerCase()] ?? 'Unknown';
                return _CallTile(
                  entry: entry,
                  name: name,
                  onTap: () => _callBack(entry, name),
                );
              },
            );
          },
        ),
      ),
    );
  }
}

class _CallTile extends StatelessWidget {
  final CallLogEntry entry;
  final String name;
  final VoidCallback onTap;

  const _CallTile({
    required this.entry,
    required this.name,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final missed = entry.isMissed;
    final color = missed
        ? context.colors.error
        : context.colors.onSurfaceVariant;
    final icon = missed
        ? Icons.call_missed_rounded
        : entry.outgoing
        ? Icons.call_made_rounded
        : Icons.call_received_rounded;
    final when = callTimeLabel(entry.startedAt, DateTime.now());
    final detail = entry.outcome == CallOutcome.answered
        ? '${entry.label.split(' · ').first} · ${formatCallDuration(entry.duration)}'
        : entry.label;
    return Semantics(
      button: true,
      label: '$name, $detail, $when. Call back',
      excludeSemantics: true,
      child: ListTile(
        minVerticalPadding: Insets.md,
        leading: Icon(icon, color: color),
        title: Text(
          name,
          style: context.text.bodyLarge?.copyWith(
            color: missed ? color : null,
            fontWeight: FontWeight.w600,
          ),
        ),
        subtitle: Text(detail),
        trailing: Text(
          when,
          style: context.text.bodySmall?.copyWith(
            color: context.colors.onSurfaceVariant,
          ),
        ),
        onTap: onTap,
      ),
    );
  }
}

/// When a call happened: the time today, "Yesterday", or the date.
String callTimeLabel(DateTime at, DateTime now) {
  final day = DateTime(at.year, at.month, at.day);
  final today = DateTime(now.year, now.month, now.day);
  final days = today.difference(day).inDays;
  if (days == 0) return DateFormat.jm().format(at);
  if (days == 1) return 'Yesterday';
  if (days < 7) return DateFormat.EEEE().format(at);
  return DateFormat.yMMMd().format(at);
}
