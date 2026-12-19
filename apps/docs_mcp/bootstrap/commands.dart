import 'package:daravel_mcp/commands.dart';
import 'package:dartisan_cli/dartisan_cli.dart';

// <dartisan:imports>
// </dartisan:imports>

/// Console command registry: `mcp:app daravel-docs` (daravel_mcp) serves
/// the guide over stdio.
final List<CommandFactory> commands = <CommandFactory>[
  ...mcpAppCommands,
  // <dartisan:entries>
  // </dartisan:entries>
];
