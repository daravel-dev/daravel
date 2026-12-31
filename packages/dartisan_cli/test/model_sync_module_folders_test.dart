import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:daravel/daravel.dart';
import 'package:dartisan_cli/dartisan_cli.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

final class CreateTables extends Migration {
  const CreateTables();

  @override
  String get name => '2026_01_01_000000_create_tables';

  @override
  Future<void> up(SchemaBuilder schema) async {
    await schema.create('users', (t) {
      t.id();
      t.string('name');
    });
    await schema.create('assessments', (t) {
      t.id();
      t.string('title');
    });
    await schema.create('sessions', (t) {
      t.id();
      t.foreignId('assessment_id').constrained();
      t.foreignId('user_id').constrained();
    });
  }

  @override
  Future<void> down(SchemaBuilder schema) async {
    await schema.dropIfExists('sessions');
    await schema.dropIfExists('assessments');
    await schema.dropIfExists('users');
  }
}

String _model(String className, String table) => renderStub(
  builtInStubs['model']!,
  {'class': className, 'table': table, 'softDeletes': ''},
);

/// `model:sync` reads every `models` folder under `lib/app`: a subfolder
/// of `lib/app/models` and the folder of a module, and imports a model of
/// another folder relative to the file (#480).
void main() {
  late Directory root;
  const files = {
    'user': 'lib/app/models/user.dart',
    'session': 'lib/app/models/exam/session.dart',
    'assessment': 'lib/app/assessments/models/assessment.dart',
  };
  File model(String name) => File(p.join(root.path, files[name]));

  setUp(() {
    root = Directory.systemTemp.createTempSync('dartisan_module_models');
    File(p.join(root.path, 'pubspec.yaml')).writeAsStringSync('name: demo\n');
    Directory(p.join(root.path, 'bootstrap')).createSync();
    for (final (name, className, table) in [
      ('user', 'User', 'users'),
      ('session', 'Session', 'sessions'),
      ('assessment', 'Assessment', 'assessments'),
    ]) {
      model(name)
        ..createSync(recursive: true)
        ..writeAsStringSync(_model(className, table));
    }
    // Not a models folder: never synced.
    File(p.join(root.path, 'lib/app/assessments/services/grader.dart'))
      ..createSync(recursive: true)
      ..writeAsStringSync(_model('Grader', 'users'));
  });
  tearDown(() => root.deleteSync(recursive: true));

  Application createApp() => Application.configure(basePath: root.path)
      .withEnv({
        'APP_ENV': 'testing',
        'DB_DATABASE': p.join(root.path, 'database.sqlite'),
      })
      .withMigrations(const [CreateTables()])
      .create();

  Future<(int, String)> run(List<String> args) async {
    final runner = CommandRunner<int>('dartisan', 'test')
      ..addCommand(MigrateCommand(createApp))
      ..addCommand(ModelSyncCommand(createApp));
    // ignore: close_sinks (stdout of the zone, never opened)
    final out = _Capture();
    final code =
        await IOOverrides.runZoned<Future<int?>>(
          () => runner.run(args),
          getCurrentDirectory: () => root,
          stdout: () => out,
        ) ??
        0;
    return (code, out.buffer.toString());
  }

  test('every models folder is synced; a typed id of another folder is '
      'imported relative to the file', () async {
    expect((await run(['migrate'])).$1, 0);
    final grader = File(
      p.join(root.path, 'lib/app/assessments/services/grader.dart'),
    ).readAsStringSync();
    final (code, out) = await run(['model:sync', '--boot', '--typed-ids']);
    expect(code, 0, reason: out);
    for (final name in files.keys) {
      expect(out, isNot(contains('no // <dartisan:accessors>')), reason: name);
    }
    expect(model('user').readAsStringSync(), contains('String get name'));
    expect(
      model('assessment').readAsStringSync(),
      contains('String get title'),
    );
    final session = model('session').readAsStringSync();
    expect(
      session,
      allOf([
        contains("AssessmentId get assessmentId => getAttr('assessment_id');"),
        contains("UserId get userId => getAttr('user_id');"),
        contains("import '../../assessments/models/assessment.dart';"),
        contains("import '../user.dart';"),
      ]),
    );
    // Each import names a file that is there.
    for (final uri in [
      '../../assessments/models/assessment.dart',
      '../user.dart',
    ]) {
      expect(
        File(p.normalize(p.join(model('session').parent.path, uri)))
            .existsSync(),
        isTrue,
        reason: uri,
      );
    }
    expect(
      out,
      contains(
        "Session: added import '../../assessments/models/assessment.dart' "
        'to session.dart.',
      ),
    );
    expect(
      File(p.join(root.path, 'lib/app/assessments/services/grader.dart'))
          .readAsStringSync(),
      grader,
    );
    // Named by class, wherever it is; up to date on a second run.
    final (again, againOut) = await run(['model:sync', '--boot', 'Session']);
    expect(again, 0);
    expect(againOut, contains('Session: up to date.'));
    expect((await run(['model:sync', '--boot', '--check'])).$1, 0);

    // --reset-regions empties the regions of every models folder.
    final (reset, resetOut) = await run(['model:sync', '--reset-regions']);
    expect(reset, 0);
    expect(
      resetOut,
      contains('../assessments/models/assessment.dart: the accessors region'),
    );
    expect(
      model('assessment').readAsStringSync(),
      isNot(contains('String get title')),
    );
  });
  test('--reset-regions empties every model that is named', () async {
    expect((await run(['migrate'])).$1, 0);
    expect((await run(['model:sync', '--boot'])).$1, 0);
    bool filled(String name) =>
        model(name).readAsStringSync().contains('getAttr(');
    expect(['user', 'session', 'assessment'].map(filled), everyElement(isTrue));
    final (code, _) = await run([
      'model:sync', '--reset-regions', 'User', 'Session', //
    ]);
    expect(code, 0);
    expect(
      [
        'user',
        'session',
        'assessment',
      ].map((name) => model(name).readAsStringSync().contains('getAttr(')),
      [false, false, true],
    );
    // A name that no model has is told, as a sync tells it.
    final (unknown, out) = await run([
      'model:sync', '--reset-regions', 'Assessment', 'Usr', //
    ]);
    expect(unknown, 1);
    expect(out, contains('Model [usr] not found.'));
    expect(out, contains('assessment.dart: the accessors region'));
  });
  test('one model class in two model files is refused with both paths, '
      'before anything is written (#480)', () async {
    expect((await run(['migrate'])).$1, 0);
    final twin = File(p.join(root.path, 'lib/app/exam/models/user.dart'))
      ..createSync(recursive: true)
      ..writeAsStringSync(_model('User', 'users'));
    final before = model('user').readAsStringSync();
    // ignore: close_sinks (stderr of the zone, never opened)
    final err = _Capture();
    final code = await IOOverrides.runZoned<Future<int?>>(
      () => (CommandRunner<int>(
        'dartisan',
        'test',
      )..addCommand(ModelSyncCommand(createApp))).run(['model:sync', '--boot']),
      getCurrentDirectory: () => root,
      // ignore: close_sinks (stdout of the zone, never opened)
      stdout: () => _Capture(),
      stderr: () => err,
    );
    expect(code, 1);
    expect(
      err.buffer.toString(),
      allOf(
        contains('The model User is declared by 2 files'),
        contains('lib/app/exam/models/user.dart'),
        contains('lib/app/models/user.dart'),
      ),
    );
    expect(model('user').readAsStringSync(), before);
    expect(twin.readAsStringSync(), _model('User', 'users'));
  });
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
