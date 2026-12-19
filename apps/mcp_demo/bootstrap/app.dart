import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_mcp/daravel_mcp.dart';
import 'package:mcp_demo/app/models/user.dart';
import 'package:mcp_demo/mcp/knowledge_server.dart';
import 'package:mcp_demo/mcp/workspace_server.dart';

import '../routes/web.dart';
import 'migrations.dart';
import 'models.dart';
import 'policies.dart';
import 'seeders.dart';

/// Detects the application's base path when run from the repository root
/// or the package folder.
String _resolveBasePath() {
  final current = Directory.current.path;
  final sep = Platform.pathSeparator;
  final candidate = Directory('$current${sep}apps${sep}mcp_demo');
  return candidate.existsSync() ? candidate.path : current;
}

/// Builds the unbooted application: `bin/server.dart` and every worker
/// isolate of `serve --isolates=N` call it (each builds its own server
/// definitions; the sessions live in the shared `process` cache store).
Application createApp({String? basePath, Map<String, String>? env}) {
  final knowledge = knowledgeServer();
  final workspace = workspaceServer();
  return Application.configure(basePath: basePath ?? _resolveBasePath())
      .withEnv(env ?? const <String, String>{})
      .withMigrations(migrations)
      .withSeeders(seeders)
      .withModels(models)
      .withPolicies(registerPolicies)
      .withAuth((auth) {
        auth.token<User>('token', ModelUserProvider<User>(User.definition));
      })
      .withRateLimits((limiter) {
        limiter.define('mcp', (request) async {
          final perMinute = Config.section<McpDemoConfig>().rateLimit;
          final member = await Auth.id();
          return Limit.perMinute(perMinute).by('${member ?? request.ip}');
        });
      })
      .withConfig<McpDemoConfig>(McpDemoConfig.fromEnv)
      .withMcp(servers: [knowledge, workspace])
      .withMiddleware((middleware) {
        middleware.use(const <Middleware>[
          RequestIdMiddleware(),
          SecurityHeadersMiddleware(),
        ]);
      })
      .withRouting(
        web: (router) =>
            registerRoutes(router, knowledge: knowledge, workspace: workspace),
        health: '/up',
      )
      .create();
}

/// The demo's own setting: `MCP_RATE_LIMIT` requests a minute per member.
final class McpDemoConfig implements ConfigSection {
  /// [rateLimit] requests a minute.
  const McpDemoConfig({this.rateLimit = 120});

  /// From `MCP_RATE_LIMIT`.
  factory McpDemoConfig.fromEnv(Env env) =>
      McpDemoConfig(rateLimit: env.integer('MCP_RATE_LIMIT', 120));

  /// Requests a minute per member on `/mcp`.
  final int rateLimit;

  @override
  String get key => 'mcp_demo';

  @override
  Map<String, Object?> toMap() => {'rate_limit': rateLimit};
}
