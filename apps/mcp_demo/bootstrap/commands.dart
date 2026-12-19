import 'package:daravel_mcp/commands.dart';
import 'package:dartisan_cli/dartisan_cli.dart';
// <dartisan:imports>
import 'package:mcp_demo/app/console/demo_token_command.dart';

// </dartisan:imports>

/// Console command registry: `mcp:app` (daravel_mcp) and the demo's own.
final List<CommandFactory> commands = <CommandFactory>[
  ...mcpAppCommands,
  // <dartisan:entries>
  DemoTokenCommand.new,
  // </dartisan:entries>
];
