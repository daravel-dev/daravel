import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:daravel_bench/start_times.dart';

/// Plain `dart:io` server answering `GET /ping` with `pong`: the reference
/// for the framework overhead of scenario 1 (BLUEPRINT_V2 §10.2: ≤ 25%).
/// Runs `APP_ISOLATES` isolates sharing the port, like Daravel's supervisor.
///
/// `--starts <server> [cpus]` serves nothing: it measures the start of that
/// server ([measureStarts]) and prints it as JSON. `bench.dart` has it done
/// here, by a small program: a process begins as a copy of the one that
/// starts it, which takes the longer the more memory that one holds (1.8 ms
/// for 100 MB), and `dart run` holds hundreds.
Future<void> main(List<String> args) async {
  final port = int.parse(Platform.environment['APP_PORT'] ?? '8000');
  if (args case ['--starts', final server, ...final cpus]) {
    final times = await measureStarts(
      server,
      Platform.environment,
      port,
      cpus: cpus.firstOrNull,
    );
    stdout.writeln(jsonEncode(startTimesJson(times)));
    return;
  }
  final isolates = int.parse(Platform.environment['APP_ISOLATES'] ?? '1');
  for (var i = 1; i < isolates; i++) {
    await Isolate.spawn(_serve, port);
  }
  await _serve(port);
}

Future<void> _serve(int port) async {
  final server = await HttpServer.bind(
    InternetAddress.loopbackIPv4,
    port,
    shared: true,
  );
  await for (final request in server) {
    final response = request.response;
    if (request.uri.path == '/ping' || request.uri.path == '/up') {
      response.headers.contentType = ContentType.text;
      response.write('pong');
    } else {
      response.statusCode = HttpStatus.notFound;
    }
    await response.close();
  }
}
