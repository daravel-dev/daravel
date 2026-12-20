import 'dart:async';
import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:daravel/daravel.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:dartisan_cli/dartisan_cli.dart';
import 'package:test/test.dart';

final class CreateNotes extends Migration {
  const CreateNotes();

  @override
  String get name => '2026_01_01_000000_create_notes';

  @override
  Future<void> up(SchemaBuilder schema) => schema.create('notes', (t) {
    t.id();
    t.string('text');
  });

  @override
  Future<void> down(SchemaBuilder schema) => schema.dropIfExists('notes');
}

Application build() =>
    Application.configure(basePath: Directory.systemTemp.path)
        .withEnv({'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .withLogLevel(LogLevel.critical)
        .withMigrations(const [CreateNotes()])
        .create();

/// A command of a project, without `dartisan_cli`: [body] is its run.
final class Plain extends Command<int> {
  Plain(this.createApp, this.name, this.body) {
    argParser
      ..addFlag('force', negatable: false)
      ..addFlag('verbose', negatable: false);
  }

  final Application Function() createApp;

  @override
  final String name;

  final FutureOr<int>? Function(Plain command) body;

  @override
  String get description => 'A command under test.';

  @override
  FutureOr<int>? run() => body(this);
}

Command<int> Function(Application Function()) plain(
  String name,
  FutureOr<int>? Function(Plain command) body,
) =>
    (createApp) => Plain(createApp, name, body);

/// The `dartisan_cli` command of a project: counts the notes, refuses to
/// delete them without --force, asks before it adds one.
final class NotesCommand extends DaravelCommand {
  NotesCommand(super.createApp) {
    argParser.addFlag('force', negatable: false);
  }

  @override
  String get name => 'notes';

  @override
  String get description => 'Manages the notes.';

  @override
  Future<int> run() => withApp((app) async {
    final rest = argResults!.rest;
    switch (rest.firstOrNull) {
      case 'count':
        stdout.writeln('${await DB.table('notes').count()} notes');
        return 0;
      case 'purge':
        if (!(argResults!['force'] as bool)) {
          stderr.writeln('notes purge deletes every note; pass --force.');
          return 1;
        }
        await DB.table('notes').delete();
        return 0;
      case 'login':
        final token = secret('Token?');
        stdout.writeln('${token.length} characters');
        return 0;
      case 'add':
        final text = ask('What does the note say?');
        final kind = choice('Which kind?', ['idea', 'todo']);
        if (!confirm('Save "$text" as $kind?')) {
          stdout.writeln('Nothing saved.');
          return 1;
        }
        await DB.table('notes').insert({'text': '$kind: $text'});
        stdout.writeln('Saved.');
        return 0;
    }
    stdout.writeln('Text  Id');
    for (final row in await DB.table('notes').orderBy('id').get()) {
      stdout.writeln('${row['text']}  ${row['id']}');
    }
    return 0;
  });
}

Matcher failsWith(Object message) =>
    throwsA(isA<TestFailure>().having((e) => e.message, 'message', message));

void main() {
  group('output and exit code', () {
    late Application app;
    setUp(() async {
      app = build();
      await app.boot();
    });
    tearDown(() => app.shutdown());

    test('captures stdout, stderr, print and the exit code', () async {
      final result = await dartisan(
        app,
        [
          plain('greet', (c) {
            stdout.writeln('Hello');
            stdout.write('one ');
            stdout.writeln('line');
            print('printed');
            stderr.writeln('warned');
            return 3;
          }),
        ],
        ['greet'],
      );
      expect(result.exitCode, 3);
      expect(result.output, 'Hello\none line\nprinted\n');
      expect(result.errorOutput, 'warned\n');
      result
          .assertExitCode(3)
          .assertFailed()
          .expectsOutput('Hello')
          .expectsOutput('one line')
          .expectsOutputToContain('ne li')
          .doesntExpectOutput('Hell')
          .doesntExpectOutputToContain('Goodbye')
          .expectsErrorOutput('warned')
          .expectsErrorOutputToContain('warn')
          .doesntExpectErrorOutput('warn');
    });

    test('a command that returns null succeeded', () async {
      (await dartisan(app, [plain('noop', (c) => null)], ['noop']))
          .assertExitCode(0)
          .assertSuccessful()
          .doesntExpectOutput()
          .doesntExpectErrorOutput();
    });

    test('a failed expectation says what was expected and shows the '
        'output', () async {
      final result = await dartisan(
        app,
        [
          plain('fail', (c) {
            stdout.writeln('out line');
            stderr.writeln('err line');
            return 1;
          }),
        ],
        ['fail'],
      );
      expect(
        () => result.assertExitCode(0),
        failsWith(
          'Expected `dartisan fail` to exit with 0, but it exited with 1.\n'
          'Output:\n'
          '  out line\n'
          'Error output:\n'
          '  err line\n',
        ),
      );
      expect(
        () => result.assertSuccessful(),
        failsWith(startsWith('Expected `dartisan fail` to exit with 0,')),
      );
      expect(
        () => result.expectsOutput('out'),
        failsWith(
          startsWith('Expected `dartisan fail` to output the line:\n  out\n'),
        ),
      );
      expect(
        () => result.doesntExpectOutput('out line'),
        failsWith(
          startsWith(
            'Expected `dartisan fail` not to output the line:\n  out line\n',
          ),
        ),
      );
      expect(
        () => result.doesntExpectOutput(),
        failsWith(startsWith('Expected `dartisan fail` to output nothing.\n')),
      );
      expect(
        () => result.expectsOutputToContain('nope'),
        failsWith(startsWith('Expected `dartisan fail` to output:\n  nope\n')),
      );
      expect(
        () => result.doesntExpectOutputToContain('line'),
        failsWith(
          startsWith('Expected `dartisan fail` not to output:\n  line\n'),
        ),
      );
      expect(
        () => result.expectsErrorOutput('err'),
        failsWith(
          startsWith(
            'Expected `dartisan fail` to output on stderr the line:\n  err\n',
          ),
        ),
      );
      expect(
        () => result.expectsErrorOutputToContain('nope'),
        failsWith(
          startsWith('Expected `dartisan fail` to output on stderr:\n  nope\n'),
        ),
      );
      expect(
        () => result.doesntExpectErrorOutput(),
        failsWith(
          startsWith('Expected `dartisan fail` to output nothing on stderr.\n'),
        ),
      );
      expect(
        () => result.doesntExpectErrorOutput('err line'),
        failsWith(
          startsWith(
            'Expected `dartisan fail` not to output on stderr the line:\n  err line\n',
          ),
        ),
      );
      final passed = await dartisan(app, [plain('ok', (c) => 0)], ['ok']);
      expect(
        () => passed.assertFailed(),
        failsWith(
          startsWith('Expected `dartisan ok` to fail, but it exited with 0.\n'),
        ),
      );
    });

    test('blanks at the end of a line do not count', () async {
      (await dartisan(
        app,
        [
          plain('pad', (c) {
            stdout.writeln('Name   ');
            return 0;
          }),
        ],
        ['pad'],
      )).expectsOutput('Name').expectsOutput('Name   ').expectsOutput('Name ');
    });

    test('colours do not count in the expectations', () async {
      (await dartisan(
        app,
        [
          plain('colour', (c) {
            stdout.writeln('\x1B[32mDone\x1B[0m in 1s');
            return 0;
          }),
        ],
        ['colour'],
      )).expectsOutput('Done in 1s').expectsOutputToContain('Done in');
    });

    test('a usage error is exit code 64 with the usage on stderr', () async {
      (await dartisan(app, [plain('greet', (c) => 0)], ['greet', '--nope']))
          .assertExitCode(64)
          .expectsErrorOutputToContain(
            'Could not find an option named "--nope"',
          )
          .expectsErrorOutputToContain('Usage: dartisan greet');
      (await dartisan(app, [plain('greet', (c) => 0)], ['nothing']))
          .assertExitCode(64)
          .expectsErrorOutputToContain(
            'Could not find a command named "nothing"',
          );
    });

    test('an error dartisan reports as one line is exit code 1 with that '
        'line on stderr, as with dartisan', () async {
      (await dartisan(
            app,
            [
              plain(
                'config',
                (c) => throw ConfigException('APP_KEY is not set.'),
              ),
            ],
            ['config'],
          ))
          .assertExitCode(1)
          .assertFailed()
          .expectsErrorOutput('Error: APP_KEY is not set.');
      (await dartisan(
        app,
        [plain('state', (c) => throw StateError('no queue'))],
        ['state'],
      )).assertExitCode(1).expectsErrorOutput('Error: Bad state: no queue');
      (await dartisan(
            app,
            [plain('arg', (c) => throw ArgumentError('bad --limit'))],
            ['arg'],
          ))
          .assertExitCode(1)
          .expectsErrorOutput('Error: Invalid argument(s): bad --limit');
      (await dartisan(
        app,
        [plain('late', (c) => throw TimeoutException('no answer in 1s'))],
        ['late'],
      )).assertExitCode(1).expectsErrorOutput('Error: no answer in 1s');
      // --verbose keeps the stack trace, as with dartisan.
      final verbose = await dartisan(
        app,
        [plain('state', (c) => throw StateError('no queue'))],
        ['state', '--verbose'],
      );
      expect(verbose.errorOutput, contains('command_test.dart'));
    });

    test('any other exception of the command reaches the test', () async {
      await expectLater(
        dartisan(
          app,
          [plain('boom', (c) => throw const FormatException('kaboom'))],
          ['boom'],
        ),
        throwsA(isA<FormatException>()),
      );
    });

    test('a command runs in the application, which stays booted', () async {
      final unbooted = build();
      addTearDown(unbooted.shutdown);
      Application? seen;
      (await dartisan(
        unbooted,
        [
          plain('which', (c) async {
            seen = c.createApp();
            await DB.statement('CREATE TABLE marks (id INTEGER)');
            await DB.table('marks').insert({'id': 1});
            return 0;
          }),
        ],
        ['which'],
      )).assertSuccessful();
      expect(seen, same(unbooted));
      expect(unbooted.booted, isTrue);
      expect(await unbooted.run(() => DB.table('marks').count()), 1);
    });
  });

  group('expectsTable', () {
    late Application app;
    setUp(() async {
      app = build();
      await app.boot();
    });
    tearDown(() => app.shutdown());

    Future<CommandResult> table(List<String> lines) => dartisan(
      app,
      [
        plain('table', (c) {
          lines.forEach(stdout.writeln);
          return 0;
        }),
      ],
      ['table'],
    );

    test('finds the header and the rows, padded or boxed', () async {
      (await table([
        'Before',
        'Name   Email',
        'Ana    ana@x.io',
        'Bo Li  bo@x.io',
        'After',
      ])).expectsTable(
        ['Name', 'Email'],
        [
          ['Ana', 'ana@x.io'],
          ['Bo Li', 'bo@x.io'],
        ],
      );
      (await table([
        '+------+-------+',
        '| Name | Count |',
        '+------+-------+',
        '| Ana  | 2     |',
        '+------+-------+',
      ])).expectsTable(
        ['Name', 'Count'],
        [
          ['Ana', 2],
        ],
      );
      (await table([
        '┌──────┬───────┐',
        '│ Name │ Count │',
        '├──────┼───────┤',
        '│ Ana  │ 2     │',
        '└──────┴───────┘',
      ])).expectsTable(
        ['Name', 'Count'],
        [
          ['Ana', 2],
        ],
      );
    });

    test('a row missing, out of order or with another cell fails', () async {
      final result = await table(['Name  Email', 'Ana   ana@x.io']);
      const expected =
          'Expected `dartisan table` to output the table:\n'
          '  Name  Email\n'
          '  Ana   ana@x.io\n'
          '  Bo    bo@x.io\n';
      expect(
        () => result.expectsTable(
          ['Name', 'Email'],
          [
            ['Ana', 'ana@x.io'],
            ['Bo', 'bo@x.io'],
          ],
        ),
        failsWith(startsWith(expected)),
      );
      expect(
        () => result.expectsTable(
          ['Email', 'Name'],
          [
            ['ana@x.io', 'Ana'],
          ],
        ),
        failsWith(contains('to output the table')),
      );
      expect(
        () => result.expectsTable(
          ['Name', 'Email'],
          [
            ['Ana', 'ana@x.io', 'extra'],
          ],
        ),
        failsWith(contains('to output the table')),
      );
      expect(
        () => result.expectsTable(
          ['Name'],
          [
            ['Ana'],
          ],
        ),
        failsWith(contains('to output the table')),
      );
    });
  });

  group('prompts', () {
    late Application app;
    setUp(() async {
      app = build();
      await app.boot();
    });
    tearDown(() => app.shutdown());

    Command<int> Function(Application Function()) asking(
      FutureOr<int>? Function(Plain command) body,
    ) => plain('ask', body);

    test('expectsQuestion answers it, and the answer shows in the output as '
        'on a terminal', () async {
      (await dartisan(
            app,
            [
              asking((c) {
                stdout.write('Your name? ');
                final name = stdin.readLineSync();
                stdout.writeln('Hello $name');
                return 0;
              }),
            ],
            ['ask'],
          ).expectsQuestion('Your name?', 'Taylor'))
          .assertSuccessful()
          .expectsOutput('Your name? Taylor')
          .expectsOutput('Hello Taylor');
    });

    test('a secret answer typed with echo off is not shown', () async {
      final result = await dartisan(
        app,
        [
          asking((c) {
            stdout.write('Password? ');
            expect(stdin.hasTerminal, isTrue);
            stdin.echoMode = false;
            final secret = stdin.readLineSync();
            stdin.echoMode = true;
            stdout.writeln();
            stdout.writeln(secret!.length);
            return 0;
          }),
        ],
        ['ask'],
      ).expectsQuestion('Password?', 's3cret');
      expect(result.output, 'Password? \n6\n');
    });

    test('expectsConfirmation and expectsChoice, in order', () async {
      String? kind;
      bool? sure;
      (await dartisan(
                app,
                [
                  asking((c) {
                    stdout.writeln('Which kind?');
                    stdout.writeln('  [1] idea');
                    stdout.writeln('  [2] todo');
                    stdout.write('> ');
                    kind = stdin.readLineSync();
                    stdout.write('Sure? (yes/no) [no] ');
                    sure = stdin.readLineSync() == 'yes';
                    return 0;
                  }),
                ],
                ['ask'],
              )
              .expectsChoice('Which kind?', 'todo', ['idea', 'todo'])
              .expectsConfirmation('Sure?', answer: true))
          .assertSuccessful();
      expect(kind, 'todo');
      expect(sure, isTrue);

      (await dartisan(
        app,
        [
          asking((c) {
            stdout.write('Sure? ');
            sure = stdin.readLineSync() == 'yes';
            return 0;
          }),
        ],
        ['ask'],
      ).expectsConfirmation('Sure?')).assertSuccessful();
      expect(sure, isFalse);
    });

    test('a question that was not expected fails the test where it is '
        'asked', () async {
      await expectLater(
        dartisan(
          app,
          [
            asking((c) {
              stdout.write('Delete everything? ');
              stdin.readLineSync();
              return 0;
            }),
          ],
          ['ask'],
        ),
        failsWith(
          '`dartisan ask` asked a question that was not expected:\n'
          '  Delete everything?\n',
        ),
      );
    });

    test('another question than the one expected fails the test', () async {
      await expectLater(
        dartisan(
          app,
          [
            asking((c) {
              stdout.write('Your age? ');
              stdin.readLineSync();
              return 0;
            }),
          ],
          ['ask'],
        ).expectsQuestion('Your name?', 'Taylor'),
        failsWith(
          '`dartisan ask` was expected to ask:\n'
          '  Your name?\n'
          'but it asked:\n'
          '  Your age?\n',
        ),
      );
    });

    test('a question is looked for in what was written since the previous '
        'answer', () async {
      await expectLater(
        dartisan(
              app,
              [
                asking((c) {
                  stdout.write('Your name? ');
                  stdin.readLineSync();
                  stdout.write('> ');
                  stdin.readLineSync();
                  return 0;
                }),
              ],
              ['ask'],
            )
            .expectsQuestion('Your name?', 'Ana')
            .expectsQuestion('Your name?', 'Bo'),
        failsWith(
          '`dartisan ask` was expected to ask:\n'
          '  Your name?\n'
          'but it asked:\n'
          '  >\n',
        ),
      );
    });

    test('a question is the prompt being answered, not an earlier line that '
        'holds the same words', () async {
      await expectLater(
        dartisan(
          app,
          [
            asking((c) {
              stdout.writeln('Your name? is asked at the end.');
              stdout.write('Your age? ');
              stdin.readLineSync();
              return 0;
            }),
          ],
          ['ask'],
        ).expectsQuestion('Your name?', 'Ana'),
        failsWith(
          '`dartisan ask` was expected to ask:\n'
          '  Your name?\n'
          'but it asked:\n'
          '  Your age?\n',
        ),
      );
    });

    test(
      'a question on the line above a bare prompt is the one asked',
      () async {
        String? name;
        (await dartisan(
          app,
          [
            asking((c) {
              stdout.writeln('Your name?');
              stdout.write('> ');
              name = stdin.readLineSync();
              return 0;
            }),
          ],
          ['ask'],
        ).expectsQuestion('Your name?', 'Ana')).assertSuccessful();
        expect(name, 'Ana');
      },
    );

    test('a choice offers its options on lines of their own, under its '
        'question', () async {
      // The option only in a banner, not offered.
      await expectLater(
        dartisan(
          app,
          [
            asking((c) {
              stdout.writeln('Kinds: idea, todo');
              stdout.write('Which kind?\n  [1] idea\n> ');
              stdin.readLineSync();
              return 0;
            }),
          ],
          ['ask'],
        ).expectsChoice('Which kind?', 'idea', ['idea', 'todo']),
        failsWith(contains('without the option "todo"')),
      );
      // An option that is a part of another one's line is not offered.
      await expectLater(
        dartisan(
          app,
          [
            asking((c) {
              stdout.write('Which kind?\n  [1] idea\n  [2] todo later\n> ');
              stdin.readLineSync();
              return 0;
            }),
          ],
          ['ask'],
        ).expectsChoice('Which kind?', 'idea', ['idea', 'todo']),
        failsWith(contains('without the option "todo"')),
      );
      // The question only in a banner, another one over the options.
      await expectLater(
        dartisan(
          app,
          [
            asking((c) {
              stdout.writeln('Which kind? comes next.');
              stdout.write('Which size?\n  [1] idea\n  [2] todo\n> ');
              stdin.readLineSync();
              return 0;
            }),
          ],
          ['ask'],
        ).expectsChoice('Which kind?', 'idea', ['idea', 'todo']),
        failsWith(
          '`dartisan ask` was expected to ask:\n'
          '  Which kind?\n'
          'but it asked:\n'
          '  Which size?\n'
          '    [1] idea\n'
          '    [2] todo\n'
          '  >\n',
        ),
      );
      // An option on a line of its own, but not next to the prompt.
      await expectLater(
        dartisan(
          app,
          [
            asking((c) {
              stdout.writeln('todo');
              stdout.write('Which kind?\n  [1] idea\n> ');
              stdin.readLineSync();
              return 0;
            }),
          ],
          ['ask'],
        ).expectsChoice('Which kind?', 'idea', ['idea', 'todo']),
        failsWith(contains('without the option "todo"')),
      );
      // The question over the options, under them a prompt with words.
      (await dartisan(
            app,
            [
              asking((c) {
                stdout.write(
                  'Which kind?\n  [1] idea\n  [2] todo\nYour pick: ',
                );
                stdin.readLineSync();
                return 0;
              }),
            ],
            ['ask'],
          ).expectsChoice('Which kind?', 'idea', ['idea', 'todo']))
          .assertSuccessful();
      // Options without a list marker.
      (await dartisan(
            app,
            [
              asking((c) {
                stdout.write('Which kind?\nidea\ntodo\n> ');
                stdin.readLineSync();
                return 0;
              }),
            ],
            ['ask'],
          ).expectsChoice('Which kind?', 'idea', ['idea', 'todo']))
          .assertSuccessful();
      // Options listed above a prompt that holds the question.
      (await dartisan(
            app,
            [
              asking((c) {
                stdout.write('  1) idea\n  2) todo\nWhich kind? ');
                stdin.readLineSync();
                return 0;
              }),
            ],
            ['ask'],
          ).expectsChoice('Which kind?', 'idea', ['idea', 'todo']))
          .assertSuccessful();
    });

    test('reading stdin as a stream or byte by byte fails clearly', () async {
      await expectLater(
        dartisan(
          app,
          [
            asking((c) async {
              await stdin.first;
              return 0;
            }),
          ],
          ['ask'],
        ),
        failsWith(
          '`dartisan ask` read stdin as a stream, which a test does not '
          'answer: only stdin.readLineSync() gets the answers of '
          'expectsQuestion and its siblings.',
        ),
      );
      await expectLater(
        dartisan(
          app,
          [
            asking((c) {
              stdin.readByteSync();
              return 0;
            }),
          ],
          ['ask'],
        ),
        failsWith(
          '`dartisan ask` read stdin byte by byte, which a test does not '
          'answer: only stdin.readLineSync() gets the answers of '
          'expectsQuestion and its siblings.',
        ),
      );
    });

    test('a choice that does not offer an expected option fails', () async {
      await expectLater(
        dartisan(
          app,
          [
            asking((c) {
              stdout.write('Which kind?\n  [1] idea\n> ');
              stdin.readLineSync();
              return 0;
            }),
          ],
          ['ask'],
        ).expectsChoice('Which kind?', 'idea', ['idea', 'todo']),
        failsWith(
          '`dartisan ask` asked:\n'
          '  Which kind?\n'
          'without the option "todo":\n'
          '  Which kind?\n'
          '    [1] idea\n'
          '  >\n',
        ),
      );
    });

    test('an expected question that was never asked fails the test', () async {
      await expectLater(
        dartisan(
          app,
          [asking((c) => 0)],
          ['ask'],
        ).expectsQuestion('Your name?', 'Taylor').expectsConfirmation('Sure?'),
        failsWith(
          '`dartisan ask` did not ask:\n'
          '  Your name?\n'
          '  Sure?\n'
          'Output: none\n'
          'Error output: none\n',
        ),
      );
    });

    test('a failure the command caught still fails the test', () async {
      await expectLater(
        dartisan(
          app,
          [
            asking((c) {
              try {
                stdout.write('Delete everything? ');
                stdin.readLineSync();
              } on Object {
                // A command that swallows every error.
              }
              return 0;
            }),
          ],
          ['ask'],
        ),
        failsWith(contains('asked a question that was not expected')),
      );
    });

    test('the command cannot be changed once it runs', () async {
      final pending = dartisan(app, [asking((c) => 0)], ['ask']);
      await pending;
      expect(
        () => pending.expectsQuestion('Late?', 'no'),
        throwsA(isA<StateError>()),
      );
    });
  });

  group('the test application (refreshDatabase)', () {
    final db = refreshDatabase(build);

    db.test('a DaravelCommand sees the rows of the test', () async {
      await DB.table('notes').insert({'text': 'seeded'});
      (await db.dartisan(
        [NotesCommand.new],
        ['notes', 'count'],
      )).assertSuccessful().expectsOutput('1 notes');
      (await db.dartisan([NotesCommand.new], ['notes'])).expectsTable(
        ['Text', 'Id'],
        [
          ['seeded', 1],
        ],
      );
    });

    db.test('the transaction was rolled back', () async {
      await assertDatabaseCount('notes', 0);
    });

    db.test('refuses without --force', () async {
      await DB.table('notes').insert({'text': 'kept'});
      (await db.dartisan([NotesCommand.new], ['notes', 'purge']))
          .assertExitCode(1)
          .expectsErrorOutputToContain('--force')
          .doesntExpectOutput();
      await assertDatabaseCount('notes', 1);
      (await db.dartisan(
        [NotesCommand.new],
        ['notes', 'purge', '--force'],
      )).assertSuccessful();
      await assertDatabaseCount('notes', 0);
    });

    db.test('up runs in the test application and leaves it running', () async {
      await DB.table('notes').insert({'text': 'kept'});
      (await db.dartisan(
        [(createApp) => UpCommand(createApp: createApp)],
        ['up'],
      )).assertSuccessful().expectsOutput('Application is already up.');
      await assertDatabaseCount('notes', 1);
      expect(db.app.booted, isTrue);
    });

    db.test(
      'doctor runs in the test application and leaves it running',
      () async {
        await DB.table('notes').insert({'text': 'kept'});
        final result = await db.dartisan([DoctorCommand.new], ['doctor']);
        result
            .expectsOutputToContain('Application boots')
            .doesntExpectErrorOutput();
        await assertDatabaseCount('notes', 1);
      },
    );

    db.test('answers secret() without showing the answer', () async {
      final result = await db
          .dartisan([NotesCommand.new], ['notes', 'login'])
          .expectsQuestion('Token?', 's3cret');
      result.assertSuccessful().doesntExpectOutputToContain('s3cret');
      expect(result.output, 'Token? \n6 characters\n');
    });

    db.test('answers the prompts of ConsolePrompts', () async {
      (await db
              .dartisan([NotesCommand.new], ['notes', 'add'])
              .expectsQuestion('What does the note say?', 'Buy milk')
              .expectsChoice('Which kind?', 'todo', ['idea', 'todo'])
              .expectsConfirmation('Save "Buy milk" as todo?', answer: true))
          .assertSuccessful()
          .expectsOutput('Saved.');
      await assertDatabaseHas('notes', {'text': 'todo: Buy milk'});

      (await db
              .dartisan([NotesCommand.new], ['notes', 'add'])
              .expectsQuestion('What does the note say?', 'x')
              .expectsChoice('Which kind?', '1')
              .expectsConfirmation('Save "x" as idea?'))
          .assertFailed()
          .expectsOutput('Nothing saved.');
    });
  });
}
