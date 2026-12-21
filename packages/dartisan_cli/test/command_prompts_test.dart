import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:daravel/daravel.dart';
import 'package:dartisan_cli/dartisan_cli.dart';
import 'package:test/test.dart';

/// A command that asks what [body] asks.
final class _Asking extends DaravelCommand {
  _Asking(super.createApp, this.body);

  final Object? Function(_Asking command) body;

  Object? answer;

  @override
  String get name => 'ask';

  @override
  String get description => 'Asks.';

  @override
  Future<int> run() async {
    answer = body(this);
    return 0;
  }
}

/// Lines given on stdin, one per `readLineSync`, then the end of input.
final class _Lines extends Stream<List<int>> implements Stdin {
  _Lines(this.lines, {this.hasTerminal = false});

  final List<String> lines;

  @override
  final bool hasTerminal;

  final List<bool> echoes = [];

  bool _echo = true;

  @override
  bool get echoMode => _echo;

  @override
  set echoMode(bool value) {
    _echo = value;
    echoes.add(value);
  }

  @override
  String? readLineSync({
    Encoding encoding = systemEncoding,
    bool retainNewlines = false,
  }) => lines.isEmpty ? null : lines.removeAt(0);

  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int> event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => const Stream<List<int>>.empty().listen(onData, onDone: onDone);

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

final class _Capture implements Stdout {
  final StringBuffer buffer = StringBuffer();

  @override
  void write(Object? object) => buffer.write(object);

  @override
  void writeln([Object? object = '']) => buffer.writeln(object);

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

/// What [body] returned and what it wrote, answering [lines] (or what
/// [input] gives).
(Object?, String) _ask(
  List<String> lines,
  Object? Function(_Asking command) body, {
  _Lines? input,
}) {
  final command = _Asking(() => throw StateError('no app'), body);
  // ignore: close_sinks
  final out = _Capture();
  final answer = IOOverrides.runZoned(
    () => command.body(command),
    stdin: () => input ?? _Lines(lines),
    stdout: () => out,
  );
  return (answer, out.buffer.toString());
}

void main() {
  group('ask', () {
    test('writes the question and returns the line, trimmed', () {
      final (answer, out) = _ask(['  Taylor  '], (c) => c.ask('Your name?'));
      expect(answer, 'Taylor');
      expect(out, 'Your name? ');
    });

    test('an empty line or the end of input is the default', () {
      expect(_ask([''], (c) => c.ask('Name?', defaultValue: 'Ana')).$1, 'Ana');
      expect(_ask([], (c) => c.ask('Name?', defaultValue: 'Ana')).$1, 'Ana');
      expect(_ask([], (c) => c.ask('Name?')).$1, '');
    });

    test('shows the default', () {
      expect(
        _ask(['x'], (c) => c.ask('Name?', defaultValue: 'Ana')).$2,
        'Name? [Ana] ',
      );
    });
  });

  group('secret', () {
    test('turns echo off on a terminal and back on, then ends the line', () {
      final input = _Lines(['s3cret'], hasTerminal: true);
      final (answer, out) = _ask(
        ['s3cret'],
        (c) => c.secret('Password?'),
        input: input,
      );
      expect(answer, 's3cret');
      expect(input.echoes, [false, true]);
      expect(out, 'Password? \n');
    });

    test('leaves echo alone off a terminal', () {
      final input = _Lines(['s3cret']);
      final (answer, out) = _ask(
        ['s3cret'],
        (c) => c.secret('Password?'),
        input: input,
      );
      expect(answer, 's3cret');
      expect(input.echoes, isEmpty);
      expect(out, 'Password? ');
    });
  });

  group('confirm', () {
    test('yes and no, in any case, short or long', () {
      for (final yes in ['y', 'Y', 'yes', 'YES', ' Yes ']) {
        expect(_ask([yes], (c) => c.confirm('Go?')).$1, isTrue, reason: yes);
      }
      for (final no in ['n', 'N', 'no', 'No']) {
        expect(
          _ask([no], (c) => c.confirm('Go?', defaultValue: true)).$1,
          isFalse,
          reason: no,
        );
      }
    });

    test('an empty line or the end of input is the default', () {
      expect(_ask([''], (c) => c.confirm('Go?')).$1, isFalse);
      expect(
        _ask([''], (c) => c.confirm('Go?', defaultValue: true)).$1,
        isTrue,
      );
      expect(_ask([], (c) => c.confirm('Go?', defaultValue: true)).$1, isTrue);
    });

    test('shows the default and asks again after another answer', () {
      final (answer, out) = _ask(['maybe', 'yes'], (c) => c.confirm('Go?'));
      expect(answer, isTrue);
      expect(
        out,
        'Go? (yes/no) [no] Please answer yes or no.\nGo? (yes/no) [no] ',
      );
      expect(
        _ask(['y'], (c) => c.confirm('Go?', defaultValue: true)).$2,
        'Go? (yes/no) [yes] ',
      );
    });
  });

  group('choice', () {
    test('lists the options and takes one by name or by number', () {
      final (answer, out) = _ask([
        'pgsql',
      ], (c) => c.choice('Database?', ['mysql', 'pgsql']));
      expect(answer, 'pgsql');
      expect(out, 'Database?\n  [1] mysql\n  [2] pgsql\n> ');
      expect(
        _ask(['1'], (c) => c.choice('Database?', ['mysql', 'pgsql'])).$1,
        'mysql',
      );
    });

    test('an empty line or the end of input is the default', () {
      expect(
        _ask([''], (c) => c.choice('DB?', ['a', 'b'], defaultValue: 'b')).$1,
        'b',
      );
      final (answer, out) = _ask(
        [],
        (c) => c.choice('DB?', ['a', 'b'], defaultValue: 'b'),
      );
      expect(answer, 'b');
      expect(out, 'DB? [b]\n  [1] a\n  [2] b\n> ');
    });

    test('asks the question again after an answer that is not an option, '
        'as Laravel does', () {
      final (answer, out) = _ask([
        'c',
        '3',
        '0',
        '',
        'b',
      ], (c) => c.choice('DB?', ['a', 'b']));
      expect(answer, 'b');
      expect(
        out,
        'DB?\n  [1] a\n  [2] b\n> '
        '"c" is not an option.\nDB?\n  [1] a\n  [2] b\n> '
        '"3" is not an option.\nDB?\n  [1] a\n  [2] b\n> '
        '"0" is not an option.\nDB?\n  [1] a\n  [2] b\n> '
        'DB?\n  [1] a\n  [2] b\n> ',
      );
    });

    test('the end of input without a default is an error', () {
      expect(
        () => _ask([], (c) => c.choice('DB?', ['a', 'b'])),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            'DB?: no answer, and no default.',
          ),
        ),
      );
    });

    test('no options, or a default that is not one, is an ArgumentError', () {
      expect(
        () => _ask(['a'], (c) => c.choice('DB?', [])),
        throwsArgumentError,
      );
      expect(
        () => _ask(['a'], (c) => c.choice('DB?', ['a'], defaultValue: 'z')),
        throwsArgumentError,
      );
    });
  });

  group('withApp', () {
    Application build() =>
        Application.configure(basePath: Directory.systemTemp.path)
            .withEnv({'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
            .withLogLevel(LogLevel.critical)
            .create();

    test(
      'an application that is already booted is used and kept running',
      () async {
        final app = build();
        await app.boot();
        addTearDown(app.shutdown);
        await app.run(() => DB.statement('CREATE TABLE notes (text TEXT)'));

        final runner = CommandRunner<int>('dartisan', 'test')
          ..addCommand(
            _Asking(
              () => app,
              (c) => c.withApp((app) async {
                await DB.table('notes').insert({'text': 'from the command'});
                return 0;
              }),
            ),
          );
        await runner.run(['ask']);
        final command = runner.commands['ask']! as _Asking;
        expect(await (command.answer! as Future<int>), 0);

        // Not shut down: the in-memory database and its row are still there.
        expect(await app.run(() => DB.table('notes').count()), 1);
      },
    );

    test(
      'a booted application has a shutdown scope: the work tracked ends '
      'before the command returns, and the application keeps running',
      () async {
        final app = build();
        await app.boot();
        addTearDown(app.shutdown);
        await app.run(() => DB.statement('CREATE TABLE notes (text TEXT)'));
        final command = _Asking(
          () => app,
          (c) => c.withApp((app) async {
            app.shutdownScope.track(
              Future<void>.delayed(const Duration(milliseconds: 50))
                  .then((_) => DB.table('notes').insert({'text': 'tracked'})),
            );
            return 0;
          }),
        );
        expect(await (command.body(command)! as Future<int>), 0);
        expect(await app.run(() => DB.table('notes').count()), 1);
      },
    );

    test('withAppForInspection keeps a booted application running', () async {
      final app = build();
      await app.boot();
      addTearDown(app.shutdown);
      await app.run(() => DB.statement('CREATE TABLE notes (text TEXT)'));

      final command = _Asking(
        () => app,
        (c) => c.withAppForInspection((app) => 7),
      );
      expect(await (command.body(command)! as Future<int>), 7);
      expect(await app.run(() => DB.table('notes').count()), 0);
    });

    test('an application that is not booted is booted and shut down', () async {
      final app = build();
      var ran = false;
      final command = _Asking(
        () => app,
        (c) => c.withApp((app) async {
          await DB.statement('CREATE TABLE notes (text TEXT)');
          ran = true;
          return 0;
        }),
      );
      expect(await (command.body(command)! as Future<int>), 0);
      expect(ran, isTrue);
      // Shut down: its database connection is closed.
      await expectLater(
        app.run(() => DB.table('notes').count()),
        throwsA(anything),
      );
    });
  });
}
