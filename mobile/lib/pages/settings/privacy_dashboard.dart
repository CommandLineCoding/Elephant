import 'package:flutter/material.dart';
import 'package:mobile/services/blocked_users.dart';
import 'package:mobile/services/chat_privacy.dart';
import 'package:mobile/services/privacy_dashboard.dart';
import 'package:mobile/services/privacy_presets.dart';
import 'package:mobile/services/privacy_settings.dart';
import 'package:mobile/themes/app_themes.dart';
import 'package:mobile/pages/settings/blocked_users.dart';
import 'package:mobile/pages/settings/privacy_security.dart';
import 'package:mobile/widgets/ui/feedback.dart';
import 'package:mobile/widgets/ui/surfaces.dart';

/// Who can see what, in plain words, with the presets and the checkup.
class PrivacyDashboardPage extends StatelessWidget {
  const PrivacyDashboardPage({super.key});

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: const ElephantAppBar(title: Text('Privacy dashboard')),
      body: ScreenBackground(
        child: ListenableBuilder(
          listenable: Listenable.merge([
            PrivacySettings.instance,
            ChatPrivacy.instance,
            BlockedUsers.instance,
          ]),
          builder: (context, _) {
            final lines = privacyDashboardLines(
              settings: PrivacySettings.instance,
              chatsWithOwnChoices: ChatPrivacy.instance.count,
              blocked: BlockedUsers.instance.users.length,
            );
            return ListView(
              padding: const EdgeInsets.fromLTRB(
                Insets.page,
                Insets.md,
                Insets.page,
                Insets.xxl,
              ),
              children: [
                Text(
                  'Who can see what, right now',
                  style: context.text.titleMedium,
                ),
                const SizedBox(height: Insets.md),
                for (final line in lines) _LineTile(line: line),
                const SizedBox(height: Insets.xl),
                Text('Presets', style: context.text.titleMedium),
                const SizedBox(height: Insets.sm),
                Text(
                  'A preset changes your global choices. Settings you made for one person stay as they are.',
                  style: context.text.bodyMedium?.copyWith(
                    color: context.colors.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: Insets.md),
                _PresetTile(preset: PrivacyPreset.standard),
                _PresetTile(preset: PrivacyPreset.strict),
                const SizedBox(height: Insets.xl),
                FilledButton.icon(
                  onPressed: () => Navigator.push(
                    context,
                    MaterialPageRoute(
                      builder: (_) => const PrivacyCheckupPage(),
                    ),
                  ),
                  icon: const Icon(Icons.fact_check_outlined),
                  label: const Text('Run the privacy checkup'),
                ),
              ],
            );
          },
        ),
      ),
    );
  }
}

class _LineTile extends StatelessWidget {
  final PrivacyLine line;

  const _LineTile({required this.line});

  @override
  Widget build(BuildContext context) {
    final destination = line.destination;
    final open = switch (destination) {
      'privacy' => () => Navigator.push(
        context,
        MaterialPageRoute(builder: (_) => const PrivacySecuritySettingsPage()),
      ),
      'blocked' => () => Navigator.push(
        context,
        MaterialPageRoute(builder: (_) => const BlockedUsersPage()),
      ),
      _ => null,
    };
    return Padding(
      padding: const EdgeInsets.only(bottom: Insets.sm),
      child: Card(
        child: ListTile(
          title: Text(line.title, style: context.text.labelLarge),
          subtitle: Text(line.sentence, style: context.text.bodyMedium),
          trailing: open == null
              ? null
              : const Icon(Icons.chevron_right_rounded),
          onTap: open,
        ),
      ),
    );
  }
}

class _PresetTile extends StatelessWidget {
  final PrivacyPreset preset;

  const _PresetTile({required this.preset});

  Future<void> _apply(BuildContext context) async {
    // Strict hides you from more people, so it is confirmed first.
    if (preset == PrivacyPreset.strict) {
      final ok = await confirmAction(
        context,
        title: 'Use Strict?',
        message: '${preset.summary} You can change any of it again later.',
        confirmLabel: 'Use Strict',
      );
      if (!ok || !context.mounted) return;
    }
    final error = await applyPrivacyPreset(preset, PrivacySettings.instance);
    if (context.mounted) {
      showSnack(
        context,
        error ?? '${preset.name} is on.',
        isError: error != null,
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: Insets.sm),
      child: Card(
        child: ListTile(
          title: Text(preset.name, style: context.text.labelLarge),
          subtitle: Text(preset.summary, style: context.text.bodyMedium),
          trailing: TextButton(
            onPressed: () => _apply(context),
            child: const Text('Use'),
          ),
        ),
      ),
    );
  }
}

/// Three short questions, answered together and saved at once.
class PrivacyCheckupPage extends StatefulWidget {
  const PrivacyCheckupPage({super.key});

  @override
  State<PrivacyCheckupPage> createState() => _PrivacyCheckupPageState();
}

class _PrivacyCheckupPageState extends State<PrivacyCheckupPage> {
  late Audience _online = PrivacySettings.instance.onlineStatus;
  late bool _receipts = PrivacySettings.instance.readReceipts;
  late Audience _adds = PrivacySettings.instance.groupAdds;
  bool _saving = false;

  Future<void> _save() async {
    setState(() => _saving = true);
    final navigator = Navigator.of(context);
    final error = await applyPrivacyChoices(
      PrivacySettings.instance,
      online: _online,
      readReceipts: _receipts,
      groupAdds: _adds,
    );
    if (!mounted) return;
    if (error != null) {
      setState(() => _saving = false);
      showSnack(context, error, isError: true);
      return;
    }
    navigator.pop();
    showSnack(navigator.context, 'Your privacy choices are saved.');
  }

  Widget _question<T>(
    String text,
    T value,
    List<(T, String)> options,
    ValueChanged<T> onChanged,
  ) {
    return Padding(
      padding: const EdgeInsets.only(bottom: Insets.xl),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(text, style: context.text.titleSmall),
          const SizedBox(height: Insets.sm),
          Wrap(
            spacing: Insets.sm,
            runSpacing: Insets.sm,
            children: [
              for (final (v, label) in options)
                ChoiceChip(
                  label: Text(label),
                  selected: value == v,
                  onSelected: (_) => onChanged(v),
                ),
            ],
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: const ElephantAppBar(title: Text('Privacy checkup')),
      body: ScreenBackground(
        child: ListView(
          padding: const EdgeInsets.fromLTRB(
            Insets.page,
            Insets.md,
            Insets.page,
            Insets.xxl,
          ),
          children: [
            _question<Audience>('Who can see that you are online?', _online, [
              (Audience.everyone, 'Everyone'),
              (Audience.contacts, 'People I chat with'),
              (Audience.nobody, 'Nobody'),
            ], (v) => setState(() => _online = v)),
            _question<bool>(
              'Should people see when you have read their messages?',
              _receipts,
              [(true, 'Yes'), (false, 'No')],
              (v) => setState(() => _receipts = v),
            ),
            _question<Audience>('Who can add you to a group?', _adds, [
              (Audience.everyone, 'Anyone'),
              (Audience.contacts, 'People I chat with'),
              (Audience.nobody, 'Nobody'),
            ], (v) => setState(() => _adds = v)),
            FilledButton(
              onPressed: _saving ? null : _save,
              child: const Text('Save my choices'),
            ),
          ],
        ),
      ),
    );
  }
}
