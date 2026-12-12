import 'package:flutter/material.dart';

import '../../state/history_store.dart';

/// History failures are reported without preventing album previews.
Future<bool> historyAction(
  BuildContext context,
  Future<bool> Function() action,
) async {
  final messenger = ScaffoldMessenger.maybeOf(context);
  try {
    return await action();
  } on HistoryFailure catch (error) {
    if (messenger != null && messenger.mounted) {
      messenger.showSnackBar(SnackBar(content: Text(error.message)));
    }
    return false;
  }
}
