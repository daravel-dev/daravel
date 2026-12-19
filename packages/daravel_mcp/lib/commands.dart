/// The `dartisan` commands of `daravel_mcp`, for
/// `bootstrap/commands.dart` (what `dartisan pub:add mcp` writes):
///
/// ```dart
/// import 'package:daravel_mcp/commands.dart';
///
/// final List<CommandFactory> commands = [...mcpAppCommands];
/// ```
///
/// A library of its own, so the server does not compile the CLI, and so a
/// file importing it next to `package:dartisan_cli` sees only the command
/// list.
library;

export 'src/commands.dart' show McpAppCommand, mcpAppCommands;
