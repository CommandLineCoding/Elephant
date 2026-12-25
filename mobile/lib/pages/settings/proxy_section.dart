import 'package:flutter/material.dart';
import 'package:mobile/services/proxy_settings.dart';
import 'package:mobile/widgets/ui/components.dart';

/// Shows whether traffic goes through the proxy.
class ProxyStatusChip extends StatelessWidget {
  final ProxySettings settings;
  const ProxyStatusChip({super.key, required this.settings});

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final (icon, color) = switch (settings.status) {
      ProxyStatus.off => (Icons.public_rounded, scheme.outline),
      ProxyStatus.waiting => (Icons.shield_outlined, scheme.primary),
      ProxyStatus.working => (Icons.shield_rounded, scheme.primary),
      ProxyStatus.failed => (Icons.error_outline_rounded, scheme.error),
    };
    return Chip(
      avatar: Icon(icon, size: 16, color: color),
      label: Text(settings.chipLabel),
      visualDensity: VisualDensity.compact,
    );
  }
}

/// The "Network" part of Privacy & security: send traffic through a SOCKS
/// proxy such as Orbot.
class ProxySection extends StatelessWidget {
  const ProxySection({super.key});

  Future<void> _editAddress(BuildContext context) async {
    final s = ProxySettings.instance;
    final host = TextEditingController(text: s.host);
    final port = TextEditingController(text: '${s.port}');
    String? error;
    await showDialog<void>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, setState) => AlertDialog(
          title: const Text('Proxy address'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: host,
                decoration: const InputDecoration(labelText: 'Address'),
              ),
              TextField(
                controller: port,
                keyboardType: TextInputType.number,
                decoration: InputDecoration(
                  labelText: 'Port',
                  errorText: error,
                ),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('Cancel'),
            ),
            TextButton(
              onPressed: () async {
                try {
                  await s.set(
                    enabled: s.enabled,
                    host: host.text,
                    port: int.tryParse(port.text.trim()) ?? -1,
                  );
                  if (context.mounted) Navigator.pop(context);
                } on ArgumentError catch (e) {
                  setState(() => error = '${e.message}');
                }
              },
              child: const Text('Save'),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final s = ProxySettings.instance;
    return ListenableBuilder(
      listenable: s,
      builder: (context, _) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const SectionLabel('Network'),
          Section(
            children: [
              ElephantTile(
                icon: Icons.shield_outlined,
                title: 'Connect through a proxy',
                subtitle: s.enabled
                    ? 'Messages, sign-in and push registration go through the '
                          'SOCKS proxy. If it can\'t be reached, nothing is '
                          'sent directly instead.'
                    : 'Send traffic through a SOCKS proxy such as Orbot (Tor).',
                showChevron: false,
                trailing: Switch(
                  value: s.enabled,
                  onChanged: (on) => s.set(enabled: on),
                ),
              ),
              if (s.enabled) ...[
                ElephantTile(
                  icon: Icons.dns_outlined,
                  title: 'Proxy address',
                  subtitle: '${s.host}:${s.port}',
                  onTap: () => _editAddress(context),
                ),
                ElephantTile(
                  icon: Icons.info_outline_rounded,
                  title: 'Status',
                  subtitle: s.status == ProxyStatus.failed
                      ? (s.error ?? 'The proxy could not be reached.')
                      : 'Calls may still connect directly, and push '
                            'notifications arrive through your push app, '
                            'not the proxy.',
                  showChevron: false,
                  trailing: ProxyStatusChip(settings: s),
                ),
              ],
            ],
          ),
        ],
      ),
    );
  }
}
