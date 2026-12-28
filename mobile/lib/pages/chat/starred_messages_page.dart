import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:provider/provider.dart';
import 'package:mobile/l10n/l10n.dart';
import 'package:mobile/widgets/ui/surfaces.dart';

import '../../controllers/auth_state.dart';
import '../../controllers/chat/group_details_controller.dart';
import '../../controllers/chat/inbox_controller.dart';
import '../../models/inbox_item.dart';
import '../../services/starred_messages.dart';
import '../../themes/app_themes.dart';
import '../../widgets/ui/components.dart';
import 'chat_page.dart';

/// The messages you starred, newest star first: in one chat, or in all of
/// them. Tapping one opens the chat at that message.
class StarredMessagesPage extends StatefulWidget {
  /// Only this chat's messages, or all of them when null.
  final String? chatId;

  const StarredMessagesPage({super.key, this.chatId});

  @override
  State<StarredMessagesPage> createState() => _StarredMessagesPageState();
}

class _StarredMessagesPageState extends State<StarredMessagesPage> {
  late Future<List<StarredEntry>> _entries;

  @override
  void initState() {
    super.initState();
    _entries = StarredMessages.instance.entries(chatId: widget.chatId);
    StarredMessages.instance.addListener(_reload);
  }

  @override
  void dispose() {
    StarredMessages.instance.removeListener(_reload);
    super.dispose();
  }

  void _reload() {
    if (!mounted) return;
    setState(() {
      _entries = StarredMessages.instance.entries(chatId: widget.chatId);
    });
  }

  InboxItem? _chatOf(InboxController inbox, String chatId) => inbox.inbox
      .where((c) => c.id.toLowerCase() == chatId.toLowerCase())
      .firstOrNull;

  @override
  Widget build(BuildContext context) {
    final inbox = context.watch<InboxController>();
    return Scaffold(
      appBar: ElephantAppBar(title: Text(context.l10n.starredTitle)),
      body: FutureBuilder<List<StarredEntry>>(
        future: _entries,
        builder: (context, snapshot) {
          if (snapshot.connectionState != ConnectionState.done) {
            return const Center(child: CircularProgressIndicator());
          }
          // A starred message whose chat is gone has nowhere to open.
          final entries = [
            for (final e in snapshot.data ?? const <StarredEntry>[])
              if (_chatOf(inbox, e.chatId) != null &&
                  !e.message.isDeleted &&
                  !e.message.isAction)
                e,
          ];
          if (entries.isEmpty) {
            return EmptyState(
              icon: Icons.star_outline_rounded,
              illustration: 'assets/illustrations/no_starred.svg',
              title: context.l10n.starredEmptyTitle,
              message: context.l10n.starredEmptyMessage,
            );
          }
          return ListView.separated(
            itemCount: entries.length,
            separatorBuilder: (_, _) => const Divider(height: 1),
            itemBuilder: (context, index) {
              final entry = entries[index];
              final chat = _chatOf(inbox, entry.chatId)!;
              final chatName = chat.title.isEmpty
                  ? (chat.username ?? context.l10n.starredUnnamedChat)
                  : chat.title;
              final mine = entry.message.isFrom(
                context.read<AuthState>().currentUser?.id,
              );
              final sender = mine
                  ? context.l10n.starredYou
                  : chat.isGroup
                  ? context.read<GroupDetailsController>().nameFor(
                      entry.message.senderId,
                    )
                  : chatName;
              final from = widget.chatId == null && chat.isGroup
                  ? context.l10n.starredSenderInChat(sender, chatName)
                  : sender;
              return ListTile(
                title: Text(
                  entry.message.summary,
                  maxLines: 3,
                  overflow: TextOverflow.ellipsis,
                ),
                subtitle: Text(
                  '$from · ${DateFormat.yMMMd().add_jm().format(entry.message.createdAt)}',
                ),
                trailing: IconButton(
                  tooltip: context.l10n.starredRemove,
                  icon: Icon(Icons.star_rounded, color: context.colors.primary),
                  onPressed: () => StarredMessages.instance.setStarred(
                    entry.chatId,
                    entry.message.id,
                    false,
                  ),
                ),
                onTap: () => Navigator.push(
                  context,
                  MaterialPageRoute(
                    builder: (_) => ChatPage(
                      chatUserId: chat.id,
                      displayName: chatName,
                      username: chat.username,
                      isGroup: chat.isGroup,
                      initialMessageId: entry.message.id,
                    ),
                  ),
                ),
              );
            },
          );
        },
      ),
    );
  }
}
