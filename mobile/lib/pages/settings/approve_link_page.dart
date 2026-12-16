import 'package:flutter/material.dart';
import 'package:mobile/core/link_codes.dart';
import 'package:mobile/services/api_services.dart';
import 'package:mobile/services/linked_devices.dart';
import 'package:mobile/themes/app_themes.dart';
import 'package:mobile/widgets/ui/components.dart';
import 'package:mobile/widgets/ui/feedback.dart';
import 'package:mobile/widgets/ui/surfaces.dart';

/// What a signed-in phone shows after scanning a new phone's code: who is asking
/// and the short code to check against the new phone's screen, before the new
/// phone is given access to the account.
class ApproveLinkPage extends StatefulWidget {
  final LinkCode code;
  final LinkedDevicesApi api;

  const ApproveLinkPage({
    super.key,
    required this.code,
    this.api = const ServerLinkedDevicesApi(),
  });

  @override
  State<ApproveLinkPage> createState() => _ApproveLinkPageState();
}

class _ApproveLinkPageState extends State<ApproveLinkPage> {
  LinkRequestView? _request;
  String? _problem;
  bool _working = false;

  @override
  void initState() {
    super.initState();
    _look();
  }

  Future<void> _look() async {
    try {
      final request = await widget.api.look(widget.code.id);
      if (mounted) setState(() => _request = request);
    } on LinkingUnavailable catch (e) {
      if (mounted) setState(() => _problem = e.toString());
    } catch (_) {
      if (mounted) {
        setState(
          () => _problem =
              'This code has run out or was already used. Ask the new phone '
              'to show a new one.',
        );
      }
    }
  }

  Future<void> _approve() async {
    setState(() => _working = true);
    try {
      await widget.api.approve(widget.code.id);
      if (!mounted) return;
      showSnack(context, 'The new device was linked');
      Navigator.pop(context, true);
    } on DeviceLimitReached catch (e) {
      _fail('$e Remove one first.');
    } on LinkingUnavailable catch (e) {
      _fail(e.toString());
    } catch (e) {
      _fail(
        ApiService.errorMessage(
          e,
          fallback:
              'Couldn\'t link it. The code may have run out. Ask the new '
              'phone for a new one.',
        ),
      );
    }
  }

  void _fail(String message) {
    if (!mounted) return;
    setState(() => _working = false);
    showSnack(context, message, isError: true);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: const ElephantAppBar(title: Text('Link a device')),
      body: ScreenBackground(child: _body(context)),
    );
  }

  Widget _body(BuildContext context) {
    final problem = _problem;
    if (problem != null) {
      return EmptyState(
        icon: Icons.link_off_rounded,
        title: 'Can\'t link this device',
        message: problem,
        actionLabel: 'Back',
        onAction: () => Navigator.pop(context, false),
      );
    }
    final request = _request;
    if (request == null) {
      return const Center(child: CircularProgressIndicator());
    }
    final name = request.name.isEmpty ? 'a new device' : request.name;
    return ListView(
      padding: const EdgeInsets.all(Insets.page),
      children: [
        const SizedBox(height: Insets.lg),
        Icon(Icons.devices_rounded, size: 56, color: context.colors.primary),
        const SizedBox(height: Insets.lg),
        Text(
          'Link $name?',
          textAlign: TextAlign.center,
          style: context.text.headlineSmall,
        ),
        const SizedBox(height: Insets.md),
        Text(
          'It will be able to read your messages, and send them as you. Only '
          'link a phone you have in your hand.',
          textAlign: TextAlign.center,
          style: context.text.bodyMedium?.copyWith(
            color: context.colors.onSurfaceVariant,
          ),
        ),
        const SizedBox(height: Insets.xl),
        Text(
          'Check that the new phone shows this code',
          textAlign: TextAlign.center,
          style: context.text.labelLarge,
        ),
        const SizedBox(height: Insets.sm),
        Text(
          shortCodeFor(request.identityKey),
          key: const ValueKey('short-code'),
          textAlign: TextAlign.center,
          style: context.text.displaySmall?.copyWith(
            fontFeatures: const [FontFeature.tabularFigures()],
            letterSpacing: 2,
          ),
        ),
        const SizedBox(height: Insets.xxl),
        FilledButton(
          onPressed: _working ? null : _approve,
          child: _working
              ? const SizedBox(
                  height: 20,
                  width: 20,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : const Text('Link this device'),
        ),
        const SizedBox(height: Insets.sm),
        TextButton(
          onPressed: _working ? null : () => Navigator.pop(context, false),
          child: const Text('Cancel'),
        ),
      ],
    );
  }
}
