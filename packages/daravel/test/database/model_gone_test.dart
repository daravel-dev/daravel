import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

// What a model without a row does, new or deleted, as Laravel's Model:
// update() writes nothing (Model.php, `update`), refresh() gives the model
// back (`refresh`), save() inserts it (`save`).

final class _Paper extends Model {
  static final ModelDefinition<_Paper> definition = ModelDefinition<_Paper>(
    table: 'papers',
    factory: _Paper.new,
    fillable: ['title'],
  );

  @override
  ModelDefinition<_Paper> get modelDefinition => _Paper.definition;
}

final class _Draft extends Model {
  static final ModelDefinition<_Draft> definition = ModelDefinition<_Draft>(
    table: 'drafts',
    factory: _Draft.new,
    fillable: ['id', 'title'],
    keyType: KeyType.manualInt,
    softDeletes: true,
    observers: const [_DraftEar()],
  );

  static final List<String> heard = [];
  static Future<void> Function(ModelEvent event, _Draft model)? act;

  @override
  ModelDefinition<_Draft> get modelDefinition => _Draft.definition;
}

final class _DraftEar extends ModelObserver<_Draft> {
  const _DraftEar();

  @override
  Future<bool?> handle(ModelEvent event, _Draft model) async {
    _Draft.heard.add(event.name);
    await _Draft.act?.call(event, model);
    return null;
  }
}

void main() {
  late DatabaseManager db;
  ModelQuery<_Paper> papers() => _Paper.definition.query(db: db);
  Future<List<Object?>> titles() async =>
      await db.table('papers').orderBy('id').pluck('title') as List<Object?>;

  setUp(() async {
    db = DatabaseManager(
      const DatabaseConfig(
        defaultConnection: 'sqlite',
        connections: {
          'sqlite': ConnectionConfig(driver: 'sqlite', database: ':memory:'),
        },
      ),
    );
    await SchemaBuilder(await db.executor()).create('papers', (table) {
      table.id();
      table.string('title');
      table.timestamps();
    });
    await SchemaBuilder(await db.executor()).create('drafts', (table) {
      table.unsignedBigInteger('id').primary();
      table.string('title').nullable();
      table.timestamps();
      table.softDeletes();
    });
  });
  tearDown(() => db.closeAll());

  test('update() of a deleted model writes nothing', () async {
    final model = await papers().create({'title': 'One'});
    await model.delete();
    expect(await model.update({'title': 'Two'}), isFalse);
    expect(await model.updateQuietly({'title': 'Two'}), isFalse);
    expect(model.getAttr<String>('title'), 'One');
    expect(model.exists, isFalse);
    expect(await titles(), isEmpty);
  });

  test('update() of a new model writes nothing', () async {
    final model = papers().make({'title': 'One'});
    expect(await model.update({'title': 'Two'}), isFalse);
    expect(model.getAttr<String>('title'), 'One');
    expect(await titles(), isEmpty);
  });

  test('save() of either inserts it', () async {
    final model = papers().make({'title': 'One'});
    expect(await model.save(), isTrue);
    await model.delete();
    model.setAttr('title', 'Two');
    expect(await model.save(), isTrue);
    expect(model.exists, isTrue);
    expect(await titles(), ['Two']);
  });

  test('restore() of a model deleted for good, or never saved, writes '
      'nothing and tells nobody', () async {
    final model = await _Draft.definition.query(db: db).create({
      'id': 42,
      'title': 'One',
    });
    await model.delete();
    await model.forceDelete();
    _Draft.heard.clear();
    expect(await model.restore(), isFalse);
    expect(model.exists, isFalse);
    expect(await db.table('drafts').count(), 0);

    final made = _Draft.definition.query(db: db).make({'id': 43});
    expect(await made.restore(), isFalse);
    expect(await db.table('drafts').count(), 0);
    expect(_Draft.heard, isEmpty);
  });

  for (final during in [ModelEvent.restoring, ModelEvent.saving]) {
    test('restore() of a model that a ${during.name} observer deletes for '
        'good writes nothing', () async {
      final model = await _Draft.definition.query(db: db).create({
        'id': 42,
        'title': 'One',
      });
      await model.delete();
      addTearDown(() => _Draft.act = null);
      _Draft.act = (event, model) async {
        if (event == during) {
          await model.forceDelete();
        }
      };
      _Draft.heard.clear();
      expect(await model.restore(), isFalse);
      expect(model.exists, isFalse);
      expect(await db.table('drafts').count(), 0);
      expect(_Draft.heard, isNot(contains('restored')));
    });
  }

  test('nor one that an observer restores itself and then deletes for '
      'good', () async {
    final model = await _Draft.definition.query(db: db).create({
      'id': 42,
      'title': 'One',
    });
    await model.delete();
    addTearDown(() => _Draft.act = null);
    var once = true;
    _Draft.act = (event, model) async {
      if (event == ModelEvent.saving && once) {
        once = false;
        await model.restore();
        await model.forceDelete();
      }
    };
    expect(await model.restore(), isFalse);
    expect(model.exists, isFalse);
    expect(await db.table('drafts').count(), 0);
  });

  test('an observer of restore() that deletes the model for good can save it '
      'again', () async {
    final model = await _Draft.definition.query(db: db).create({
      'id': 42,
      'title': 'One',
    });
    await model.delete();
    addTearDown(() => _Draft.act = null);
    var once = true;
    _Draft.act = (event, model) async {
      if (event == ModelEvent.saving && once) {
        once = false;
        await model.forceDelete();
        expect(await model.saveQuietly(), isTrue);
      }
    };
    await model.restore();
    expect(model.exists, isTrue);
    expect(await db.table('drafts').whereNull('deleted_at').count(), 1);
  });

  test('refresh() gives a model without a row back as it is', () async {
    final model = await papers().create({'title': 'One'});
    model.setAttr('title', 'Two');
    await model.delete();
    expect(await model.refresh(), same(model));
    expect(model.getAttr<String>('title'), 'Two');

    final made = papers().make({'title': 'Three'});
    expect(await made.refresh(), same(made));
    expect(made.getAttr<String>('title'), 'Three');
  });

  test('and fails for one whose row somebody else deleted', () async {
    final model = await papers().create({'title': 'One'});
    await db.table('papers').delete();
    await expectLater(model.refresh(), throwsA(isA<ModelNotFoundException>()));
    expect(model.getAttr<String>('title'), 'One');
    expect(await model.update({'title': 'Two'}), isTrue);
    expect(await titles(), isEmpty);
  });
}
