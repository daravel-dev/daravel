import 'dart:io';

import 'package:dartisan_cli/dartisan_cli.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../../daravel/test/support/temp_directory.dart';

/// The global `dartisan` inside a project that does not compile: a project
/// of one package without dependencies, so `dart run` needs no network.
void main() {
  late Directory root;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('dartisan_global_');
    File(p.join(root.path, 'pubspec.yaml'))
        .writeAsStringSync('name: shop\nenvironment:\n  sdk: ^3.14.0\n');
    Directory(p.join(root.path, 'bootstrap')).createSync();
    Directory(p.join(root.path, 'bin')).createSync();
    final got = await Process.run(dartExecutable(), const [
      'pub',
      'get',
      '--offline',
    ], workingDirectory: root.path);
    expect(got.exitCode, 0, reason: '${got.stderr}');
  });
  tearDown(() => deleteTempDirectory(root));

  void projectCli(String source) =>
      File(p.join(root.path, 'bin', 'dartisan.dart')).writeAsStringSync(source);

  /// The exit code of `dartisan [args]` in the project, and what the global
  /// command itself wrote on standard error.
  Future<(int, String)> dartisan(List<String> args) async {
    final err = _Sink();
    addTearDown(err.close);
    final code = await IOOverrides.runZoned(
      () => GlobalDartisanRunner().execute(
        args,
        environment: const {},
        directory: root.path,
      ),
      stderr: () => err,
    );
    return (code, '${err.text}');
  }

  test('migrate says how to get to the tables when the application does not '
      'compile', () async {
    projectCli('class Order {}\nvoid main() => print(Order().total);\n');
    for (final command in ['migrate', 'migrate:fresh']) {
      final (code, err) = await dartisan([command]);
      expect(code, 254);
      expect(err, contains('$command compiles the whole application'));
      expect(err, contains('dartisan model:sync'));
      expect(err, contains('routes/'));
    }
    // It is about migrating only.
    expect((await dartisan(['route:list'])).$2, isEmpty);
  });

  /// `dartisan [args]` as the project's own `dartisan_cli` runs it.
  Future<int> inPackage(List<String> args) => IOOverrides.runZoned(
    () => GlobalDartisanRunner().execute(
      args,
      environment: const {GlobalDartisanRunner.inProjectPackage: '1'},
    ),
    getCurrentDirectory: () => root,
  );

  test('the generators write without compiling the application', () async {
    projectCli('class Order {}\nvoid main() => print(Order().total);\n');
    expect(await inPackage(['make:model', 'Order', '-m']), 0);
    expect(await inPackage(['make:policy', 'Order', '--model=Order']), 0);
    expect(await inPackage(['make:command', 'PruneOrders']), 0);
    String read(String path) =>
        File(p.join(root.path, path)).readAsStringSync();
    expect(read('lib/app/models/order.dart'), contains('class Order '));
    expect(read('bootstrap/migrations.dart'), contains('CreateOrdersTable()'));
    expect(
      read('bootstrap/policies.dart'),
      contains('gate.policy<Order>(const OrderPolicy())'),
    );
    expect(read('bootstrap/commands.dart'), contains('PruneOrders'));
    // As bin/dartisan.dart answers: 1 for nothing written, 64 for usage.
    expect(await inPackage(['make:policy', 'Order', '--model=Order']), 1);
    expect(await inPackage(['make:observer', 'Order']), 64);
  });

  test('make:e2e is one of them, and a flag before a command hides none', () {
    bool delegates(List<String> args) =>
        GlobalDartisanRunner.delegates(args, inProject: true);
    expect(delegates(['make:e2e', 'AuthFlow']), isFalse);
    expect(delegates(['--no-color', 'make:model', 'Post']), isFalse);
    expect(delegates(['--ansi', 'new', 'blog']), isFalse);
    expect(delegates(['--no-color', 'help', 'upgrade']), isFalse);
    expect(delegates(['help', '--no-color', 'upgrade']), isFalse);
    expect(delegates(['--no-color', 'migrate']), isTrue);
    expect(delegates(['--no-color']), isTrue);
    expect(delegates(['help', 'migrate']), isTrue);
  });

  test('a migrate that ran and failed gets no such advice', () async {
    projectCli("import 'dart:io';\nvoid main() => exitCode = 1;\n");
    expect(await dartisan(['migrate']), (1, ''));
  });

  test(
    'source commands outside a project report one line and exit 1',
    () async {
      final outside = await Directory.systemTemp.createTemp(
        'dartisan_outside_',
      );
      addTearDown(() => deleteTempDirectory(outside));
      for (final args in [
        ['check'],
        ['request:sync'],
        ['model:sync'],
        ['key:generate'],
        ['stub:publish'],
      ]) {
        final err = _Sink();
        addTearDown(err.close);
        final code = await IOOverrides.runZoned(
          () => GlobalDartisanRunner().execute(
            args,
            environment: const {},
            directory: outside.path,
          ),
          stderr: () => err,
        );
        expect(code, 1, reason: args.join(' '));
        expect('${err.text}', contains('Not inside a Daravel project'));
        expect('${err.text}', isNot(contains('#0')));
      }
    },
  );
}

final class _Sink implements Stdout {
  final StringBuffer text = StringBuffer();

  @override
  void writeln([Object? object = '']) => text.writeln(object);

  @override
  Future<void> close() async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
