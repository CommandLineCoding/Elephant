import 'package:flutter/material.dart';
import 'package:mobile/themes/app_themes.dart';
import 'package:mobile/widgets/ui/components.dart';
import 'package:mobile/widgets/ui/surfaces.dart';
import 'package:url_launcher/url_launcher.dart';

class HelpAboutPage extends StatelessWidget {
  const HelpAboutPage({super.key});

  static const String appVersion = '1.1.4';
  static const String githubUrl =
      'https://github.com/commandlinecoding/elephant';

  Future<void> _open(String url) async {
    final uri = Uri.parse(url);
    if (!await launchUrl(uri, mode: LaunchMode.externalApplication)) {
      debugPrint('Could not launch $url');
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      extendBodyBehindAppBar: true,
      appBar: const ElephantAppBar(title: Text('Help & about')),
      body: ScreenBackground(
        child: ListView(
          padding: EdgeInsets.only(
            top: MediaQuery.paddingOf(context).top + kToolbarHeight + Insets.xl,
            bottom: Insets.xxl + MediaQuery.paddingOf(context).bottom,
          ),
          children: [
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: Insets.page + 4),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  ClipRRect(
                    borderRadius: BorderRadius.circular(14),
                    child: Image.asset(
                      'assets/launcher/elephant.png',
                      width: 56,
                      height: 56,
                    ),
                  ),
                  const SizedBox(height: Insets.lg),
                  Text('Elephant', style: context.text.headlineSmall),
                  const SizedBox(height: Insets.xs),
                  Text(
                    'Version $appVersion · Open source, AGPL-3.0',
                    style: context.text.bodyMedium?.copyWith(
                      color: context.colors.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            ),
            const SectionLabel('Common questions'),
            const Section(
              children: [
                _Faq(
                  question: 'Who can read my messages?',
                  answer:
                      'Direct messages are end-to-end encrypted with the Signal Protocol: only you and the '
                      'person you\'re talking to can read them. Group messages are end-to-end encrypted too. '
                      'If someone in a group has an older Elephant, messages can\'t be sent there until they update.',
                ),
                _Faq(
                  question: 'Can I use Elephant on more than one phone?',
                  answer:
                      'Yes, on up to five. On the new phone tap Link to an existing account on the sign-in '
                      'screen. On a phone that is already signed in, open Linked devices, tap Link a device '
                      'and scan the code. This works if your server has linking turned on.',
                ),
                _Faq(
                  question:
                      'Why do some messages say "Sent from another device"?',
                  answer:
                      'That phone never got a copy it could read, usually because you sent the message before '
                      'linking or reinstalling it. Older messages can be moved over with Chat backup.',
                ),
                _Faq(
                  question: 'A message says it can\'t be decrypted. What now?',
                  answer:
                      'Usually the other person reinstalled the app. Open the chat, tap their name, and choose '
                      'Reset secure session. Then verify their new safety number.',
                ),
                _Faq(
                  question: 'Can I edit a message?',
                  answer:
                      'Yes. Long-press your message within 15 minutes of sending it and tap Edit. The other '
                      'person sees the change straight away. A message can\'t be edited when you or the other '
                      'person use several devices.',
                ),
                _Faq(
                  question: 'Can I use my own server?',
                  answer:
                      'Yes. Sign out, then tap Server at the bottom of the sign-in screen and enter your host '
                      'and port. Setup instructions are in the GitHub repository.',
                ),
              ],
            ),
            const SectionLabel('Known limitations'),
            Section(
              children: [
                ElephantTile(
                  icon: Icons.devices_outlined,
                  iconColor: context.tokens.warning,
                  title: 'Linked devices',
                  subtitle:
                      'Group calls and statuses use only your first device, and accepting a message request '
                      'isn\'t copied to the others.',
                  showChevron: false,
                ),
                ElephantTile(
                  icon: Icons.history_rounded,
                  iconColor: context.tokens.warning,
                  title: 'Older messages',
                  subtitle:
                      'A newly linked phone gets messages from then on. Use Chat backup to move earlier ones.',
                  showChevron: false,
                ),
              ],
            ),
            const SectionLabel('Support'),
            Section(
              children: [
                ElephantTile(
                  icon: Icons.bug_report_outlined,
                  title: 'Report an issue',
                  subtitle: 'Open an issue on GitHub',
                  trailing: const Icon(Icons.open_in_new_rounded, size: 18),
                  onTap: () => _open('$githubUrl/issues'),
                ),
                ElephantTile(
                  icon: Icons.code_rounded,
                  title: 'Source code',
                  subtitle: 'github.com/commandlinecoding/elephant',
                  trailing: const Icon(Icons.open_in_new_rounded, size: 18),
                  onTap: () => _open(githubUrl),
                ),
                ElephantTile(
                  icon: Icons.shield_outlined,
                  title: 'Report a security issue',
                  subtitle: 'Privately, through GitHub security advisories',
                  trailing: const Icon(Icons.open_in_new_rounded, size: 18),
                  onTap: () => _open('$githubUrl/security/advisories'),
                ),
              ],
            ),
            const SizedBox(height: Insets.xl),
            Text(
              'Made with 🩵 by CommandLineCoding',
              textAlign: TextAlign.center,
              style: context.text.bodySmall?.copyWith(
                color: context.colors.onSurfaceVariant,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _Faq extends StatelessWidget {
  final String question;
  final String answer;

  const _Faq({required this.question, required this.answer});

  @override
  Widget build(BuildContext context) {
    return Theme(
      data: context.theme.copyWith(dividerColor: Colors.transparent),
      child: ExpansionTile(
        tilePadding: const EdgeInsets.symmetric(horizontal: Insets.lg),
        childrenPadding: const EdgeInsets.fromLTRB(
          Insets.lg,
          0,
          Insets.lg,
          Insets.lg,
        ),
        expandedCrossAxisAlignment: CrossAxisAlignment.start,
        iconColor: context.colors.primary,
        title: Text(
          question,
          style: context.text.bodyLarge?.copyWith(fontWeight: FontWeight.w600),
        ),
        children: [
          Text(
            answer,
            style: context.text.bodyMedium?.copyWith(
              color: context.colors.onSurfaceVariant,
              height: 1.5,
            ),
          ),
        ],
      ),
    );
  }
}
