import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

// What an observer of delete(), forceDelete() and restore() saved of the
// same model goes with the transaction that an error rolls back, and has to
// be written again, as it is when the observer is one of save().

final class _Invoice extends Model {
  static final ModelDefinition<_Invoice> definition = ModelDefinition<_Invoice>(
    table: 'invoices',
    factory: _Invoice.new,
    guarded: [],
    timestamps: false,
    softDeletes: true,
    observers: const [_Ear()],
  );

  static Future<void> Function(ModelEvent event, _Invoice model)? act;

  @override
  ModelDefinition<_Invoice> get modelDefinition => _Invoice.definition;
}

final class _Ear extends ModelObserver<_Invoice> {
  const _Ear();

  @override
  Future<bool?> handle(ModelEvent event, _Invoice model) async {
    await _Invoice.act?.call(event, model);
    return null;
  }
}

void main() {
  late DatabaseManager db;
  Future<Map<String, Object?>> row() async =>
      (await db.table('invoices').get()).single;
  Future<_Invoice> invoice() async {
    await _Invoice.definition.query(db: db).create({
      'title': 'One',
      'changed_by': 0,
    });
    return _Invoice.definition.query(db: db).firstOrFail();
  }

  setUp(() async {
    db = DatabaseManager(
      const DatabaseConfig(
        defaultConnection: 'sqlite',
        connections: {
          'sqlite': ConnectionConfig(driver: 'sqlite', database: ':memory:'),
        },
      ),
    );
    await SchemaBuilder(await db.executor()).create('invoices', (table) {
      table.id();
      table.string('title');
      table.integer('changed_by');
      table.softDeletes();
    });
  });
  tearDown(() {
    _Invoice.act = null;
    return db.closeAll();
  });

  test(
    'what the observer of an increment saved before that failed is undone '
    'by the next save, beside a column that the model does not hold',
    () async {
      final model = await _Invoice.definition.query(db: db).create({
        'title': 'One',
        'changed_by': 0,
      });
      _Invoice.act = (event, model) async {
        if (event == ModelEvent.updating) {
          _Invoice.act = null;
          await model.update({'title': 'Two', 'deleted_at': null});
          throw StateError('refused');
        }
      };
      await expectLater(model.increment('changed_by'), throwsStateError);
      expect((await row())['title'], 'Two');
      expect(model.getAttr<String>('title'), 'One');
      expect(model.attributes, isNot(contains('deleted_at')));

      await model.save();
      expect((await row())['title'], 'One');
    },
  );

  test('a save that ends after an increment has failed keeps what the row '
      'holds and the model does not', () async {
    await invoice();
    var overlapped = 0;
    for (var turns = 0; turns < 12; turns++) {
      final model = await _Invoice.definition.query(db: db).select([
        'id',
        'changed_by',
      ]).firstOrFail();
      late Future<bool> saving;
      _Invoice.act = (event, model) async {
        _Invoice.act = null;
        model.setAttr('title', 'after $turns');
        saving = model.saveQuietly();
        for (var turn = 0; turn < turns; turn++) {
          await null;
        }
        throw StateError('refused');
      };
      await expectLater(model.increment('changed_by'), throwsStateError);
      await saving;
      final title = model.original['title'];
      if (title != null && !model.attributes.containsKey('title')) {
        overlapped++;
        expect((await row())['title'], title);
      }
      model.setAttr('changed_by', 10 * (turns + 1));
      await model.save();
      expect(model.original['title'], title, reason: 'after $turns turns');
    }
    expect(overlapped, isPositive, reason: 'failed while the statement ran');
  });

  final writes = <String, Future<Object?> Function(_Invoice model)>{
    'saved quietly': (model) {
      model.setAttr('changed_by', 7);
      return model.saveQuietly();
    },
    'saved': (model) {
      model.setAttr('changed_by', 7);
      return model.save();
    },
    'incremented': (model) => model.increment('changed_by', 7),
  };

  for (final MapEntry(key: name, value: write) in writes.entries) {
    test('delete(): what its observer $name is written by the next one, when '
        'the first was rolled back', () async {
      final model = await invoice();
      var fails = true;
      _Invoice.act = (event, model) async {
        if (event == ModelEvent.deleting) {
          await (fails ? write(model) : writes['saved quietly']!(model));
          if (fails) {
            throw StateError('a deadlock');
          }
        }
      };
      await expectLater(db.transaction(model.delete), throwsStateError);
      expect(await row(), containsPair('changed_by', 0));

      fails = false;
      expect(await db.transaction(model.delete), isTrue);
      final written = await row();
      expect(written['deleted_at'], isNotNull);
      expect(written['changed_by'], 7);
    });
  }

  test('forceDelete(): the same', () async {
    final model = await invoice();
    _Invoice.act = (event, model) async {
      if (event == ModelEvent.forceDeleting) {
        model.setAttr('changed_by', 7);
        await model.saveQuietly();
        throw StateError('a deadlock');
      }
    };
    await expectLater(db.transaction(model.forceDelete), throwsStateError);
    _Invoice.act = null;
    await model.save();
    expect(await row(), containsPair('changed_by', 7));
  });

  for (final during in [ModelEvent.restoring, ModelEvent.restored]) {
    test('restore(): the same for a ${during.name} observer, and what it '
        'wrote itself', () async {
      final model = await invoice();
      await model.delete();
      _Invoice.act = (event, model) async {
        if (event == during) {
          model.setAttr('changed_by', 7);
          await model.saveQuietly();
          throw StateError('a deadlock');
        }
      };
      model.setAttr('title', 'Two');
      await expectLater(db.transaction(model.restore), throwsStateError);
      _Invoice.act = null;
      expect(await model.restore(), isTrue);
      expect(await row(), {
        'id': 1,
        'title': 'Two',
        'changed_by': 7,
        'deleted_at': null,
      });
    });
  }

  test('an increment whose observer deleted the model and failed: it can be '
      'saved', () async {
    // It has no `deleted_at` before the delete, nor once that is undone.
    final model = await _Invoice.definition.query(db: db).create({
      'title': 'One',
      'changed_by': 0,
    });
    _Invoice.act = (event, model) async {
      if (event == ModelEvent.updating) {
        await model.delete();
        throw StateError('a deadlock');
      }
    };
    await expectLater(
      db.transaction(() => model.increment('changed_by')),
      throwsStateError,
    );
    _Invoice.act = null;
    expect(await model.save(), isTrue);
    expect(await row(), {
      'id': 1,
      'title': 'One',
      'changed_by': 0,
      'deleted_at': null,
    });
  });

  test(
    'a save() after a delete() that was rolled back deletes nothing',
    () async {
      final model = await invoice();
      _Invoice.act = (event, model) async {
        if (event == ModelEvent.deleted) {
          throw StateError('a deadlock');
        }
      };
      await expectLater(db.transaction(model.delete), throwsStateError);
      _Invoice.act = null;
      model.setAttr('title', 'Two');
      await model.save();
      expect(await row(), containsPair('title', 'Two'));
      expect(await row(), containsPair('deleted_at', null));
    },
  );
}
