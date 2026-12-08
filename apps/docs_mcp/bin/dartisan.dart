import 'dart:io';

import 'package:dartisan_cli/dartisan_cli.dart';

import '../bootstrap/app.dart';
import '../bootstrap/commands.dart';

/// Dartisan CLI runner: `dart run bin/dartisan.dart <command>`, including
/// `doctor --production` and `mcp:app daravel-docs` (the guide over stdio).
Future<void> main(List<String> args) async {
  final defaults = await missingDefaults();
  exitCode = await DartisanRunner(
    () => createApp(env: defaults),
    commands: commands,
  ).execute(args);
}
