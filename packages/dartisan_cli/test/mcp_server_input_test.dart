import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:dartisan_cli/dartisan_cli.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// Bytes from the outside that are no UTF-8: on the input of the MCP server
/// and in a log file.
/// A pipe whose reader has gone: every flush fails.
final class _BrokenPipe implements IOSink {
  @override
  void writeln([Object? object = '']) {}

  @override
  Future<void> flush() async => throw const SocketException('Broken pipe');

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

List<int> _command(Object id, String name) => utf8.encode(
  '${jsonEncode({
    'jsonrpc': '2.0',
    'id': id,
    'method': 'tools/call',
    'params': {
      'name': 'run_command',
      'arguments': {'command': name},
    },
  })}\n',
);

void main() {
  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('daravel_mcp_in_'));
  tearDown(() => dir.deleteSync(recursive: true));

  test(
    'a line that is no UTF-8 is a parse error, and the next is served',
    () async {
      final app = Application.configure(basePath: dir.path).withEnv({
        'APP_ENV': 'local',
        'DB_CONNECTION': 'sqlite',
        'DB_DATABASE': ':memory:',
      }).create();
      await app.boot();
      addTearDown(app.shutdown);
      final file = File(p.join(dir.path, 'out'));
      final output = file.openWrite();
      await McpServer(app).serve(
        Stream.fromIterable([
          [0xFF, 0xFE, 0x0A],
          // Blanks of Latin-1, and no UTF-8 either; then blanks that are.
          [0xA0, 0x85, 0x0A],
          [0x20, 0x09, 0x0D, 0x0A],
          // The two bytes of an é, one in each part.
          [...utf8.encode('{"jsonrpc":"2.0","id":"'), 0xC3],
          [0xA9, ...utf8.encode('","method":"ping"}\r\n')],
          utf8.encode('{"jsonrpc":"2.0","id":2,"method":"ping"}'),
        ]),
        output,
      );
      await output.close();
      expect(
        [
          for (final line in file.readAsLinesSync())
            jsonDecode(line) as Map<String, Object?>,
        ],
        [
          for (var i = 0; i < 2; i++)
            {
              'jsonrpc': '2.0',
              'id': null,
              'error': {'code': -32700, 'message': 'Parse error'},
            },
          {'jsonrpc': '2.0', 'id': 'é', 'result': <String, Object?>{}},
          {'jsonrpc': '2.0', 'id': 2, 'result': <String, Object?>{}},
        ],
      );
    },
  );

  test('a command that does not end keeps nobody else waiting', () async {
    final app = Application.configure(basePath: dir.path).withEnv({
      'APP_ENV': 'local',
      'DB_CONNECTION': 'sqlite',
      'DB_DATABASE': ':memory:',
    }).create();
    await app.boot();
    addTearDown(app.shutdown);
    final started = <String>[];
    final first = Completer<void>();
    final input = StreamController<List<int>>();
    // ignore: close_sinks (closed by [output])
    final answers = StreamController<List<int>>();
    final ids = StreamIterator(
      answers.stream
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .map((line) => (jsonDecode(line) as Map<String, Object?>)['id']),
    );
    Future<Object?> next() async {
      await ids.moveNext().timeout(const Duration(seconds: 10));
      return ids.current;
    }

    void ask(Map<String, Object?> message) => input.add(
      utf8.encode('${jsonEncode({'jsonrpc': '2.0', ...message})}\n'),
    );
    void command(int id, String name) => ask({
      'id': id,
      'method': 'tools/call',
      'params': {
        'name': 'run_command',
        'arguments': {'command': name},
      },
    });
    final output = IOSink(answers);
    final served = McpServer(
      app,
      allowWrite: true,
      runner: DartisanRunner(() => app),
      runCommand: (name, arguments) async {
        started.add(name);
        if (name == 'test') {
          await first.future;
        }
        return (exitCode: 0, stdout: name, stderr: '');
      },
    ).serve(input.stream, output);

    command(1, 'test');
    ask({'id': 2, 'method': 'ping'});
    expect(await next(), 2);
    // Commands wait for each other; one that is cancelled meanwhile is not
    // run at all.
    command(3, 'migrate');
    command(4, 'lint');
    ask({
      'method': 'notifications/cancelled',
      'params': {'requestId': 3},
    });
    ask({'id': 5, 'method': 'ping'});
    expect(await next(), 5);
    expect(started, ['test']);
    first.complete();
    expect(await next(), 1);
    // What still waits when the input ends is answered.
    await input.close();
    expect(await next(), 4);
    await served;
    expect(started, ['test', 'lint']);
    await ids.cancel();
    await output.close();
  });

  group('run_command', () {
    late Application app;
    late List<String> started;
    late Completer<void> first;

    setUp(() async {
      app = Application.configure(basePath: dir.path).withEnv({
        'APP_ENV': 'local',
        'DB_CONNECTION': 'sqlite',
        'DB_DATABASE': ':memory:',
      }).create();
      await app.boot();
      started = [];
      first = Completer<void>();
    });
    tearDown(() => app.shutdown());

    McpServer server() => McpServer(
      app,
      allowWrite: true,
      runner: DartisanRunner(() => app),
      runCommand: (name, arguments) async {
        started.add(name);
        if (name == 'test') {
          await first.future;
        }
        return (exitCode: 0, stdout: name, stderr: '');
      },
    );

    /// The commands named in the answers, by id, to [lines] while `test`
    /// runs; it ends after them.
    Future<List<(Object?, String)>> answers(List<List<int>> lines) async {
      final file = File(p.join(dir.path, 'out'));
      final output = file.openWrite();
      final input = StreamController<List<int>>();
      final served = server().serve(input.stream, output);
      lines.forEach(input.add);
      await pumpEventQueue();
      expect(started, ['test']);
      first.complete();
      await input.close();
      await served.timeout(const Duration(seconds: 10));
      await output.close();
      return [
        for (final line in file.readAsLinesSync())
          if (jsonDecode(line) case {'id': final Object? id})
            (
              id,
              ['test', 'migrate', 'lint'].firstWhere(
                (name) => line.contains('\\"$name\\"'),
                orElse: () => line,
              ),
            ),
      ];
    }

    test('a cancelled one does not run when its id is used again', () async {
      final cancel = utf8.encode(
        '{"jsonrpc":"2.0","method":"notifications/cancelled",'
        '"params":{"requestId":2}}\n',
      );
      expect(
        await answers([
          _command(1, 'test'),
          _command(2, 'migrate'),
          cancel,
          _command(2, 'lint'),
        ]),
        [(1, 'test'), (2, 'lint')],
      );
      expect(started, ['test', 'lint']);
    });

    test('two of one id are both answered', () async {
      expect(
        await answers([
          _command(1, 'test'),
          _command(2, 'migrate'),
          _command(2, 'lint'),
        ]),
        [(1, 'test'), (2, 'migrate'), (2, 'lint')],
      );
    });

    test('an answer that nobody takes ends the server, and what waits does '
        'not run', () async {
      final input = StreamController<List<int>>();
      final unhandled = <Object>[];
      // As a value: an error does not leave its zone.
      final ended = runZonedGuarded(
        () => server()
            .serve(input.stream, _BrokenPipe())
            .then<Object?>((_) => null, onError: (Object error) => error),
        (error, _) => unhandled.add(error),
      )!;
      input
        ..add(_command(1, 'test'))
        ..add(_command(2, 'migrate'));
      await pumpEventQueue();
      // The input stays open: the client is still there, but does not read.
      first.complete();
      await pumpEventQueue();
      expect(unhandled, isEmpty);
      expect(
        await ended.timeout(const Duration(seconds: 5)),
        isA<SocketException>(),
      );
      expect(started, ['test']);
      unawaited(input.close());
    });
  });

  group('readLogRecords', () {
    List<int> record(String message, {String level = 'error'}) =>
        utf8.encode('${jsonEncode({'level': level, 'message': message})}\n');
    List<Object?> read(int count, {LogLevel? minLevel}) => [
      for (final r in readLogRecords(
        dir.path,
        count: count,
        minLevel: minLevel,
      ))
        r['message'],
    ];

    test('reads past bytes that are no UTF-8', () {
      File(p.join(dir.path, 'app.log')).writeAsBytesSync([
        0xFF, 0xFE, 0x0A, //
        ...record('first'),
        ...utf8.encode('{"level":"error","message":"cut '), 0xC3, 0x0A,
        ...record('last'),
      ]);
      expect(read(2), ['first', 'last']);
    });

    test('gives records of any length, in order, over all files', () {
      // Longer than what is read at once, with letters of two bytes that lie
      // across its borders at either parity.
      final long = ['é' * 100000, 'x${'é' * 100000}'];
      File(p.join(dir.path, 'app-2026-12-29.log')).writeAsBytesSync([
        ...record('older'),
        ...record('debug', level: 'debug'),
      ]);
      File(p.join(dir.path, 'app-2026-12-30.log')).writeAsBytesSync([
        for (final text in long) ...record(text),
        ...record('newest'),
        // The last line, half written.
        ...utf8.encode('{"level":"err'),
      ]);
      expect(read(3), [...long, 'newest']);
      expect(read(1), ['newest']);
      expect(read(4, minLevel: LogLevel.error), ['older', ...long, 'newest']);
      expect(read(9), ['older', 'debug', ...long, 'newest']);
      expect(read(0), isEmpty);
      expect(read(-1), isEmpty);
    });
  });
}
