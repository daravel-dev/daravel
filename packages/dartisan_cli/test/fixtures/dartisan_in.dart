import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:dartisan_cli/dartisan_cli.dart';

/// A project's `bin/dartisan.dart`, for serve_lifecycle_test.dart:
///
///     dartisan_in <project> <command> [<arguments>]
///
/// runs the command in the directory `<project>`, and leaves the process
/// as the project's `bin/dartisan.dart` leaves it: with `exitCode` set and
/// no call to `exit`, so the process ends only once nothing keeps it.
Future<void> main(List<String> args) async {
  Directory.current = args.first;
  exitCode = await DartisanRunner(Application.configure(basePath: '.').create)
      .execute(args.sublist(1));
}
