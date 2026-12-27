import 'dart:io';

import 'package:daravel/daravel.dart';

import '../bootstrap/app.dart';

/// HTTP server: `dart run bin/server.dart` (or the AOT bundle of
/// `dart build cli -t bin/server.dart`). The MCP endpoints are
/// `/mcp/public` (stateless, no authentication) and `/mcp` (a personal
/// access token).
Future<void> main(List<String> args) async {
  exitCode = await Application.serveWith(createApp, arguments: args);
}
