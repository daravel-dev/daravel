import 'dart:convert';

import 'package:test/test.dart';

import 'support/raw_exchange.dart';
import 'support/write_outcome_process.dart';

/// An application served the way a project serves it: by
/// `Application.serveWith` from the `main` of a process of its own
/// (support/served_app_server.dart). What its metrics and its log say is
/// read from outside, as an operator reads them.

/// The ceiling of every wait for something that must happen.
const Duration ceiling = Duration(seconds: 20);

const String script = 'test/http/support/served_app_server.dart';

/// The records the server logged (JSON lines on its output).
List<Map<String, Object?>> records(ServerProcess server) => [
  for (final line in server.output)
    if (line.startsWith('{')) jsonDecode(line) as Map<String, Object?>,
];

/// Waits until [server] has logged [count] records that [match].
Future<List<Map<String, Object?>>> logged(
  ServerProcess server,
  bool Function(Map<String, Object?> record) match, {
  int count = 1,
}) async {
  final deadline = DateTime.now().add(ceiling);
  while (true) {
    final found = records(server).where(match).toList();
    if (found.length >= count) {
      return found;
    }
    if (DateTime.now().isAfter(deadline)) {
      fail('the server did not log it; it logged: ${server.output}');
    }
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

Future<String> metrics(int port) async =>
    utf8.decode((await exchange(port, 'GET /metrics')).body);

void main() {
  group('one isolate:', () {
    ServerProcess? process;
    late ServerProcess server;

    setUpAll(() async {
      server = process = await ServerProcess.start(
        script: script,
        givenPort: true,
      );
    });

    tearDownAll(() async => process?.dispose());

    test('a response that cannot be written whole is counted in /metrics '
        'and logged once, and the server answers the next request', () async {
      final answer = await exchange(
        server.port,
        'GET /short',
        untilClosed: true,
      );
      expect(answer.timedOut, isFalse, reason: '$answer');
      expect(answer.closed, isTrue);
      final warnings = await logged(
        server,
        (record) =>
            '${record['message']}'.startsWith('Failed to write response'),
      );
      expect(warnings, hasLength(1));
      expect(warnings.single['level'], 'warning');
      expect(
        await metrics(server.port),
        contains('http_response_write_failures_total{worker="main"} 1'),
      );
      final next = await exchange(server.port, 'GET /ok');
      expect(utf8.decode(next.body), 'ok main');
    });

    test('the server stops when told, with code 0 and an empty error '
        'output', () async {
      expect(server.running, isTrue, reason: '${server.errorOutput}');
      expect((await exchange(server.port, 'GET /__stop')).status, 200);
      expect(await server.ended(), 0, reason: '${server.errorOutput}');
      expect('${server.errorOutput}', isEmpty);
    });
  });
}
