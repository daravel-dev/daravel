import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

// The events of a delete, as Laravel fires them: forceDelete() of a model
// with soft deletes is a delete() between `forceDeleting` and
// `forceDeleted` (SoftDeletes.php), and of a model without them it is
// delete() itself (Model.php).

enum _Answer { goOn, cancel, fail }

final class _Hears<T extends Model> extends ModelObserver<T> {
  const _Hears();

  static final events = <String>[];
  static final answers = <ModelEvent, _Answer>{};

  @override
  bool? handle(ModelEvent event, T model) {
    events.add('${event.name}:${model.isForceDeleting}:${model.exists}');
    return switch (answers[event] ?? _Answer.goOn) {
      .goOn => null,
      .cancel => false,
      .fail => throw StateError('${event.name} failed'),
    };
  }
}

final class _Paper extends Model {
  static final ModelDefinition<_Paper> definition = ModelDefinition<_Paper>(
    table: 'papers',
    factory: _Paper.new,
    guarded: [],
    softDeletes: true,
    observers: const [_Hears<_Paper>()],
  );

  @override
  ModelDefinition<_Paper> get modelDefinition => _Paper.definition;
}

final class _Note extends Model {
  static final ModelDefinition<_Note> definition = ModelDefinition<_Note>(
    table: 'notes',
    factory: _Note.new,
    guarded: [],
    timestamps: false,
    observers: const [_Hears<_Note>()],
  );

  @override
  ModelDefinition<_Note> get modelDefinition => _Note.definition;

  int deletes = 0;

  @override
  Future<bool> delete() {
    deletes++;
    return super.delete();
  }
}

void main() {
  late DatabaseManager db;
  ModelQuery<_Paper> papers() => _Paper.definition.query(db: db);
  ModelQuery<_Note> notes() => _Note.definition.query(db: db);

  setUp(() async {
    db = DatabaseManager(
      const DatabaseConfig(
        defaultConnection: 'sqlite',
        connections: {
          'sqlite': ConnectionConfig(driver: 'sqlite', database: ':memory:'),
        },
      ),
    );
    final schema = SchemaBuilder(await db.executor());
    await schema.create('papers', (table) {
      table.id();
      table.string('title');
      table.timestamps();
      table.softDeletes();
    });
    await schema.create('notes', (table) {
      table.id();
      table.string('title');
    });
    _Hears.answers.clear();
  });
  tearDown(() => db.closeAll());

  Future<_Paper> paper() async {
    final model = await papers().create({'title': 'Draft'});
    _Hears.events.clear();
    return model;
  }

  test('forceDelete() of a model with soft deletes fires the events of a '
      'delete between its own', () async {
    final model = await paper();
    expect(await model.forceDelete(), isTrue);
    expect(_Hears.events, [
      'forceDeleting:false:true',
      'deleting:true:true',
      'deleted:true:false',
      'forceDeleted:false:false',
    ]);
    expect(await papers().withTrashed().count(), 0);
  });

  test('delete() of it says that it is not one for good', () async {
    final model = await paper();
    expect(await model.delete(), isTrue);
    expect(_Hears.events, ['deleting:false:true', 'deleted:false:true']);
    _Hears.events.clear();
    expect(await model.forceDelete(), isTrue);
    expect(_Hears.events, [
      'forceDeleting:false:true',
      'deleting:true:true',
      'deleted:true:false',
      'forceDeleted:false:false',
    ]);
    expect(await papers().withTrashed().count(), 0);
  });

  test('forceDeleting and deleting can cancel it', () async {
    final model = await paper();
    _Hears.answers[ModelEvent.forceDeleting] = _Answer.cancel;
    expect(await model.forceDelete(), isFalse);
    expect(_Hears.events, ['forceDeleting:false:true']);

    _Hears.events.clear();
    _Hears.answers.clear();
    _Hears.answers[ModelEvent.deleting] = _Answer.cancel;
    expect(await model.forceDelete(), isFalse);
    expect(_Hears.events, ['forceDeleting:false:true', 'deleting:true:true']);
    expect(model.exists, isTrue);
    expect(model.isForceDeleting, isFalse);
    expect(await papers().count(), 1);
  });

  test('a forceDelete() that threw leaves a delete() a soft one', () async {
    final model = await paper();
    _Hears.answers[ModelEvent.deleting] = _Answer.fail;
    await expectLater(model.forceDelete(), throwsStateError);
    expect(model.isForceDeleting, isFalse);

    _Hears.answers.clear();
    expect(await model.delete(), isTrue);
    expect(model.trashed, isTrue);
    expect(await papers().withTrashed().count(), 1);
  });

  test('forceDelete() of a model without soft deletes is delete(), an '
      'overridden one too', () async {
    final model = await notes().create({'title': 'Milk'});
    _Hears.events.clear();
    expect(await model.forceDelete(), isTrue);
    expect(_Hears.events, ['deleting:false:true', 'deleted:false:false']);
    expect(model.deletes, 1);
    expect(await notes().count(), 0);
  });

  test('nobody hears a quiet one', () async {
    final model = await paper();
    expect(await model.withoutEvents(model.forceDelete), isTrue);
    expect(_Hears.events, isEmpty);
    expect(await papers().withTrashed().count(), 0);
  });
}
