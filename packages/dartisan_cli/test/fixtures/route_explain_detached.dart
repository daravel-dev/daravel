import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:dartisan_cli/dartisan_cli.dart';

final class _BootProvider extends ServiceProvider {
  @override
  void boot(Container container) {
    runDetached(() {
      // ignore: avoid_print
      print('detached print');
      stdout.writeln('detached stdout');
    }, name: 'boot diagnostics');
  }
}

Future<void> main(List<String> args) async {
  final runner = DartisanRunner(
    () =>
        Application.configure(basePath: Directory.systemTemp.path)
            .withEnv({'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
            .withProviders([_BootProvider()])
            .withRouting(web: (router) => router.get('/ready', (_) => 'ok'))
            .create(),
  );
  exitCode = await runner.execute(args);
}
