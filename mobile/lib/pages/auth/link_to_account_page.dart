import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../../controllers/auth_state.dart';
import '../../controllers/linking_controller.dart';
import '../../core/constants.dart';
import '../../core/link_codes.dart';
import '../../services/device_name.dart';
import '../../services/signal_service.dart';
import '../../themes/app_themes.dart';
import '../../widgets/ui/components.dart';
import '../../widgets/ui/surfaces.dart';

/// What a new phone shows to be linked to an account that is already on another
/// phone: a QR code and a short code, to be scanned and checked there
/// (docs/MULTI_DEVICE.md). No password is needed here.
class LinkToAccountPage extends StatefulWidget {
  /// Replaced by a test, which can stand in for the server.
  final LinkingController? controller;

  const LinkToAccountPage({super.key, this.controller});

  @override
  State<LinkToAccountPage> createState() => _LinkToAccountPageState();
}

class _LinkToAccountPageState extends State<LinkToAccountPage> {
  late final LinkingController _linking;
  bool _closing = false;

  @override
  void initState() {
    super.initState();
    _linking = widget.controller ?? _real();
    _linking.addListener(_changed);
    _linking.start();
  }

  LinkingController _real() {
    final auth = context.read<AuthState>();
    return LinkingController(
      api: const ServerLinkRequestApi(),
      serverId: serverIdFor(Env.host, Env.port),
      buildRequest: () async {
        await auth.prepareToLink();
        return SignalService().buildLinkRequest(await DeviceName.get());
      },
      onApproved: auth.completeLinkedSignIn,
    );
  }

  void _changed() {
    if (_linking.stage == LinkingStage.approved && !_closing && mounted) {
      _closing = true;
      // Signed in: the app moves to the chats, so close this and the sign-in.
      Navigator.of(context).popUntil((route) => route.isFirst);
    }
  }

  @override
  void dispose() {
    _linking.removeListener(_changed);
    if (widget.controller == null) {
      _linking.cancel();
      _linking.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: const ElephantAppBar(title: Text('Link to an account')),
      body: ScreenBackground(
        child: ListenableBuilder(
          listenable: _linking,
          builder: (context, _) => _body(context),
        ),
      ),
    );
  }

  Widget _body(BuildContext context) {
    switch (_linking.stage) {
      case LinkingStage.idle:
      case LinkingStage.starting:
        return const Center(child: CircularProgressIndicator());
      case LinkingStage.unavailable:
        return EmptyState(
          icon: Icons.link_off_rounded,
          title: 'This server doesn\'t allow linking',
          message:
              'Linking a device has to be turned on by whoever runs this '
              'server. You can sign in with your password instead.',
          actionLabel: 'Back',
          onAction: () => Navigator.pop(context),
        );
      case LinkingStage.expired:
        return EmptyState(
          icon: Icons.timer_off_outlined,
          title: 'The code ran out',
          message: 'Codes last five minutes. Make a new one to try again.',
          actionLabel: 'Make a new code',
          onAction: _linking.start,
        );
      case LinkingStage.failed:
        return EmptyState(
          icon: Icons.error_outline_rounded,
          title: 'Couldn\'t link this device',
          message: _linking.error ?? 'Something went wrong.',
          actionLabel: 'Try again',
          onAction: _linking.start,
        );
      case LinkingStage.approved:
        return const Center(child: CircularProgressIndicator());
      case LinkingStage.waiting:
        return _waiting(context);
    }
  }

  Widget _waiting(BuildContext context) {
    return ListView(
      padding: const EdgeInsets.all(Insets.page),
      children: [
        const SizedBox(height: Insets.md),
        Text(
          'On the phone that has your account, open Settings, then Account, '
          'then Linked devices, then Link a device, and scan this code.',
          textAlign: TextAlign.center,
          style: context.text.bodyMedium?.copyWith(
            color: context.colors.onSurfaceVariant,
          ),
        ),
        const SizedBox(height: Insets.xl),
        Center(
          child: Container(
            padding: const EdgeInsets.all(Insets.md),
            color: Colors.white,
            child: QrImageView(
              key: const ValueKey('link-qr'),
              data: _linking.qrText!,
              size: 220,
            ),
          ),
        ),
        const SizedBox(height: Insets.xl),
        Text(
          'The other phone will show this code too. Only approve it if they match.',
          textAlign: TextAlign.center,
          style: context.text.labelLarge,
        ),
        const SizedBox(height: Insets.sm),
        Text(
          _linking.shortCode ?? '',
          key: const ValueKey('short-code'),
          textAlign: TextAlign.center,
          style: context.text.displaySmall?.copyWith(
            fontFeatures: const [FontFeature.tabularFigures()],
            letterSpacing: 2,
          ),
        ),
        const SizedBox(height: Insets.xl),
        const Center(
          child: SizedBox(
            height: 20,
            width: 20,
            child: CircularProgressIndicator(strokeWidth: 2),
          ),
        ),
        const SizedBox(height: Insets.sm),
        Text(
          'Waiting for the other phone',
          textAlign: TextAlign.center,
          style: context.text.bodySmall,
        ),
      ],
    );
  }
}
