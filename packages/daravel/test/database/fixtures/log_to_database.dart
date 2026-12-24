import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';

/// Keeps the lines, and writes them to the table `log_lines` when it closes.
final class _DatabaseLog implements LogHandler {
  _DatabaseLog(this.then, this.session);

  /// What it does once they are written.
  final String then;

  /// The `application_name` of the session whose query never ends.
  final String session;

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
        // The server does not see this process end, and runs the query on.
        // Named by the statement itself, so that the test finds the session
        // as soon as there is one to end.
        await DB.select(
          "select set_config('application_name', ?, false), pg_sleep(600)",
          [session],
        );
    }
  }
}

final class _Logs extends ServiceProvider {
  _Logs(this.then, this.session);

  final String then;
  final String session;

  @override
  void boot(Container container) => container.make<Logger>()
    ..addHandler(_DatabaseLog(then, session))
    ..info('the last line');
}

final class _Fails extends ServiceProvider {
  @override
  Future<void> shutdown(Container container) =>
      throw StateError('the provider failed');
}

/// An application with a log handler that writes to its database, which is
/// used, logs and shuts down, or serves until a signal. Prints a line when
/// it begins, and how that ended.
Future<void> main(List<String> args) async {
  stdout.writeln('begun');
  final [env, then, provider, how, session] = args;
  Application create() =>
      Application.configure(basePath: Directory.systemTemp.path)
          .withEnv({
            'APP_ENV': 'testing',
            'LOG_CHANNEL': 'null',
            'APP_PORT': '0',
            for (final MapEntry(:key, :value)
                in (jsonDecode(env) as Map<String, Object?>).entries)
              key: '$value',
          })
          .withProviders([
            _Logs(then, session),
            if (provider == 'fails') _Fails(),
          ])
          .create();

  var outcome = 'ended';
  try {
    if (how == 'served') {
      Timer(
        const Duration(seconds: 1),
        () => Process.killPid(pid, ProcessSignal.sigterm),
      );
      await Application.serveWith(create);
    } else {
      final app = create();
      await app.boot();
      await app.run(() => DB.select('select 1'));
      await app.shutdown();
    }
  } on Object catch (error) {
    outcome = '$error';
  }
  stdout.write(outcome);
}
