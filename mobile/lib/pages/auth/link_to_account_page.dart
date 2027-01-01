import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../../controllers/auth_state.dart';
import '../../controllers/linking_controller.dart';
import '../../core/constants.dart';
import '../../core/link_codes.dart';
import '../../l10n/l10n.dart';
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
    _begin();
  }

  Future<void> _begin() async {
    // Linking erases what is on this phone, so ask first.
    if (widget.controller == null &&
        !await context.read<AuthState>().confirmReplacing(null)) {
      if (mounted) Navigator.of(context).pop();
      return;
    }
    if (mounted) _linking.start();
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
      appBar: ElephantAppBar(title: Text(context.l10n.authLinkTitle)),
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
          title: context.l10n.authLinkUnavailableTitle,
          message: context.l10n.authLinkUnavailableMessage,
          actionLabel: context.l10n.actionBack,
          onAction: () => Navigator.pop(context),
        );
      case LinkingStage.expired:
        return EmptyState(
          icon: Icons.timer_off_outlined,
          title: context.l10n.authLinkExpiredTitle,
          message: context.l10n.authLinkExpiredMessage,
          actionLabel: context.l10n.authLinkNewCode,
          onAction: _linking.start,
        );
      case LinkingStage.failed:
        return EmptyState(
          icon: Icons.error_outline_rounded,
          title: context.l10n.authLinkFailedTitle,
          message: _linking.error ?? context.l10n.authLinkFailedMessage,
          actionLabel: context.l10n.actionTryAgain,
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
          context.l10n.authLinkScanSteps,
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
          context.l10n.authLinkCompareCodes,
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
          context.l10n.authLinkWaiting,
          textAlign: TextAlign.center,
          style: context.text.bodySmall,
        ),
      ],
    );
  }
}
