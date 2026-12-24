import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/scope_openers.dart';

/// What work sees that a request started and did not wait for, once the
/// request has ended: its scope is gone, so an error or nothing, or the
/// application's value, and never that of the request that runs meanwhile.
void main() {
  late Application app;

  setUp(() async {
    app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv({
          'APP_ENV': 'testing',
          'APP_LOCALE': 'en',
          'DB_DATABASE': ':memory:',
        })
        .withLogLevel(LogLevel.critical)
        .withBindings((c) => c.scoped((_) => StringBuffer('scoped')))
        .create();
    await app.boot();
  });
  tearDown(() => app.shutdown());

  final reads = <String, FutureOr<Object?> Function()>{
    'Request.current': () => Request.current?.path,
    'a scoped service': () => '${App.make<StringBuffer>()}',
    'Auth.user()': Auth.user<Authenticatable>,
    'Context.get': () => Context.get<String>('tenant'),
    'the locale': currentLocale,
    'the log context': () => App.make<Logger>().scopeContext['tenant'],
    'DB.transactionLevel': DB.transactionLevel,
  };

  Future<Map<String, Object?>> look() async => {
    for (final MapEntry(:key, :value) in reads.entries)
      key: await Future.sync(value).then<Object?>(
        (seen) => seen,
        onError: (Object error) => error.runtimeType,
      ),
  };

  for (final MapEntry(key: opener, value: open) in scopeOpeners.entries) {
    test('is defined for each of them, in $opener', () async {
      final gate = Completer<void>();
      final late = Completer<Map<String, Object?>>();
      Future<void> request(String name, Future<void> Function() body) =>
          open(app.container, 'request', (scope) {
            scope.put<Request>(Request.fake(path: '/$name'));
            setCurrentLocale(name == 'a' ? 'id' : 'fr');
            Log.withContext({'tenant': name});
            Context.add('tenant', name);
            return body();
          });

      await request('a', () async {
        expect((await look())..remove('Auth.user()'), {
          'Request.current': '/a',
          'a scoped service': 'scoped',
          'Context.get': 'a',
          'the locale': 'id',
          'the log context': 'a',
          'DB.transactionLevel': 0,
        });
        unawaited(gate.future.then((_) async => late.complete(await look())));
      });
      await request('b', () async {
        gate.complete();
        expect(await late.future, {
          'Request.current': null,
          'a scoped service': StateError,
          'Auth.user()': StateError,
          'Context.get': StateError,
          'the locale': 'en',
          'the log context': null,
          'DB.transactionLevel': 0,
        });
      });
    });
  }
}
