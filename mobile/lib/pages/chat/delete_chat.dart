import 'package:flutter/material.dart';
import 'package:mobile/controllers/chat/inbox_controller.dart';
import 'package:mobile/l10n/l10n.dart';
import 'package:mobile/themes/app_themes.dart';
import 'package:mobile/widgets/ui/feedback.dart';
import 'package:provider/provider.dart';

/// Asks how to delete a chat, explaining each choice, and deletes it.
/// Returns true if the chat was deleted.
///
/// Direct chats offer "Delete for me" and "Delete for everyone"; the second
/// only deletes the messages you sent. Groups offer "Clear chat for me" (you
/// stay in the group).
Future<bool> confirmAndDeleteChat(
  BuildContext context, {
  required String chatId,
  required String title,
  required bool isGroup,
}) async {
  final explanation = isGroup
      ? context.l10n.deleteChatGroupExplanation
      : context.l10n.deleteChatExplanation(title);

  final how = await showActionSheet<ChatDeletion>(
    context,
    header: Padding(
      padding: const EdgeInsets.fromLTRB(Insets.xl, 0, Insets.xl, Insets.sm),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            isGroup
                ? context.l10n.deleteChatGroupTitle(title)
                : context.l10n.deleteChatTitle(title),
            style: context.text.titleMedium,
          ),
          const SizedBox(height: Insets.xs),
          Text(explanation, style: context.text.bodySmall),
        ],
      ),
    ),
    actions: [
      SheetAction(
        icon: Icons.delete_outline_rounded,
        label: isGroup
            ? context.l10n.deleteChatClearForMe
            : context.l10n.deleteForMe,
        value: ChatDeletion.forMe,
        destructive: true,
      ),
      if (!isGroup)
        SheetAction(
          icon: Icons.delete_forever_outlined,
          label: context.l10n.deleteForEveryone,
          value: ChatDeletion.forEveryone,
          destructive: true,
        ),
    ],
  );
  if (how == null || !context.mounted) return false;

  final error = await context.read<InboxController>().deleteConversation(
    chatId,
    isGroup: isGroup,
    how: how,
  );
  if (!context.mounted) return error == null;
  showSnack(
    context,
    error ??
        (how == ChatDeletion.forEveryone
            ? context.l10n.deleteChatDoneForEveryone(title)
            : context.l10n.deleteChatDone),
    isError: error != null,
  );
  return error == null;
}

/// Asks an admin to confirm deleting a group for everyone, and deletes it.
/// Returns true if the group was deleted.
Future<bool> confirmAndDeleteGroup(
  BuildContext context, {
  required String groupId,
  required String name,
}) async {
  final confirmed = await confirmAction(
    context,
    title: context.l10n.deleteGroupTitle(name),
    message: context.l10n.deleteGroupMessage,
    confirmLabel: context.l10n.deleteGroupConfirm,
    destructive: true,
  );
  if (!confirmed || !context.mounted) return false;
  final error = await context.read<InboxController>().deleteConversation(
    groupId,
    isGroup: true,
    how: ChatDeletion.wholeGroup,
  );
  if (context.mounted) {
    showSnack(
      context,
      error ?? context.l10n.deleteGroupDone,
      isError: error != null,
    );
  }
  return error == null;
}
