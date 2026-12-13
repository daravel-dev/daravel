import 'dart:io';

import 'package:args/args.dart';
import 'package:args/command_runner.dart';
import 'package:daravel/daravel.dart';
import 'package:dartisan_cli/dartisan_cli.dart';
import 'package:test/test.dart';

/// Records the arguments it is run with.
final class EchoCommand extends Command<int> {
  EchoCommand(AppFactory _);

  static final List<List<String>> runs = [];

  @override
  final ArgParser argParser = ArgParser.allowAnything();

  @override
  String get name => 'echo:args';

  @override
  String get description => 'Record the arguments.';

  @override
  Future<int> run() async {
    runs.add(argResults!.rest);
    return 0;
  }
}

/// `DartisanRunner.runNamed`, the scheduler's command runner under
/// `schedule:run`, `schedule:work` and `serve`: a scheduled command string
/// with a blank in it is split there, at run time, as Laravel's shell
/// splits `$schedule->command('queue:prune-batches --hours=48')`.
void main() {
  late Directory dir;

  setUp(() {
    EchoCommand.runs.clear();
    dir = Directory.systemTemp.createTempSync('run_named_');
  });

  tearDown(() => dir.deleteSync(recursive: true));

  Application app({void Function(Schedule schedule)? schedule}) {
    final builder = Application.configure(basePath: dir.path)
        .withEnv({'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .withLogLevel(LogLevel.critical);
    return (schedule == null ? builder : builder.withSchedule(schedule))
        .create();
  }

  DartisanRunner runner() => DartisanRunner(app, commands: [EchoCommand.new]);

  test(
    'a command string is split as a shell splits it; the list follows',
    () async {
      final dartisan = runner();
      Future<List<String>> words(String line, [List<String> args = const []]) =>
          dartisan.runNamed(line, args).then((code) {
            expect(code, 0);
            return EchoCommand.runs.removeLast();
          });
      expect(await words('echo:args', ['a b']), ['a b']);
      expect(await words('echo:args --hours=48'), ['--hours=48']);
      expect(
        await words('  echo:args "Ana Maria"  --subject=\'Hi there\' ', [
          '--force',
        ]),
        ['Ana Maria', '--subject=Hi there', '--force'],
      );
      expect(await words(r'echo:args b\ c'), ['b c']);
      expect(await words(r'echo:args "b \"c\" \n" d'), [r'b "c" \n', 'd']);
      expect(await words(r"echo:args 'b \c' '' x"), [r'b \c', '', 'x']);
      expect(await words('echo:args\ta\nb'), ['a', 'b']);
      // No shell operators: passed on as arguments.
      expect(await words('echo:args > out.txt ; x | y # z'), [
        '>',
        'out.txt',
        ';',
        'x',
        '|',
        'y',
        '#',
        'z',
      ]);
      expect(await words(r'echo:args $HOME *'), [r'$HOME', '*']);
    },
  );

  test('a quote left open or a backslash at the end throws, naming the '
      'command string', () async {
    final dartisan = runner();
    await expectLater(
      dartisan.runNamed('echo:args "Ana', const []),
      throwsA(
        isA<ArgumentError>().having(
          (e) => e.message,
          'message',
          'The scheduled command [echo:args "Ana] has a " quote left open.',
        ),
      ),
    );
    await expectLater(
      dartisan.runNamed(r'echo:args a\', const []),
      throwsA(
        isA<ArgumentError>().having(
          (e) => e.message,
          'message',
          r'The scheduled command [echo:args a\] ends with a backslash.',
        ),
      ),
    );
    expect(EchoCommand.runs, isEmpty);
  });

  test('an application whose schedule holds an open quote boots; only that '
      'task fails, and every task keeps the string it was given', () async {
    final application = app(
      schedule: (schedule) {
        schedule.command('echo:args first --x=1').everyMinute();
        schedule.command("echo:args 'open").everyMinute();
        schedule.command('echo:args', ['last']).everyMinute();
      },
    );
    await application.boot();
    try {
      final results = await application.run(
        () => application
            .scheduler(commandRunner: runner().runNamed)
            .run(DateTime.utc(2026, 12, 14)),
      );
      expect(
        [for (final r in results) (r.task.name, r.ran)],
        [
          ('echo:args first --x=1', true),
          ("echo:args 'open", true),
          ('echo:args last', true),
        ],
      );
      expect(results[0].error, isNull);
      expect(
        results[1].error,
        isA<ArgumentError>().having(
          (e) => e.message,
          'message',
          "The scheduled command [echo:args 'open] has a ' quote left open.",
        ),
      );
      expect(results[2].error, isNull);
      expect(EchoCommand.runs, [
        ['first', '--x=1'],
        ['last'],
      ]);
    } finally {
      await application.shutdown();
    }
  });
}
