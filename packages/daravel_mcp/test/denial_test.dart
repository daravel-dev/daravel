import 'package:daravel/daravel.dart';
import 'package:daravel_mcp/daravel_mcp.dart';
import 'package:daravel_mcp/testing.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:test/test.dart';

import 'support.dart';

Never _closed() =>
    throw AuthorizationException.withStatus(503, 'Come back later.');

final class ClosedTool extends McpServerTool {
  @override
  String get name => 'closed';

  @override
  String get description => 'Refuses.';

  @override
  Object? handle(ValidatedData input, McpContext context) => _closed();
}

final class ClosedDoc extends McpServerResource {
  @override
  String get uri => 'docs://closed';

  @override
  String get name => 'closed';

  @override
  Object? read(McpContext context) => _closed();
}

final class ClosedPrompt extends McpServerPrompt {
  @override
  String get name => 'closed';

  @override
  Object? handle(ValidatedData arguments, McpContext context) => _closed();
}

/// A denial is an answer whatever its status, as over HTTP: the client reads
/// its message, and the log has no failure of the server.
void main() {
  test('a denial of 500 or more is told, and not logged', () async {
    final app = buildApp(
      server: McpServerDefinition(
        name: 'test',
        version: '1.0.0',
        tools: [ClosedTool(), Exploding()],
        resources: [ClosedDoc()],
        prompts: [ClosedPrompt()],
      ),
    );
    await app.boot();
    addTearDown(app.shutdown);
    final log = MemoryHandler();
    app.container.instance<Logger>(Logger(handlers: [log]));
    final mcp = McpTestClient(TestClient(app));
    await mcp.initialize();

    (await mcp.callTool('closed')).assertTextContains('Come back later.');
    for (final (method, params) in [
      ('resources/read', {'uri': 'docs://closed'}),
      ('prompts/get', {'name': 'closed'}),
    ]) {
      (await mcp.request(
        method,
        params,
      )).assertError(McpErrorCode.invalidParams);
    }
    expect(log.records, isEmpty);
    // A failure still is one.
    await mcp.callTool('explode');
    expect(log.records, hasLength(1));
  });
}
