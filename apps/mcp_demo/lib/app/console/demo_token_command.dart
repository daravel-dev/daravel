import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:dartisan_cli/dartisan_cli.dart';

import '../models/user.dart';

/// `demo:token <email>`: issues a personal access token for the workspace
/// server (`Authorization: Bearer <token>` on `/mcp`).
final class DemoTokenCommand extends DaravelCommand {
  /// The `dartisan demo:token` command.
  DemoTokenCommand(super.createApp);

  @override
  String get name => 'demo:token';

  @override
  String get description =>
      'Issue a personal access token for the MCP workspace server.';

  @override
  String get invocation => 'dartisan demo:token <email>';

  @override
  Future<int> run() {
    final rest = argResults!.rest;
    if (rest.length != 1) {
      usageException('Give the email of a member (ana@example.com).');
    }
    return withApp((app) async {
      final user = await User.where('email', rest.single).first();
      if (user == null) {
        stderr.writeln('No member has the email ${rest.single}.');
        return 1;
      }
      final token = await Auth.issueToken(user, 'mcp-demo');
      stdout.writeln(token.plainTextToken);
      return 0;
    });
  }
}
