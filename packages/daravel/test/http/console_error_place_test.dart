import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:test/test.dart';

/// Counts what it is asked to read.
final class _CountingLocator implements SourceLocator {
  int reads = 0;

  @override
  List<String>? lines(Uri uri) {
    reads++;
    return const PackageSourceLocator().lines(uri);
  }
}

final class _Throwing implements SourceLocator {
  const _Throwing();

  @override
  List<String>? lines(Uri uri) => throw const FileSystemException('gone');
}

/// #441: with APP_DEBUG the terminal shows, above the trace of an exception
/// nobody caught, where the application's own code failed and what to run.
void main() {
  late StringBuffer terminal;
  late StringBuffer jsonLines;
  late MemoryHandler records;
  late _CountingLocator locator;

  setUp(() {
    terminal = StringBuffer();
    jsonLines = StringBuffer();
    records = MemoryHandler();
    locator = _CountingLocator();
  });

  Future<TestClient> client({
    bool debug = true,
    bool console = true,
    SourceLocator? sources,
  }) async {
    final app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv({
          'APP_ENV': 'testing',
          'APP_DEBUG': '$debug',
          'DB_DATABASE': ':memory:',
          'LOG_LEVEL': 'emergency',
        })
        .withExceptions(
          (exceptions) => exceptions.sourceLocator = sources ?? locator,
        )
        .withRouting(
          web: (router) => router
            ..get('/boom', (_) => throw StateError('the widget broke'))
            ..get('/crypt', (_) => Crypt.encryptString('a value')),
        )
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    app.container.make<ExceptionHandler>().logger = Logger(
      handlers: [
        if (console) ConsoleHandler(out: terminal, err: terminal),
        JsonHandler(jsonLines),
        records,
      ],
    );
    return TestClient(app);
  }

  test("the application's own first frame with its line of source, above the "
      'trace', () async {
    await (await client()).get('/boom');
    final lines = const LineSplitter().convert('$terminal');
    expect(lines[1], '  error: Bad state: the widget broke');
    expect(lines[2], matches(r'^  at .*console_error_place_test\.dart:\d+$'));
    expect(lines[3], contains("throw StateError('the widget broke')"));
    expect(lines[4], startsWith('#0'));
    expect('$terminal', isNot(contains('  run: ')));
  });

  test('what to run for a missing APP_KEY', () async {
    await (await client()).get('/crypt');
    expect('$terminal', contains('\n  run: dartisan key:generate\n'));
  });

  test('the JSON log and the record are what they were', () async {
    await (await client()).get('/boom');
    final entry = jsonDecode('$jsonLines') as Map<String, Object?>;
    expect(entry.keys, [
      'time',
      'level',
      'channel',
      'message',
      'context',
      'error',
      'trace',
    ]);
    expect(entry['trace'], '${records.records.single.stackTrace}');
    expect(entry['trace'], startsWith('#0'));
    expect((entry['context']! as Map).keys, ['request_id']);
  });

  test('another entry with the same trace has none of it', () async {
    await (await client()).get('/boom');
    final other = StringBuffer();
    Logger(
      handlers: [ConsoleHandler(out: other, err: other)],
    ).error(
      'Something else',
      error: 'another error',
      stackTrace: records.records.single.stackTrace,
    );
    expect('$other', contains('  error: another error\n#0'));
  });

  test('no source is read without APP_DEBUG, nor when no terminal shows '
      'it', () async {
    await (await client(debug: false)).get('/boom');
    expect('$terminal', contains('the widget broke\n#0'));
    await (await client(console: false)).get('/boom');
    expect(locator.reads, 0);
  });

  test('a source that cannot be read leaves the place', () async {
    await (await client(sources: const _Throwing())).get('/boom');
    final lines = const LineSplitter().convert('$terminal');
    expect(lines[2], startsWith('  at '));
    expect(lines[3], startsWith('#0'));
  });
}
