import 'package:flutter/material.dart';
import 'package:mobile/services/chat_privacy.dart';
import 'package:mobile/services/privacy_settings.dart';
import 'package:mobile/themes/app_themes.dart';
import 'package:mobile/widgets/ui/feedback.dart';

/// Opens what [name] can see of you in this chat: online status, read receipts
/// and typing. Each one either follows your settings or is set for this person.
Future<void> showChatPrivacySheet(
  BuildContext context, {
  required String userId,
  required String name,
}) {
  return showSheet<void>(
    context,
    title: 'What $name sees',
    builder: (_) => _ChatPrivacyBody(userId: userId, name: name),
  );
}

class _ChatPrivacyBody extends StatelessWidget {
  final String userId;
  final String name;

  const _ChatPrivacyBody({required this.userId, required this.name});

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge([
        ChatPrivacy.instance,
        PrivacySettings.instance,
      ]),
      builder: (context, _) {
        final privacy = ChatPrivacy.instance;
        final current = privacy.of(userId) ?? const ChatPrivacyOverride();
        final global = PrivacySettings.instance;
        return Padding(
          padding: const EdgeInsets.fromLTRB(
            Insets.xl,
            Insets.sm,
            Insets.xl,
            Insets.xl,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                'Changes here only affect $name. Anything set to "My settings" '
                'follows what you chose for everyone.',
                style: context.text.bodyMedium?.copyWith(
                  color: context.colors.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: Insets.lg),
              _Row<Audience>(
                label: 'Online status',
                value: current.onlineStatus,
                options: [
                  (null, 'My settings (${global.onlineStatus.label})'),
                  for (final a in Audience.values) (a, a.label),
                ],
                onChanged: (v) =>
                    _save(context, current.copyWith(onlineStatus: v)),
              ),
              _Row<bool>(
                label: 'Read receipts',
                value: current.readReceipts,
                options: [
                  (null, 'My settings (${global.readReceipts ? 'on' : 'off'})'),
                  (true, 'On'),
                  (false, 'Off'),
                ],
                onChanged: (v) =>
                    _save(context, current.copyWith(readReceipts: v)),
              ),
              _Row<bool>(
                label: 'Typing',
                value: current.typing,
                options: const [
                  (null, 'On (the default)'),
                  (true, 'On'),
                  (false, 'Off'),
                ],
                onChanged: (v) => _save(context, current.copyWith(typing: v)),
              ),
              const SizedBox(height: Insets.md),
              if (!current.isEmpty)
                TextButton(
                  onPressed: () async {
                    final error = await ChatPrivacy.instance.remove(userId);
                    if (context.mounted && error != null) {
                      showSnack(context, error, isError: true);
                    }
                  },
                  child: Text('Use my settings for $name'),
                ),
            ],
          ),
        );
      },
    );
  }

  Future<void> _save(BuildContext context, ChatPrivacyOverride next) async {
    final error = await ChatPrivacy.instance.set(userId, next);
    if (context.mounted && error != null) {
      showSnack(context, error, isError: true);
    }
  }
}

class _Row<T> extends StatelessWidget {
  final String label;
  final T? value;
  final List<(T?, String)> options;
  final ValueChanged<T?> onChanged;

  const _Row({
    required this.label,
    required this.value,
    required this.options,
    required this.onChanged,
  });

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: Insets.sm),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(label, style: context.text.bodyLarge),
          DropdownButton<T?>(
            value: value,
            isExpanded: true,
            underline: const SizedBox.shrink(),
            items: [
              for (final (v, text) in options)
                DropdownMenuItem<T?>(value: v, child: Text(text)),
            ],
            onChanged: onChanged,
          ),
        ],
      ),
    );
  }
}
