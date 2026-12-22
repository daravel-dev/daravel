import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:dartisan_cli/dartisan_cli.dart';

/// The CLI of the project in the current directory, for
/// `api_breaking_command_test.dart`: one route, `GET /api/users`.
Future<void> main(List<String> args) async {
  exitCode = await DartisanRunner(
    () =>
        Application.configure(basePath: Directory.current.path)
            .withLogLevel(LogLevel.error)
            .withRouting(
              api: (r) =>
                  r.get('/users', (_) => const <String, Object?>{}).returns(
                    const {'type': 'object', 'properties': <String, Object?>{}},
                  ),
              health: null,
            )
            .create(),
  ).execute(args);
}
