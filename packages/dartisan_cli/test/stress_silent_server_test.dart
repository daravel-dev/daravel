import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dartisan_cli/dartisan_cli.dart';
import 'package:test/test.dart';

/// `test:stress` against an application that stops answering, or answers what
/// a probe does not expect: the command ends and says so.
void main() {
  const limit = Duration(milliseconds: 300);

  /// A server that sends [answer] to each request and then nothing more, the
  /// connection left open.
  Future<Uri> silent(String answer) async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final open = <Socket>[];
    server.listen((socket) {
      open.add(socket);
      socket.listen(
        (_) => answer.isEmpty ? null : socket.write(answer),
        onError: (Object _) {},
      );
      unawaited(socket.done.then<void>((_) {}, onError: (Object _) {}));
    });
    addTearDown(() async {
      for (final socket in open) {
        socket.destroy();
      }
      await server.close();
    });
    return Uri.parse('http://127.0.0.1:${server.port}');
  }

  /// An application that answers [register] when somebody registers, and 404
  /// to all else.
  Future<Uri> registering(List<int> register) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      await request.drain<void>();
      final found = request.uri.path == '/api/auth/register';
      request.response.statusCode = found ? 200 : 404;
      request.response.add(found ? register : [0xFF, 0xFE]);
      await request.response.close();
    });
    addTearDown(() => server.close(force: true));
    return Uri.parse('http://127.0.0.1:${server.port}');
  }

  const scenario = StressScenario(name: 'x', description: '', path: '/');

  for (final (what, answer) in const [
    ('the head of an answer', ''),
    ('its body', 'HTTP/1.1 200 OK\r\nContent-Length: 100\r\n\r\nhalf'),
  ]) {
    test('a round ends when $what does not come', () async {
      final round = await runStressRound(
        await silent(answer),
        scenario,
        requests: 3,
        concurrency: 1,
        timeout: limit,
      ).timeout(const Duration(seconds: 20));
      expect(round.statuses, {0: 3});
    });

    test('and so does the look for scenarios', () async {
      await expectLater(
        discoverScenarios(
          await silent(answer),
          timeout: limit,
        ).timeout(const Duration(seconds: 20)),
        throwsA(
          isA<TimeoutException>().having(
            (e) => e.message,
            'message',
            contains('/up'),
          ),
        ),
      );
    });
  }

  test('a body that is slow and does come is an answer', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      request.response.bufferOutput = false;
      for (var i = 0; i < 6; i++) {
        request.response.write('part');
        await request.response.flush();
        await Future<void>.delayed(const Duration(milliseconds: 200));
      }
      await request.response.close();
    });
    addTearDown(() => server.close(force: true));
    final round = await runStressRound(
      Uri.parse('http://127.0.0.1:${server.port}'),
      scenario,
      requests: 1,
      concurrency: 1,
      timeout: const Duration(seconds: 1),
    );
    expect(round.statuses, {200: 1});
  });

  for (final (what, body) in [
    ('a page', utf8.encode('<html>ok</html>')),
    ('a list', utf8.encode('[]')),
    ('nothing', <int>[]),
    ('bytes that are no text', [0xFF, 0xFE]),
  ]) {
    test(
      'a register route that answers $what leaves out auth_me only',
      () async {
        final (scenarios, notes) = await discoverScenarios(
          await registering(body),
        );
        expect([for (final s in scenarios) s.name], ['not_found']);
        expect(notes, [startsWith('auth_me skipped: ')]);
      },
    );
  }

  test('a failure counts the unexpected statuses beside an expected 503', () {
    List<String> failures(Map<int, int> statuses) => stressFailures([
      StressResult(
        const StressScenario(
          name: 'down',
          description: '',
          path: '/',
          expected: {503},
        ),
        [
          StressRound(
            elapsed: const Duration(seconds: 1),
            latenciesUs: List.filled(3, 1000),
            statuses: statuses,
          ),
        ],
      ),
    ]);
    expect(
      failures({503: 2, 404: 1}),
      contains('down: 1 unexpected statuses (expected 503)'),
    );
    expect(
      failures({503: 1, 404: 2, 500: 1}),
      contains('down: 2 unexpected statuses (expected 503)'),
    );
    expect(failures({503: 3}).join(), isNot(contains('unexpected')));
  });
}
