import 'dart:io';

import 'package:daravel/daravel.dart';

import '../bootstrap/app.dart';

/// HTTP server: `dart run bin/server.dart` (or the AOT bundle of
/// `dart build cli -t bin/server.dart`). The MCP endpoint is `/mcp`; it
/// listens on 127.0.0.1:8080 unless `APP_HOST` and `APP_PORT` say
/// otherwise.
Future<void> main(List<String> args) async {
  final defaults = await missingDefaults();
  exitCode = await Application.serveWith(
    () => createApp(env: defaults),
    arguments: args,
  );
}
