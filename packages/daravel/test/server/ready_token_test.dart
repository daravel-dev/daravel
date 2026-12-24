@TestOn('!windows')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../support/compiled_program.dart';
import '../support/temp_directory.dart';
import 'support/free_port.dart';

/// The `/up/ready` that `withRouting` adds, in a real child of
/// `APP_PROCESSES` (fixtures/ready_child_server.dart): it answers with the
/// token of its generation whatever its status is, so the supervisor knows a
/// child that is not ready from another server on its port.
void main() {
  const header = 'x-daravel-process-token';

  test(
    'the readiness of a child carries its token when it answers 503',
    timeout: const Timeout(Duration(minutes: 4)),
    () async {
      final directory = await Directory.systemTemp.createTemp('daravel_ready_');
      addTearDown(() => deleteTempDirectory(directory));
      final program = await compileProgram(
        p.join('test', 'server', 'fixtures', 'ready_child_server.dart'),
        directory,
      );
      final port = await freePort();
      final child = await Process.start(
        Platform.resolvedExecutable,
        [program],
        environment: {
          'SERVED_DIRECTORY': directory.path,
          'APP_HOST': '127.0.0.1',
          'APP_PORT': '$port',
          'APP_PROCESSES': '1',
          'DARAVEL_PROCESS_INDEX': '0',
          'DARAVEL_PROCESS_COUNT': '1',
          'DARAVEL_PROCESS_TOKEN': 'the-token',
        },
      );
      final output = StringBuffer();
      for (final stream in [child.stdout, child.stderr]) {
        stream.transform(utf8.decoder).listen(output.write);
      }
      int? code;
      unawaited(child.exitCode.then((value) => code = value));
      addTearDown(() async {
        if (code == null) {
          child.kill(ProcessSignal.sigkill);
          await child.exitCode.timeout(const Duration(seconds: 20));
        }
      });

      final client = HttpClient()..findProxy = (_) => 'DIRECT';
      addTearDown(() => client.close(force: true));
      Future<({int status, String body, String? token})> get(
        String path, {
        String? token,
      }) async {
        final request = await client.get('127.0.0.1', port, path);
        if (token != null) {
          request.headers.set(header, token);
        }
        final response = await request.close();
        return (
          status: response.statusCode,
          body: await utf8.decodeStream(response),
          token: response.headers.value(header),
        );
      }

      /// Asks until the readiness says [text]: a result is kept for a moment.
      Future<({int status, String body, String? token})> ready(
        String text,
      ) async {
        final waited = Stopwatch()..start();
        var last = '';
        while (code == null && waited.elapsed < const Duration(minutes: 1)) {
          try {
            final answer = await get('/up/ready', token: 'the-token');
            if (answer.body.contains(text)) {
              return answer;
            }
            last = answer.body;
          } on OSError catch (error) {
            // No IOException: macOS says so of a connection that was reset.
            last = '$error';
          } on IOException catch (error) {
            last = '$error';
          }
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
        fail('no "$text", last: $last, exit code $code:\n$output');
      }

      final ok = await ready('"ok"');
      expect((ok.status, ok.token), (200, 'the-token'));

      await get('/failing');
      final failing = await ready('"failing"');
      expect((failing.status, failing.token), (503, 'the-token'));
      // Only for who knows it already.
      expect((await get('/up/ready')).token, isNull);
      expect((await get('/up/ready', token: 'another')).token, isNull);

      await get('/memory');
      final memory = await ready('"memory"');
      expect((memory.status, memory.token), (503, 'the-token'));

      child.kill(ProcessSignal.sigterm);
      final draining = await ready('"draining"');
      expect((draining.status, draining.token), (503, 'the-token'));
      expect(await child.exitCode.timeout(const Duration(seconds: 40)), 0);
    },
  );
}
