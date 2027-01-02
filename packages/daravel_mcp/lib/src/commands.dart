import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:dartisan_cli/dartisan_cli.dart';

import 'setup.dart';
import 'stdio_transport.dart';

/// The `dartisan` commands of `daravel_mcp`, for `bootstrap/commands.dart`:
///
/// ```dart
/// import 'package:daravel_mcp/commands.dart';
///
/// final List<CommandFactory> commands = [...mcpAppCommands];
/// ```
const List<CommandFactory> mcpAppCommands = [McpAppCommand.new];

/// `mcp:app [name]`: one of the application's MCP servers
/// (`withMcp(servers:)`) over stdio, for a local client such as Claude
/// Desktop, as Laravel MCP's `Mcp::local`. Not to be confused with
/// `mcp:serve`, which gives coding agents the project's routes and
/// schema.
///
/// stdout carries only protocol messages; the application's output goes to
/// stderr.
final class McpAppCommand extends DaravelCommand {
  /// The `dartisan mcp:app` command.
  McpAppCommand(super.createApp) {
    argParser.addOption(
      'user',
      valueHelp: 'id',
      help:
          'Authenticate every message as the user with this id (Auth.user(), '
          'Gate), through the default guard\'s user provider. An id nobody '
          'has is an error.',
    );
  }

  @override
  String get name => 'mcp:app';

  @override
  String get description =>
      "Serve one of the application's MCP servers over stdio.";

  @override
  String get invocation => 'dartisan mcp:app [name]';

  @override
  Future<int> run() {
    final protocol = stdout;
    final rest = argResults!.rest;
    if (rest.length > 1) {
      usageException('Name one server at most.');
    }
    final requested = rest.isEmpty ? null : rest.single;
    final userId = argResults!['user'] as String?;
    return IOOverrides.runZoned(
      () => runZoned(
        () => withApp((app) async {
          final registry = app.container.tryMake<McpServers>();
          final servers = registry?.all ?? const [];
          if (servers.isEmpty) {
            stderr.writeln(
              'mcp:app: no MCP server is registered: add '
              'withMcp(servers: [...]) to bootstrap/app.dart.',
            );
            return 1;
          }
          final server = requested == null
              ? (servers.length == 1 ? servers.single : null)
              : registry!.named(requested);
          if (server == null) {
            stderr.writeln(
              requested == null
                  ? 'mcp:app: name one of the servers: '
                        '${servers.map((s) => s.name).join(', ')}.'
                  : 'mcp:app: no MCP server is named "$requested" '
                        '(${servers.map((s) => s.name).join(', ')}).',
            );
            return 1;
          }
          // Never null: a message of a user who is gone is not one of a guest.
          Future<Authenticatable> user() async =>
              await Auth.onceUsingId<Authenticatable>(userId!) ??
              (throw StateError(
                'The default guard has no user with the id "$userId".',
              ));
          if (userId != null) {
            try {
              await app.container.runScoped('request', (_) => user());
            } on StateError catch (error) {
              stderr.writeln('mcp:app: ${error.message}');
              return 1;
            }
          }
          stderr.writeln(
            '[mcp] ${server.name} ${server.version} on stdio (JSON-RPC 2.0).',
          );
          await McpStdioRunner(
            server,
            actingAs: userId == null ? null : user,
          ).serve(stdin, protocol);
          return 0;
        }),
        zoneSpecification: ZoneSpecification(
          print: (self, parent, zone, line) => stderr.writeln(line),
        ),
      ),
      stdout: () => stderr,
    );
  }
}
