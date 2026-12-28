import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:mobile/l10n/l10n.dart';
import 'package:mobile/widgets/ui/surfaces.dart';

import '../../controllers/chat/inbox_controller.dart';
import '../../core/shared_contact.dart';
import '../../widgets/ui/avatar.dart';
import '../../widgets/ui/components.dart';

/// Picks one of the people you chat with to share. Pops with a
/// [SharedContact].
class ContactPickerPage extends StatefulWidget {
  /// Left out of the list: the chat the contact is being shared into.
  final String? exceptId;

  const ContactPickerPage({super.key, this.exceptId});

  @override
  State<ContactPickerPage> createState() => _ContactPickerPageState();
}

class _ContactPickerPageState extends State<ContactPickerPage> {
  final _search = TextEditingController();

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final query = _search.text.trim().toLowerCase();
    final people = [
      for (final chat in context.watch<InboxController>().inbox)
        if (!chat.isGroup &&
            chat.username != null &&
            chat.id.toLowerCase() != widget.exceptId?.toLowerCase() &&
            (query.isEmpty ||
                chat.title.toLowerCase().contains(query) ||
                chat.username!.toLowerCase().contains(query)))
          chat,
    ];

    return Scaffold(
      appBar: ElephantAppBar(title: Text(context.l10n.contactPickerTitle)),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.all(12),
            child: SearchField(
              controller: _search,
              hint: context.l10n.contactPickerSearchHint,
              onChanged: (_) => setState(() {}),
            ),
          ),
          Expanded(
            child: people.isEmpty
                ? EmptyState(
                    icon: Icons.person_search_rounded,
                    title: context.l10n.contactPickerEmptyTitle,
                    message: context.l10n.contactPickerEmptyMessage,
                  )
                : ListView.builder(
                    itemCount: people.length,
                    itemBuilder: (context, index) {
                      final chat = people[index];
                      final name = chat.title.isEmpty
                          ? chat.username!
                          : chat.title;
                      return ListTile(
                        leading: ElephantAvatar(
                          name: name,
                          seed: chat.id,
                          size: 44,
                        ),
                        title: Text(name),
                        subtitle: Text('@${chat.username}'),
                        onTap: () => Navigator.pop(
                          context,
                          SharedContact(
                            id: chat.id,
                            name: name,
                            username: chat.username!,
                          ),
                        ),
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }
}
