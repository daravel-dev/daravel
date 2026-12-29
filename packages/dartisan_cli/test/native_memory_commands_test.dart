// ignore_for_file: invalid_use_of_internal_member (the call it stands for)

import 'dart:async';
import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:daravel/daravel.dart';
import 'package:daravel/src/foundation/native_memory.dart';
import 'package:dartisan_cli/dartisan_cli.dart';
import 'package:test/test.dart';

/// The commands that run for long have the memory of large buffers given back
/// to the system, as the server does (`NativeMemory`).
void main() {
  late int Function(int, int)? own;
  late Map<int, int> asked;

  setUp(() {
    own = NativeMemory.mallopt;
    asked = {};
    NativeMemory.mallopt = (option, value) => asked[option] = value;
  });
  tearDown(() => NativeMemory.mallopt = own);

  Application Function() appWith(Map<String, String> env) =>
      () => Application.configure(basePath: Directory.systemTemp.path)
          .withEnv({
            'APP_ENV': 'testing',
            'DB_DATABASE': ':memory:',
            'QUEUE_CONNECTION': 'memory',
            ...env,
          })
          .withLogLevel(LogLevel.critical)
          .create();

  for (final (name, run) in <(String, Future<int> Function(AppFactory))>[
    (
      'queue:work',
      (app) => DartisanRunner(app).execute(['queue:work', '--stop-when-empty']),
    ),
    (
      'schedule:work',
      (app) async {
        final runner = CommandRunner<int>('dartisan', 'test')
          ..addCommand(
            ScheduleWorkCommand.withHooks(
              app,
              DartisanRunner(app),
              watchSignals: (stop) {
                Timer.run(stop);
                return () async {};
              },
            ),
          );
        return (await runner.run(['schedule:work']))!;
      },
    ),
  ]) {
    test('$name asks for it', () async {
      expect(await run(appWith(const {})), 0);
      expect(asked, hasLength(3));
    });

    test('$name does not with MEMORY_GIVE_BACK=false', () async {
      expect(await run(appWith(const {'MEMORY_GIVE_BACK': 'false'})), 0);
      expect(asked, isEmpty);
    });
  }
}
