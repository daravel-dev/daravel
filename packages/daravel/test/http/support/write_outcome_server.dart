import 'dart:io';

import 'write_outcome_app.dart';

/// [WriteOutcomeApp] served from a process of its own, its server started
/// from `main` as `Application.serve` starts one. Prints `PORT <port>`
/// once listening and serves until `GET /__stop`; then the process ends,
/// with code 0.
Future<void> main() async {
  final served = await WriteOutcomeApp.start();
  stdout.writeln('PORT ${served.port}');
  await served.engine.done;
  await served.stop();
}
