import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:storm_app/app.dart';

/// The server of the storm (`--seed`: create and fill the tables, then exit).
Future<void> main(List<String> args) async {
  if (args.contains('--seed')) {
    final app = createStormApp();
    await app.boot();
    await seedStorm(app);
    await app.shutdown();
    exit(0);
  }
  exitCode = await Application.serveWith(createStormApp);
}
