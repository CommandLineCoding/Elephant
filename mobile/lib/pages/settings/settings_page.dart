import 'package:flutter/material.dart';
import 'package:mobile/pages/call/call_history_page.dart';
import 'package:flutter/services.dart';
import 'package:mobile/core/profile_links.dart';
import 'package:mobile/pages/chat/starred_messages_page.dart';
import 'package:mobile/pages/settings/backup_page.dart';
import 'package:mobile/pages/settings/chat_folders.dart';
import 'package:mobile/controllers/auth_state.dart';
import 'package:mobile/core/constants.dart';
import 'package:mobile/pages/settings/accounts.dart';
import 'package:mobile/pages/settings/appearance.dart';
import 'package:mobile/pages/settings/help_about.dart';
import 'package:mobile/pages/settings/notifications.dart';
import 'package:mobile/pages/settings/privacy_dashboard.dart';
import 'package:mobile/pages/settings/privacy_security.dart';
import 'package:mobile/themes/app_themes.dart';
import 'package:mobile/themes/theme_provider.dart';
import 'package:mobile/widgets/ui/avatar.dart';
import 'package:mobile/widgets/ui/components.dart';
import 'package:mobile/widgets/ui/feedback.dart';
import 'package:mobile/widgets/ui/surfaces.dart';
import 'package:mobile/l10n/l10n.dart';
import 'package:mobile/pages/settings/language_picker.dart';
import 'package:provider/provider.dart';
import 'package:qr_flutter/qr_flutter.dart';

/// Shows the signed-in user's username as a QR code so others can find them.
void showUserCard(BuildContext context) {
  final user = context.read<AuthState>().currentUser;
  final username = user?.username ?? '';
  final link = ProfileLinks.linkFor(username).toString();
  showSheet(
    context,
    builder: (sheetContext) {
      final fg = sheetContext.colors.onSurface;
      return Padding(
        padding: const EdgeInsets.fromLTRB(
          Insets.xl,
          Insets.sm,
          Insets.xl,
          Insets.xl,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ElephantAvatar(
              name: user?.displayName ?? '?',
              seed: user?.id ?? '',
              size: 64,
            ),
            const SizedBox(height: Insets.md),
            Text(user?.displayName ?? '', style: sheetContext.text.titleLarge),
            Text(
              '@$username',
              style: sheetContext.text.bodyMedium?.copyWith(
                color: sheetContext.colors.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: Insets.xl),
            Panel(
              borderRadius: BorderRadius.circular(Radii.xl),
              padding: const EdgeInsets.all(Insets.xl),
              child: QrImageView(
                data: link,
                size: 200,
                eyeStyle: QrEyeStyle(eyeShape: QrEyeShape.circle, color: fg),
                dataModuleStyle: QrDataModuleStyle(
                  dataModuleShape: QrDataModuleShape.circle,
                  color: fg,
                ),
              ),
            ),
            const SizedBox(height: Insets.lg),
            Text(
              'Friends can scan this or open your link to message you, or '
              'search for your username.',
              textAlign: TextAlign.center,
              style: sheetContext.text.bodySmall?.copyWith(
                color: sheetContext.colors.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: Insets.xl),
            PrimaryButton(
              label: 'Copy profile link',
              icon: Icons.link_rounded,
              onPressed: () {
                Clipboard.setData(ClipboardData(text: link));
                Navigator.pop(sheetContext);
                showSnack(context, 'Profile link copied');
              },
            ),
            const SizedBox(height: Insets.sm),
            TextButton(
              onPressed: () {
                Clipboard.setData(ClipboardData(text: username));
                Navigator.pop(sheetContext);
                showSnack(context, 'Username copied');
              },
              child: const Text('Copy username'),
            ),
          ],
        ),
      );
    },
  );
}

/// The "You" tab: profile card and settings.
class SettingsPage extends StatefulWidget {
  final bool embedded;

  const SettingsPage({super.key, this.embedded = false});

  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

/// One setting in the list: where it is grouped, and the words that find it.
class _Entry {
  final String group;
  final IconData icon;
  final String title;
  final String? subtitle;
  final List<String> keywords;
  final VoidCallback onTap;

  const _Entry({
    required this.group,
    required this.icon,
    required this.title,
    this.subtitle,
    this.keywords = const [],
    required this.onTap,
  });

  /// Whether [query] (lower case) finds this setting.
  bool matches(String query) {
    final text = [
      group,
      title,
      subtitle ?? '',
      ...keywords,
    ].join(' ').toLowerCase();
    return text.contains(query);
  }
}

class _SettingsPageState extends State<SettingsPage> {
  final _search = TextEditingController();
  String _query = '';

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  /// The groups, in the order they appear on the page.
  static const groups = [
    'Account',
    'Privacy and safety',
    'Chats and data',
    'About',
  ];

  void _push(BuildContext context, Widget page) {
    Navigator.push(context, MaterialPageRoute(builder: (_) => page));
  }

  /// Every setting, with where it lives and what finds it.
  List<_Entry> _entries(BuildContext context) {
    final themes = context.watch<ThemeProvider>();
    final palette = themes.palette;
    return [
      _Entry(
        group: 'Account',
        icon: Icons.person_outline_rounded,
        title: 'Account',
        subtitle: 'Username, server and sign out',
        keywords: const [
          'username',
          'password',
          'server',
          'sign out',
          'log out',
        ],
        onTap: () => _push(context, const AccountsSettings()),
      ),
      _Entry(
        group: 'Account',
        icon: Icons.notifications_none_rounded,
        title: 'Notifications',
        subtitle: 'Alerts for new messages',
        keywords: const ['alerts', 'sound', 'push'],
        onTap: () => _push(context, const NotificationsSettingsPage()),
      ),
      _Entry(
        group: 'Account',
        icon: Icons.palette_outlined,
        title: 'Appearance',
        subtitle: themes.followsSystem
            ? '${palette.name}, matching your phone'
            : palette.name,
        keywords: const ['theme', 'dark', 'light', 'colour', 'color', 'font'],
        onTap: () => _push(context, const AppearanceSettings()),
      ),
      _Entry(
        group: 'Account',
        icon: Icons.translate_rounded,
        title: context.l10n.languageTitle,
        subtitle: languageSubtitle(context),
        keywords: const ['language', 'translate', 'hindi', 'bengali', 'tamil'],
        onTap: () => chooseLanguage(context),
      ),
      _Entry(
        group: 'Privacy and safety',
        icon: Icons.visibility_outlined,
        title: 'Privacy dashboard',
        subtitle: 'Who can see what, presets and the checkup',
        keywords: const [
          'checkup',
          'presets',
          'strict',
          'standard',
          'who can see',
        ],
        onTap: () => _push(context, const PrivacyDashboardPage()),
      ),
      _Entry(
        group: 'Privacy and safety',
        icon: Icons.shield_outlined,
        title: 'Privacy & security',
        subtitle: 'Encryption keys and sessions',
        keywords: const [
          'read receipts',
          'online',
          'typing',
          'two-step',
          'two step',
          'devices',
          'sessions',
          'app lock',
          'panic wipe',
          'wipe',
          'block',
          'report',
          'groups',
        ],
        onTap: () => _push(context, const PrivacySecuritySettingsPage()),
      ),
      _Entry(
        group: 'Chats and data',
        icon: Icons.folder_outlined,
        title: 'Chat folders',
        subtitle: 'Sort your chats',
        keywords: const ['folder', 'archive', 'pin', 'mute'],
        onTap: () => _push(context, const ChatFoldersPage()),
      ),
      _Entry(
        group: 'Chats and data',
        icon: Icons.star_outline_rounded,
        title: 'Starred messages',
        subtitle: 'Messages you saved',
        keywords: const ['star', 'saved', 'favourite', 'favorite'],
        onTap: () => _push(context, const StarredMessagesPage()),
      ),
      _Entry(
        group: 'Chats and data',
        icon: Icons.call_outlined,
        title: 'Calls',
        subtitle: 'Recent calls, call back or clear them',
        keywords: const ['call history', 'missed', 'recent'],
        onTap: () => _push(context, const CallHistoryPage()),
      ),
      _Entry(
        group: 'Chats and data',
        icon: Icons.cloud_upload_outlined,
        title: 'Chat backup',
        subtitle: 'Save your chats to a file, restore or export them',
        keywords: const ['backup', 'restore', 'export', 'passphrase'],
        onTap: () => _push(context, const BackupPage()),
      ),
      _Entry(
        group: 'About',
        icon: Icons.help_outline_rounded,
        title: 'Help & about',
        keywords: const ['version', 'help', 'licence', 'license', 'source'],
        onTap: () => _push(context, const HelpAboutPage()),
      ),
    ];
  }

  Widget _tile(BuildContext context, _Entry e) => ElephantTile(
    icon: e.icon,
    title: e.title,
    subtitle: e.subtitle,
    onTap: e.onTap,
  );

  @override
  Widget build(BuildContext context) {
    final user = context.watch<AuthState>().currentUser;
    final entries = _entries(context);
    final query = _query.toLowerCase();
    final found = query.isEmpty
        ? const <_Entry>[]
        : entries.where((e) => e.matches(query)).toList();

    return CustomScrollView(
      physics: const BouncingScrollPhysics(),
      slivers: [
        SliverAppBar(
          pinned: true,
          automaticallyImplyLeading: !widget.embedded,
          backgroundColor: Colors.transparent,
          flexibleSpace: const HeaderBackground(),
          title: const Text('You'),
          actions: [
            IconButton(
              tooltip: 'My QR code',
              icon: const Icon(Icons.qr_code_rounded),
              onPressed: () => showUserCard(context),
            ),
            const SizedBox(width: Insets.sm),
          ],
        ),
        SliverToBoxAdapter(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(
              Insets.page,
              Insets.md,
              Insets.page,
              0,
            ),
            child: Panel(
              borderRadius: BorderRadius.circular(Radii.xl),
              child: Material(
                type: MaterialType.transparency,
                child: InkWell(
                  onTap: () => _push(context, const AccountsSettings()),
                  child: Padding(
                    padding: const EdgeInsets.all(Insets.lg),
                    child: Row(
                      children: [
                        Hero(
                          tag: 'me-avatar',
                          child: ElephantAvatar(
                            name: user?.displayName ?? '?',
                            seed: user?.id ?? '',
                            size: 68,
                          ),
                        ),
                        const SizedBox(width: Insets.lg),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                user?.displayName ?? 'Loading profile…',
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: context.text.titleLarge,
                              ),
                              const SizedBox(height: 2),
                              Text(
                                user != null ? '@${user.username}' : '',
                                style: context.text.bodyMedium?.copyWith(
                                  color: context.colors.onSurfaceVariant,
                                ),
                              ),
                            ],
                          ),
                        ),
                        Icon(
                          Icons.chevron_right_rounded,
                          color: context.colors.onSurfaceVariant,
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
        SliverPadding(
          padding: const EdgeInsets.fromLTRB(
            Insets.page,
            Insets.md,
            Insets.page,
            0,
          ),
          sliver: SliverToBoxAdapter(
            child: SearchField(
              controller: _search,
              hint: 'Search settings',
              onChanged: (value) => setState(() => _query = value.trim()),
            ),
          ),
        ),
        SliverList.list(
          children: [
            if (query.isNotEmpty)
              if (found.isEmpty)
                const EmptyState(
                  icon: Icons.search_off_rounded,
                  title: 'No settings found',
                  message: 'Try another word, like "privacy" or "backup".',
                )
              else
                Section(children: [for (final e in found) _tile(context, e)])
            else
              for (final group in groups) ...[
                SectionLabel(group),
                Section(
                  children: [
                    for (final e in entries)
                      if (e.group == group) _tile(context, e),
                  ],
                ),
              ],
            Padding(
              padding: const EdgeInsets.all(Insets.xl),
              child: Text(
                Env.isDefaultServer
                    ? 'Connected to Elephant Cloud'
                    : 'Connected to ${Env.host}:${Env.port}',
                textAlign: TextAlign.center,
                style: context.text.bodySmall?.copyWith(
                  color: context.colors.onSurfaceVariant,
                ),
              ),
            ),
            const SizedBox(height: 120),
          ],
        ),
      ],
    );
  }
}
