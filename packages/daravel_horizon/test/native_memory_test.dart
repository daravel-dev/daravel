// ignore_for_file: invalid_use_of_internal_member (the call it stands for)

import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:daravel/daravel.dart';
import 'package:daravel/src/foundation/native_memory.dart';
import 'package:daravel_horizon/commands.dart';
import 'package:daravel_horizon/daravel_horizon.dart';
import 'package:test/test.dart';

/// What a worker would boot: none is started here.
Application _never() => throw UnimplementedError();

/// `horizon` runs for long, so it has the memory of large buffers given back
/// to the system, as the server and `queue:work` do. Disabled here: it says
/// so and ends, with nothing started.
void main() {
  late int Function(int, int)? own;
  late Map<int, int> asked;

  setUp(() {
    own = NativeMemory.mallopt;
    asked = {};
    NativeMemory.mallopt = (option, value) => asked[option] = value;
  });
  tearDown(() => NativeMemory.mallopt = own);

  Future<void> horizon(Map<String, String> env) async {
    final runner = CommandRunner<int>('dartisan', 'test');
    for (final factory in horizonCommands) {
      runner.addCommand(
        factory(
          () => Application.configure(basePath: Directory.systemTemp.path)
              .withEnv({
                'APP_ENV': 'testing',
                'DB_DATABASE': ':memory:',
                'HORIZON_ENABLED': 'false',
                ...env,
              })
              .withLogLevel(LogLevel.critical)
              .withHorizon(createApp: _never, plans: const [])
              .create(),
        ),
      );
    }
    expect(await runner.run(['horizon']), 1);
  }

  test('horizon asks for it', () async {
    await horizon(const {});
    expect(asked, hasLength(3));
  });

  test('horizon does not with MEMORY_GIVE_BACK=false', () async {
    await horizon(const {'MEMORY_GIVE_BACK': 'false'});
    expect(asked, isEmpty);
  });
}
