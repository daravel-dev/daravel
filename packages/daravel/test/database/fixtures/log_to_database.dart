import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';

/// Keeps the lines, and writes them to the table `log_lines` when it closes.
final class _DatabaseLog implements LogHandler {
  _DatabaseLog(this.then);

  /// What it does once they are written.
  final String then;

  final List<String> _lines = [];

  @override
  void handle(LogRecord record) => _lines.add(record.message);

  @override
  Future<void> close() async {
    for (final line in _lines) {
      await DB.table('log_lines').insert({'line': line});
    }
    switch (then) {
      case 'fails':
        throw StateError('the log handler failed');
      case 'hangs':
        await Completer<void>().future;
      case 'waits for a query':
        await DB.select('select pg_sleep(600)');
    }
  }
}

final class _Fails extends ServiceProvider {
  @override
  Future<void> shutdown(Container container) =>
      throw StateError('the provider failed');
}

/// An application with a log handler that writes to its database, which is
/// used, logs and shuts down. Prints how the shutdown ended, and after how
/// many milliseconds.
Future<void> main(List<String> args) async {
  final [env, then, provider] = args;
  final app = Application.configure(basePath: Directory.systemTemp.path)
      .withEnv({
        'APP_ENV': 'testing',
        'LOG_CHANNEL': 'null',
        for (final MapEntry(:key, :value)
            in (jsonDecode(env) as Map<String, Object?>).entries)
          key: '$value',
      })
      .withProviders([if (provider == 'fails') _Fails()])
      .create();
  await app.boot();
  app.logger.addHandler(_DatabaseLog(then));
  await app.run(() => DB.select('select 1'));
  app.logger.info('the last line');
  final clock = Stopwatch()..start();
  var outcome = 'ended';
  try {
    await app.shutdown();
  } on Object catch (error) {
    outcome = '$error';
  }
  stdout.writeln(
    jsonEncode({'outcome': outcome, 'after': clock.elapsedMilliseconds}),
  );
}
