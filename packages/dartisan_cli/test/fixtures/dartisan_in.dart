import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:dartisan_cli/dartisan_cli.dart';

/// A project's `bin/dartisan.dart`, for serve_lifecycle_test.dart, which
/// starts it in the project's directory:
///
///     dartisan_in <command> [<arguments>]
///
/// It leaves the process as the project's `bin/dartisan.dart` leaves it:
/// with `exitCode` set and no call to `exit`, so the process ends only once
/// nothing keeps it.
Future<void> main(List<String> args) async {
  exitCode = await DartisanRunner(Application.configure(basePath: '.').create)
      .execute(args);
}
