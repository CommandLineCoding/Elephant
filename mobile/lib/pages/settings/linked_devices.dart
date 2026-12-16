import 'package:flutter/material.dart';
import 'package:mobile/core/constants.dart';
import 'package:mobile/core/link_codes.dart';
import 'package:mobile/models/linked_device.dart';
import 'package:mobile/pages/new%20chat/scan_page.dart';
import 'package:mobile/pages/settings/approve_link_page.dart';
import 'package:mobile/services/api_services.dart';
import 'package:mobile/services/linked_devices.dart';
import 'package:mobile/themes/app_themes.dart';
import 'package:mobile/widgets/ui/components.dart';
import 'package:mobile/widgets/ui/feedback.dart';
import 'package:mobile/widgets/ui/surfaces.dart';

/// Tells open screens that the list of devices on the account changed, as the
/// server says when a device is linked or removed.
class LinkedDevicesChanges extends ValueNotifier<int> {
  LinkedDevicesChanges._() : super(0);

  static final LinkedDevicesChanges instance = LinkedDevicesChanges._();

  void changed() => value++;
}

/// What to do with a scanned [text] on a phone that is on [serverId]: the link
/// request it points to, or a line saying what is wrong with it.
({LinkCode? code, String? problem}) checkLinkScan(
  String text,
  String serverId,
) {
  final code = parseLinkQr(text);
  if (code == null) return (code: null, problem: "That's not a link code");
  if (code.server != serverId) {
    return (code: null, problem: 'That code is for a different server');
  }
  return (code: code, problem: null);
}

/// The devices that can read the account's messages, with a way to link a new
/// one or remove one (docs/MULTI_DEVICE.md).
class LinkedDevicesPage extends StatefulWidget {
  final LinkedDevicesApi api;

  /// Tells the page what time it is, so a test can fix it.
  final DateTime Function() now;

  /// Says when to load the list again. The app's own is used unless a test
  /// gives one.
  final Listenable? changes;

  /// The server this phone is on, as in [serverIdFor].
  final String serverId;

  /// How a scanned code is approved; the real page unless a test gives one.
  final Future<bool?> Function(BuildContext context, LinkCode code)? approve;

  /// Scans for the code on a new phone; the camera unless a test gives one.
  final Future<LinkCode?> Function(BuildContext context)? scan;

  const LinkedDevicesPage({
    super.key,
    this.api = const ServerLinkedDevicesApi(),
    this.now = DateTime.now,
    this.changes,
    this.serverId = '',
    this.approve,
    this.scan,
  });

  @override
  State<LinkedDevicesPage> createState() => _LinkedDevicesPageState();
}

class _LinkedDevicesPageState extends State<LinkedDevicesPage> {
  List<LinkedDevice>? _devices;
  String? _error;
  bool _busy = false;

  Listenable get _changes => widget.changes ?? LinkedDevicesChanges.instance;
  String get _serverId => widget.serverId.isNotEmpty
      ? widget.serverId
      : serverIdFor(Env.host, Env.port);

  @override
  void initState() {
    super.initState();
    _changes.addListener(_load);
    _load();
  }

  @override
  void dispose() {
    _changes.removeListener(_load);
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final devices = await widget.api.list();
      if (!mounted) return;
      setState(() {
        _devices = devices;
        _error = null;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = ApiService.errorMessage(
          e,
          fallback: 'Couldn\'t load your devices.',
        );
      });
    }
  }

  Future<void> _remove(LinkedDevice device) async {
    final confirmed = await confirmAction(
      context,
      title: 'Remove ${device.title}?',
      message:
          'It can\'t read your messages any more and is signed out at once. '
          'Messages already on it stay there.',
      confirmLabel: 'Remove',
      destructive: true,
    );
    if (!confirmed || !mounted) return;
    setState(() => _busy = true);
    try {
      await widget.api.remove(device.number);
      if (mounted) showSnack(context, '${device.title} was removed');
    } catch (e) {
      if (mounted) {
        showSnack(
          context,
          ApiService.errorMessage(e, fallback: 'Couldn\'t remove it.'),
          isError: true,
        );
      }
    }
    await _load();
    if (mounted) setState(() => _busy = false);
  }

  Future<LinkCode?> _scan(BuildContext context) async {
    final scan = widget.scan;
    if (scan != null) return scan(context);
    return Navigator.push<LinkCode>(
      context,
      MaterialPageRoute(
        builder: (_) => ScanPage(
          title: 'Link a device',
          hint: 'Point the camera at the code on the new phone',
          onCode: (scanContext, text) {
            final result = checkLinkScan(text, _serverId);
            if (result.code != null) Navigator.pop(scanContext, result.code);
            return result.problem;
          },
        ),
      ),
    );
  }

  Future<void> _link() async {
    final code = await _scan(context);
    if (code == null || !mounted) return;
    final approve = widget.approve;
    final done = approve != null
        ? await approve(context, code)
        : await Navigator.push<bool>(
            context,
            MaterialPageRoute(
              builder: (_) => ApproveLinkPage(code: code, api: widget.api),
            ),
          );
    if (done == true) await _load();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: const ElephantAppBar(title: Text('Linked devices')),
      body: ScreenBackground(child: _body(context)),
    );
  }

  Widget _body(BuildContext context) {
    final devices = _devices;
    if (devices == null) {
      if (_error != null) {
        return EmptyState(
          icon: Icons.cloud_off_rounded,
          title: 'Couldn\'t load your devices',
          message: _error!,
          actionLabel: 'Try again',
          onAction: () {
            setState(() => _error = null);
            _load();
          },
        );
      }
      return const Center(child: CircularProgressIndicator());
    }

    final now = widget.now();
    final others = devices.where((d) => !d.isCurrent).toList();
    return ListView(
      padding: const EdgeInsets.only(top: Insets.lg, bottom: Insets.xxl),
      children: [
        const PageIntro(
          icon: Icons.devices_rounded,
          title: 'Use your account on more than one device',
          body:
              'Each linked device can read your messages. To add one, set it '
              'up with "Link to an existing account", then scan the code it '
              'shows. If you see a device you don\'t know, remove it.',
        ),
        const SectionLabel('This device'),
        Section(
          children: [
            for (final d in devices.where((d) => d.isCurrent)) _tile(d, now),
            if (!devices.any((d) => d.isCurrent))
              const ElephantTile(
                icon: Icons.smartphone_rounded,
                title: 'This device',
                subtitle: 'Not in the list yet.',
                showChevron: false,
              ),
          ],
        ),
        if (others.isNotEmpty) ...[
          const SectionLabel('Other devices'),
          Section(children: [for (final d in others) _tile(d, now)]),
        ],
        const SizedBox(height: Insets.xl),
        Section(
          children: [
            ElephantTile(
              icon: Icons.qr_code_scanner_rounded,
              title: 'Link a device',
              subtitle: 'Scan the code on a new phone',
              onTap: _busy ? null : _link,
            ),
          ],
        ),
      ],
    );
  }

  Widget _tile(LinkedDevice device, DateTime now) {
    return ElephantTile(
      icon: device.isCurrent
          ? Icons.smartphone_rounded
          : Icons.devices_other_rounded,
      title: device.title,
      subtitle: device.isCurrent
          ? 'This device · ${describeAdded(device.addedAt, now)}'
          : describeAdded(device.addedAt, now),
      showChevron: false,
      trailing: device.isCurrent
          ? null
          : IconButton(
              tooltip: 'Remove ${device.title}',
              icon: const Icon(Icons.close_rounded),
              onPressed: _busy ? null : () => _remove(device),
            ),
    );
  }
}
