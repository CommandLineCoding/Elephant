import 'package:flutter/material.dart';
import 'package:mobile/themes/app_themes.dart';

/// A line in a chat for a change to a contact's devices, such as "Asha added a
/// device. Check their safety number."
class DeviceNoteRow extends StatelessWidget {
  final String note;

  const DeviceNoteRow({super.key, required this.note});

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: Insets.sm),
      child: Center(
        child: Semantics(
          label: note,
          excludeSemantics: true,
          child: DecoratedBox(
            decoration: ShapeDecoration(
              color: context.tokens.panelFill,
              shape: StadiumBorder(
                side: BorderSide(color: context.tokens.hairline),
              ),
            ),
            child: Padding(
              padding: const EdgeInsets.symmetric(
                horizontal: Insets.md,
                vertical: Insets.sm,
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    Icons.phonelink_lock_rounded,
                    size: 16,
                    color: context.colors.onSurfaceVariant,
                  ),
                  const SizedBox(width: Insets.sm),
                  Flexible(
                    child: Text(
                      note,
                      textAlign: TextAlign.center,
                      style: context.text.bodySmall?.copyWith(
                        color: context.colors.onSurfaceVariant,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
