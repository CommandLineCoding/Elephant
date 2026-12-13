import 'package:flutter/material.dart';

import '../controllers/call/group_call_controller.dart';
import '../themes/app_themes.dart';
import 'ui/surfaces.dart';

/// A bar at the top of a group chat while a call is going in the group, with a
/// button to join it. Nothing when there is no call, or we are in it.
class GroupCallBar extends StatelessWidget {
  final String groupId;
  final VoidCallback onJoin;

  /// The calls to watch. The app's is [GroupCallController.instance].
  final GroupCallController? calls;

  const GroupCallBar({
    super.key,
    required this.groupId,
    required this.onJoin,
    this.calls,
  });

  @override
  Widget build(BuildContext context) {
    final controller = calls ?? GroupCallController.instance;
    if (controller == null) return const SizedBox.shrink();
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) {
        final going = controller.activeCallIn(groupId) != null;
        // Ringing doesn't count: the person may have put the ring screen away.
        final inIt =
            controller.isShowing &&
            controller.phase != GroupCallPhase.incoming &&
            controller.groupId == groupId.toLowerCase();
        if (!going || inIt) return const SizedBox.shrink();
        return Semantics(
          button: true,
          label: 'A group call is going. Join',
          excludeSemantics: true,
          child: Panel(
            borderRadius: BorderRadius.circular(Radii.md),
            child: Material(
              type: MaterialType.transparency,
              child: InkWell(
                borderRadius: BorderRadius.circular(Radii.md),
                onTap: onJoin,
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: Insets.md,
                    vertical: Insets.sm,
                  ),
                  child: Row(
                    children: [
                      Icon(
                        Icons.phone_in_talk_rounded,
                        size: 18,
                        color: context.colors.primary,
                      ),
                      const SizedBox(width: Insets.sm),
                      Expanded(
                        child: Text(
                          'A group call is going',
                          style: context.text.bodyMedium?.copyWith(
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                      Text(
                        'Join',
                        style: context.text.labelLarge?.copyWith(
                          color: context.colors.primary,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}
