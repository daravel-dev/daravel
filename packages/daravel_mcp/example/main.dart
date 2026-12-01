import 'dart:convert';

import 'package:daravel/daravel.dart';
import 'package:daravel_mcp/daravel_mcp.dart';

/// A tool whose arguments are validated by Daravel rules.
final class ConvertTemperature extends McpServerTool {
  @override
  String get name => 'convert_temperature';

  @override
  String get description => 'Converts degrees Celsius to Fahrenheit.';

  @override
  Map<String, Object> get rules => const {
    'celsius': 'required|numeric|between:-273,1000',
  };

  @override
  McpToolAnnotations get annotations =>
      const McpToolAnnotations(readOnlyHint: true, idempotentHint: true);

  @override
  Object? handle(ValidatedData input, McpContext context) {
    final celsius = input.decimal('celsius');
    return {'celsius': celsius, 'fahrenheit': celsius * 9 / 5 + 32};
  }
}

final McpServerDefinition weather = McpServerDefinition(
  name: 'weather',
  instructions: 'Converts temperatures.',
  tools: [ConvertTemperature()],
);

/// Builds an application serving [weather] at `/mcp` (Streamable HTTP)
/// and for `dartisan mcp:app` (stdio), then answers three messages
/// without a network: the JSON-RPC a client would send.
Future<void> main() async {
  final app = Application.configure(basePath: '.')
      .withEnv({'APP_ENV': 'local', 'DB_DATABASE': ':memory:'})
      .withLogLevel(LogLevel.warning)
      .withMcp(servers: [weather])
      .withRouting(api: (router) => router.mcp('/mcp', server: weather))
      .create();
  await app.boot();
  final session = McpSession.fresh(weather);
  Future<void> send(Map<String, Object?> message) async {
    final answers = await app.run(
      () => weather.handleMessage(message, McpExchange(session: session)),
    );
    for (final answer in answers) {
      print(const JsonEncoder.withIndent('  ').convert(answer));
    }
  }

  await send({
    'jsonrpc': '2.0',
    'id': 1,
    'method': 'initialize',
    'params': {'protocolVersion': '2025-11-25'},
  });
  await send({
    'jsonrpc': '2.0',
    'id': 2,
    'method': 'tools/call',
    'params': {
      'name': 'convert_temperature',
      'arguments': {'celsius': 30},
    },
  });
  await send({
    'jsonrpc': '2.0',
    'id': 3,
    'method': 'tools/call',
    'params': {
      'name': 'convert_temperature',
      'arguments': {'celsius': 'hot'},
    },
  });
  await app.shutdown();
}
