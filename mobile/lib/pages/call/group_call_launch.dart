import 'package:flutter/material.dart';

import '../../controllers/call/group_call_controller.dart';
import 'group_call_page.dart';

/// Opens the call screen for the call in [group]: goes back to it if we are
/// already in it, joins the call going there, or starts one. Returns a message
/// to show if it couldn't.
Future<String?> openGroupCall(
  BuildContext context,
  String group,
  String name,
) async {
  final calls = GroupCallController.instance;
  if (calls == null) return null;
  final navigator = Navigator.of(context);
  navigator.push(GroupCallPage.route(calls));
  // Already in it: the screen is all that was needed.
  if (calls.isShowing && calls.groupId == group.toLowerCase()) return null;
  return calls.activeCallIn(group) != null
      ? await calls.joinIn(group, name)
      : await calls.start(group, name);
}
