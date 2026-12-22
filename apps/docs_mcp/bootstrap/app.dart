import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_mcp/daravel_mcp.dart';
import 'package:docs_mcp/build_info.dart';
import 'package:docs_mcp/mcp/docs_server.dart';

import '../routes/web.dart';

/// Detects the application's base path when run from the repository root
/// or the package folder.
String resolveBasePath() {
  final current = Directory.current.path;
  final sep = Platform.pathSeparator;
  final candidate = Directory('$current${sep}apps${sep}docs_mcp');
  return candidate.existsSync() ? candidate.path : current;
}

/// The settings this server has unless the environment or `.env` gives
/// them: port 8080, small request bodies (64 KiB), no queue (no job is
/// dispatched), one hashing isolate (nothing is hashed) and no database
/// file (nothing is stored; SQLite in memory answers the readiness check
/// and `doctor`).
const Map<String, String> docsMcpDefaults = {
  'APP_PORT': '8080',
  'HTTP_MAX_BODY': '65536',
  'MCP_MAX_BODY': '65536',
  'QUEUE_CONNECTION': 'memory',
  'HASH_CONCURRENCY': '1',
  'DB_CONNECTION': 'sqlite',
  'DB_DATABASE': ':memory:',
};

/// The [docsMcpDefaults] that neither the process environment nor the
/// `.env` files under [basePath] set, as overrides for [createApp].
/// `APP_PORT` is left out when `PORT` is set (a container platform's).
Future<Map<String, String>> missingDefaults({String? basePath}) async {
  final env = await Env.load(
    basePath: basePath ?? resolveBasePath(),
    decrypt: (contents, key) => EnvironmentEncrypter(key).decrypt(contents),
  );
  final dbSet = env.has('DB_CONNECTION') || env.has('DB_URL');
  // The server definition (including its schemas) precedes app boot.
  return {
    'DOCS_MCP_VERSIONS_DIR': ?env.maybeString('DOCS_MCP_VERSIONS_DIR'),
    for (final MapEntry(:key, :value) in docsMcpDefaults.entries)
      if (!env.has(key) &&
          !(key == 'APP_PORT' && env.has('PORT')) &&
          !(key.startsWith('DB_') && dbSet))
        key: value,
  };
}

/// The rate-limit key of the client at [ip]: an IPv4 address itself (also
/// when written as IPv6, `::ffff:192.0.2.1`), an IPv6 address by its /64
/// prefix, since one subscriber usually holds a whole /64 and could
/// otherwise take a new limit with every address of it.
String clientKey(String ip) {
  final address = InternetAddress.tryParse(ip);
  if (address == null || address.type != InternetAddressType.IPv6) {
    return ip;
  }
  final raw = address.rawAddress;
  final mapped =
      raw.take(10).every((byte) => byte == 0) &&
      raw[10] == 0xff &&
      raw[11] == 0xff;
  if (mapped) {
    return raw.skip(12).join('.');
  }
  final groups = [
    for (var i = 0; i < 8; i += 2)
      ((raw[i] << 8) | raw[i + 1]).toRadixString(16),
  ];
  return '${groups.join(':')}::/64';
}

/// Builds the unbooted application: `bin/server.dart`, `bin/dartisan.dart`
/// and every worker isolate of `APP_ISOLATES=N` call it.
Application createApp({
  String? basePath,
  Map<String, String>? env,
  BuildInfo build = buildInfo,
}) {
  const key = 'DOCS_MCP_VERSIONS_DIR';
  final docs = docsServer(
    versionsDir: env?[key] ?? Platform.environment[key],
    build: build,
  );
  return Application.configure(basePath: basePath ?? resolveBasePath())
      .withEnv(env ?? const <String, String>{})
      .withConfig<DocsMcpConfig>(DocsMcpConfig.fromEnv)
      .withRateLimits((limiter) {
        limiter.define(
          'docs',
          (request) =>
              Limit.perMinute(Config.section<DocsMcpConfig>().rateLimit)
                  .by(clientKey(request.ip)),
        );
      })
      .withMcp(servers: [docs])
      .withMiddleware((middleware) {
        middleware.use(<Middleware>[
          // cloudflared runs on the same host: the client is the last
          // address it adds to X-Forwarded-For.
          TrustProxiesMiddleware(proxies: const ['127.0.0.1', '::1']),
          const RequestIdMiddleware(),
          const SecurityHeadersMiddleware(),
        ]);
      })
      .withRouting(
        web: (router) => registerRoutes(router, docs, build),
        health: '/up',
      )
      .create();
}

/// The server's own setting: `DOCS_MCP_RATE_LIMIT` requests a minute per
/// client ([clientKey]) on `/mcp`.
final class DocsMcpConfig implements ConfigSection {
  /// [rateLimit] requests a minute.
  const DocsMcpConfig({this.rateLimit = 120});

  /// From `DOCS_MCP_RATE_LIMIT`.
  factory DocsMcpConfig.fromEnv(Env env) =>
      DocsMcpConfig(rateLimit: env.integer('DOCS_MCP_RATE_LIMIT', 120));

  /// Requests a minute per client address on `/mcp`.
  final int rateLimit;

  @override
  String get key => 'docs_mcp';

  @override
  Map<String, Object?> toMap() => {'rate_limit': rateLimit};
}
