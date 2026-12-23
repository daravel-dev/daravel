import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:test/test.dart';

/// The log of an application whose every request fails is not a stack trace
/// for each: a flood of them fills a small disk within hours.
void main() {
  late MemoryHandler log;
  late List<Object> reported;
  late TestClient client;
  var database = 'main';
  var text = 'boom';
  Exception unknown() => UnknownWriteException(
    database,
    'insert into orders (email) values (?)',
    const ['someone@example.com'],
    const SocketException('Connection reset'),
  );

  setUp(() async {
    log = MemoryHandler();
    reported = [];
    database = 'main';
    text = 'boom';
    final app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv({'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .withExceptions(
          (handler) => handler.report<Object>((error, _, _) {
            reported.add(error);
          }),
        )
        .withRouting(
          web: (router) => router
            ..get('/bug', (_) => throw FormatException(text))
            ..get('/other', (_) => throw FormatException(text))
            ..get(
              '/gone',
              (_) => throw DatabaseUnreachableException(
                database,
                const SocketException('Connection refused'),
              ),
            )
            ..get(
              '/lost',
              (_) => throw DatabaseUnreachableException(
                database,
                const SocketException('Connection reset'),
                sql: 'select * from users where email = ?',
                bindings: const ['someone@example.com'],
              ),
            )
            ..get('/write', (_) => throw unknown())
            ..get(
              '/write-within',
              (_) => throw ServiceUnavailableHttpException(
                'Service Unavailable',
                unknown(),
              ),
            )
            ..get('/commit', (_) => throw const _LostCommit())
            ..get(
              '/commit-within',
              (_) => throw const ServiceUnavailableHttpException(
                'Service Unavailable',
                _LostCommit(),
              ),
            ),
        )
        .create();
    await app.boot();
    app.container.make<ExceptionHandler>().logger = Logger(handlers: [log]);
    addTearDown(app.shutdown);
    client = TestClient(app);
  });

  Future<void> send(String path, int times, {int status = 500}) async {
    for (var i = 0; i < times; i++) {
      expect((await client.get(path)).status, status);
    }
  }

  /// Until the second an error is counted in has passed.
  Future<void> nextSecond() =>
      Future<void>.delayed(const Duration(milliseconds: 1050));

  test('a few of one error are a line with a trace each', () async {
    await send('/bug', 5);
    expect(log.records, hasLength(5));
    for (final record in log.records) {
      expect(record.stackTrace, isNotNull);
      expect(record.context, isNot(contains('suppressed')));
    }
  });

  test('beyond that they are counted, one line a second, and the trace is not '
      'repeated; a reporter hears of each', () async {
    await send('/bug', 50);
    expect(log.records, hasLength(5));
    await nextSecond();
    await send('/bug', 50);
    expect(log.records, hasLength(6));
    expect(log.records.last.context['suppressed'], 45);
    expect('${log.records.last.error}', contains('boom'));
    expect(log.records.last.stackTrace, isNull);
    await nextSecond();
    await send('/bug', 1);
    expect(log.records.last.context['suppressed'], 49);
    expect(reported, hasLength(101));
    // It has stopped: the next few are lines of their own again.
    await nextSecond();
    await send('/bug', 5);
    expect(log.records, hasLength(12));
    expect(log.records.last.stackTrace, isNotNull);
  });

  test('another text or another place is another error', () async {
    await send('/bug', 20);
    log.records.clear();
    text = 'something else';
    await send('/bug', 1);
    text = 'boom';
    await send('/other', 1);
    expect(log.records, hasLength(2));
    expect(log.records.every((r) => r.stackTrace != null), isTrue);
  });

  test('a number in the text does not make another error', () async {
    for (var i = 0; i < 20; i++) {
      text = 'no row $i';
      await send('/bug', 1);
    }
    expect(log.records, hasLength(5));
  });

  test('a status or a code in the text does', () async {
    text = 'HTTP request returned status code 500.';
    await send('/bug', 20);
    text = 'HTTP request returned status code 401.';
    await send('/bug', 1);
    expect(log.records, hasLength(6));
    expect('${log.records.last.error}', contains('401'));
  });

  test('texts without end are not remembered without end', () async {
    for (var i = 0; i < 600; i++) {
      text = String.fromCharCodes([
        97 + i % 26,
        97 + i ~/ 26 % 26,
        97 + i ~/ 676,
      ]);
      await send('/bug', 1);
    }
    // Each its own; the count is no reason to lose one.
    expect(log.records, hasLength(600));
  });

  test('a database that is gone: one line a second for each of them', () async {
    await send('/gone', 10, status: 503);
    await send('/lost', 10, status: 503);
    expect(log.records, hasLength(1));
    database = 'reports';
    await send('/gone', 10, status: 503);
    expect(log.records, hasLength(2));
    expect('${log.records.last.error}', contains('reports'));
    await nextSecond();
    await send('/gone', 1, status: 503);
    await send('/lost', 1, status: 503);
    expect(log.records, hasLength(3));
    expect(log.records.last.context['suppressed'], 9);
    expect(log.records.last.stackTrace, isNull);
  });

  test('a write that may have happened is a 500 that does not ask for another '
      'try, one line a second, beside those of the outage', () async {
    for (final path in ['/write', '/write-within']) {
      final answer = await client.get(path);
      expect(answer.status, 500, reason: path);
      expect(answer.headers['retry-after'], isNull, reason: path);
      expect(jsonDecode(answer.body), {'message': 'Server Error'});
    }
    await send('/write', 10);
    await send('/lost', 10, status: 503);
    await send('/bug', 1);
    expect(log.records.map((r) => r.error.runtimeType), [
      UnknownWriteException,
      DatabaseUnreachableException,
      FormatException,
    ]);
    expect(log.records.first.stackTrace, isNotNull);
    await nextSecond();
    await send('/write', 1);
    expect(log.records.last.context['suppressed'], 11);
    expect(log.records.last.stackTrace, isNull);
    expect(reported, hasLength(24));
  });

  test('so is a COMMIT without an answer', () async {
    for (final path in ['/commit', '/commit-within']) {
      final answer = await client.get(path);
      expect(answer.status, 500, reason: path);
      expect(answer.headers['retry-after'], isNull, reason: path);
      expect(jsonDecode(answer.body), {'message': 'Server Error'});
    }
    await send('/commit', 10);
    expect(log.records, hasLength(1));
    await nextSecond();
    await send('/commit-within', 1);
    expect(log.records.last.context['suppressed'], 11);
  });

  test('the exception names the connection, and the SQL when there is one, '
      'without its values', () {
    final open = DatabaseUnreachableException(
      'main',
      const SocketException('Connection refused'),
    );
    expect(open.message, endsWith('Connection refused (Connection: main)'));
    final lost = DatabaseUnreachableException(
      'main',
      const SocketException('Connection reset'),
      sql: 'select ?',
      bindings: const ['secret'],
    );
    expect('$lost', contains('SQL: select ?'));
    expect('$lost', isNot(contains('secret')));
    expect(lost, isA<QueryException>());
  });
}

final class _LostCommit implements UnknownCommitException {
  const _LostCommit();

  @override
  Object get cause => const SocketException('Connection reset');

  @override
  String toString() => 'Lost during COMMIT';
}
