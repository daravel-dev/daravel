import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:daravel/daravel.dart';
import 'package:dartisan_cli/dartisan_cli.dart';
import 'package:path/path.dart' as p;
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

const String _model = '''
import 'package:daravel/daravel.dart';

final class Note extends Model {
  static final ModelDefinition<Note> definition = ModelDefinition<Note>(
    table: 'notes',
    factory: Note.new,
  );

  @override
  ModelDefinition<Note> get modelDefinition => Note.definition;

  // <dartisan:accessors>
  // </dartisan:accessors>
}
''';

/// `model:sync --check` writes nothing and exits 1 while a model is out of
/// date with the schema, as `request:sync --check` does: a CI gate.
void main() {
  late Directory root;
  late File model;

  setUp(() {
    root = Directory.systemTemp.createTempSync('dartisan_model_sync_check');
    File(p.join(root.path, 'pubspec.yaml')).writeAsStringSync('name: demo\n');
    Directory(p.join(root.path, 'bootstrap')).createSync();
    model = File(p.join(root.path, 'lib', 'app', 'models', 'note.dart'))
      ..createSync(recursive: true)
      ..writeAsStringSync(_model);
  });
  tearDown(() => root.deleteSync(recursive: true));

  Application createApp() => Application.configure(basePath: root.path)
      .withEnv({
        'APP_ENV': 'testing',
        'DB_DATABASE': p.join(root.path, 'database.sqlite'),
      })
      .withMigrations(const [CreateNotes()])
      .create();

  Future<int> run(List<String> args) async {
    final runner = CommandRunner<int>('dartisan', 'test')
      ..addCommand(MigrateCommand(createApp))
      ..addCommand(ModelSyncCommand(createApp));
    return await IOOverrides.runZoned<Future<int?>>(
          () => runner.run(args),
          getCurrentDirectory: () => root,
        ) ??
        0;
  }

  test('--check fails while out of date and writes nothing', () async {
    expect(await run(['migrate']), 0);
    expect(await run(['model:sync', '--boot', '--check']), 1);
    expect(model.readAsStringSync(), _model, reason: 'nothing written');
    expect(await run(['model:sync', '--boot']), 0);
    expect(model.readAsStringSync(), contains('String get text'));
    expect(await run(['model:sync', '--boot', '--check']), 0);
  });

  test('a model whose table does not exist fails the run', () async {
    expect(await run(['model:sync', '--boot']), 1);
    expect(await run(['model:sync', '--boot', '--check']), 1);
    expect(await run(['model:sync', '--boot', '--dry-run']), 1);
    expect(await run(['model:sync', '--boot', 'Note']), 1);
  });

  test('the other models are still written when one has no table', () async {
    expect(await run(['migrate']), 0);
    File(p.join(model.parent.path, 'order.dart')).writeAsStringSync(
      _model.replaceAll('Note', 'Order').replaceAll('notes', 'orders'),
    );
    expect(await run(['model:sync', '--boot']), 1);
    expect(model.readAsStringSync(), contains('String get text'));
    // Asked for the one that has its table, the run did what it was told.
    expect(await run(['model:sync', '--boot', 'Note']), 0);
  });

  test('a missing table is not taken for one of another connection', () async {
    expect(await run(['migrate']), 0);
    final order = File(p.join(model.parent.path, 'order.dart'));
    final source = _model
        .replaceAll('Note', 'Order')
        .replaceAll('notes', 'orders');
    for (final text in [
      // The typed token of a column of that name.
      source.replaceFirst(
        '  // </dartisan:accessors>',
        "  static const cols = (connection: ModelColumn<Order, String>('connection'));\n"
            '  // </dartisan:accessors>',
      ),
      // Another query of the file.
      source.replaceFirst(
        '  // <dartisan:accessors>',
        "  static void old() => DB.table('orders', connection: 'legacy');\n\n"
            '  // <dartisan:accessors>',
      ),
      // The default connection, by its name.
      source.replaceFirst(
        "table: 'orders',",
        "table: 'orders', connection: 'sqlite',",
      ),
    ]) {
      order.writeAsStringSync(text);
      expect(await run(['model:sync', '--boot', '--check', 'Order']), 1);
      expect(await run(['model:sync', '--boot']), 1, reason: text);
    }
  });

  test('a model that is not synced from this database does not', () async {
    expect(await run(['migrate']), 0);
    // On another connection: model:sync reads the default one only.
    File(p.join(model.parent.path, 'legacy_order.dart')).writeAsStringSync(
      _model
          .replaceAll('Note', 'LegacyOrder')
          .replaceAll("table: 'notes',", "table: 'o', connection: 'legacy',"),
    );
    // Without the region model:sync writes nothing in it.
    File(p.join(model.parent.path, 'view_row.dart')).writeAsStringSync(
      _model
          .replaceAll('Note', 'ViewRow')
          .replaceAll('notes', 'view_rows')
          .replaceAll(RegExp('  // </?dartisan:accessors>\n'), ''),
    );
    expect(await run(['model:sync', '--boot']), 0);
    expect(await run(['model:sync', '--boot', '--check']), 0);
  });
}
