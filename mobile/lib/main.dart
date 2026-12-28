import 'package:flutter/material.dart';

import 'app.dart';
import 'app_scope.dart';
import 'services/quest_live_scanner.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final onQuest = await const QuestCameraChannel().isQuest();
  runApp(
    JamScanApp(dependencies: onQuest ? AppDependencies(onQuest: true) : null),
  );
}
