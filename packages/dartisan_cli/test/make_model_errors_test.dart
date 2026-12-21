import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:dartisan_cli/dartisan_cli.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// How `make:model` names what it refused (#925): a class another model
/// file declares is the name's fault, not `--path`'s.
void main() {
  late Directory root;

  setUp(() {
    root = Directory.systemTemp.createTempSync('make_model_errors');
    File(p.join(root.path, 'pubspec.yaml')).writeAsStringSync('name: demo\n');
    Directory(p.join(root.path, 'bootstrap')).createSync();
    final billing = Directory(p.join(root.path, 'lib/app/billing/models'))
      ..createSync(recursive: true);
    File(p.join(billing.path, 'invoice.dart')).writeAsStringSync(
      "import 'package:daravel/daravel.dart';\n\n"
      'final class Invoice extends Model {}\n',
    );
  });
  tearDown(() => root.deleteSync(recursive: true));

  /// The exit code of `dartisan [args]` in the project, and what it wrote
  /// to stderr.
  Future<(int, String)> run(List<String> args) async {
    final errors = StringBuffer();
    final code = await IOOverrides.runZoned(
      () => DartisanRunner(
        () => Application.configure(basePath: root.path).create(),
      ).execute(args),
      getCurrentDirectory: () => root,
      stdout: () => _Captured(StringBuffer()),
      stderr: () => _Captured(errors),
    );
    return (code, '$errors');
  }

  test('a class another model file declares, without --path, is not '
      'reported as a --path error', () async {
    final (code, errors) = await run(['make:model', 'Invoice']);
    expect(code, 64);
    // The first line is the message; the usage after it lists --path.
    expect(
      errors.split('\n').first,
      startsWith('lib/app/billing/models/invoice.dart already declares'),
    );
  });

  test('nor with a --path that is a models folder', () async {
    final (code, errors) = await run([
      'make:model',
      'Invoice',
      '--path=lib/app/sales/models',
    ]);
    expect(code, 64);
    expect(
      errors.split('\n').first,
      startsWith('lib/app/billing/models/invoice.dart already declares'),
    );
  });

  test(
    'a --path that is not a models folder is still a --path error',
    () async {
      final (code, errors) = await run([
        'make:model',
        'Payment',
        '--path=lib/app/billing',
      ]);
      expect(code, 64);
      expect(
        errors.split('\n').first,
        startsWith('--path: Not a models folder'),
      );
    },
  );
}

final class _Captured implements Stdout {
  _Captured(this._text);

  final StringBuffer _text;

  @override
  void write(Object? object) => _text.write(object);

  @override
  void writeln([Object? object = '']) => _text.writeln(object);

  @override
  String toString() => '$_text';

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}
