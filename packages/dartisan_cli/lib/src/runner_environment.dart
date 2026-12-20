import 'dart:collection' show UnmodifiableMapView;
import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:meta/meta.dart';

/// Set by the `dartisanMcpLauncher` launcher in the environment of the
/// `mcp:serve` it starts: the lock file of the build that server runs from.
/// `mcp:serve` takes a shared lock on it as it starts and holds it for as
/// long as it runs, so a later build keeps that build even when the
/// launcher ends first (the launcher's own lock ends with it). A launcher
/// ended before the server took its lock leaves the build unheld.
@internal
const String mcpBuildLockVariable = 'DARTISAN_MCP_BUILD_LOCK';

/// The environment each runner was given in place of the process's own
/// (tests), by runner.
final Expando<Map<String, String>> _given = Expando('runner environment');

/// Makes [environment] the one [runner] gives [runnerEnvironment]: the
/// `environment:` of `DartisanRunner`.
@internal
void giveRunnerEnvironment(
  CommandRunner<int> runner,
  Map<String, String> environment,
) => _given[runner] = UnmodifiableMapView(environment);

/// Where [runner] reads `mcpRunCommandVariable` and `DARAVEL_DEBUG` and
/// `mcp:serve` reads
/// [mcpBuildLockVariable]: a read-only view of the environment the runner
/// was given, else the process's own. Other settings come from the
/// process's environment.
@internal
Map<String, String> runnerEnvironment(CommandRunner<int>? runner) =>
    (runner == null ? null : _given[runner]) ?? Platform.environment;
