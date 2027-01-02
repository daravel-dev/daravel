import 'dart:convert';
import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import '../support/by_chance.dart';

/// Models of one result share its rows, and a model its attributes with its
/// original, until somebody writes. Beside each model stands a twin of plain
/// maps that shares nothing, and after every step all of them are compared,
/// not only the one that the step was for.
void main() {
  late Application app;

  setUpAll(() async {
    app = Application.configure().withEnv(const {
      'APP_ENV': 'testing',
      'LOG_CHANNEL': 'null',
      'DB_DATABASE': ':memory:',
    }).create();
    await app.boot();
    await app.run(
      () => DB.statement(
        'CREATE TABLE notes (id INTEGER PRIMARY KEY, title TEXT, n INTEGER, '
        'tags TEXT)',
      ),
    );
  });

  tearDownAll(() => app.shutdown());

  byChance(
    'a write to one model is a write to that one',
    12,
    (r) => app.run(() => _Program(r).run()),
  );
}

final class _Note extends Model {
  _Note();

  static final ModelDefinition<_Note> definition = ModelDefinition<_Note>(
    table: 'notes',
    factory: _Note.new,
    guarded: const [],
    timestamps: false,
    casts: {'n': Cast.integer, 'tags': Cast.json},
  );

  @override
  ModelDefinition<_Note> get modelDefinition => definition;
}

final class _Twin {
  _Twin(this.attributes, {this.exists = true})
    : original = exists ? {...attributes} : {};

  Map<String, Object?> attributes, original;
  Map<String, Object?> changes = {};
  final hidden = <String>{};
  _Twin? mate;
  bool hasMate = false, exists;

  Map<String, Object?> get dirty => {
    for (final MapEntry(:key, :value) in attributes.entries)
      if (!original.containsKey(key) || original[key] != value) key: value,
  };

  bool _isBeingWritten = false;

  /// A model that is met again within itself, by a circle of mates, is its
  /// attributes alone, as in Laravel.
  Map<String, Object?> get json {
    final isAgain = _isBeingWritten;
    _isBeingWritten = true;
    try {
      return {
        for (final MapEntry(:key, :value) in attributes.entries)
          if (!hidden.contains(key))
            key: key == 'tags' && value != null
                ? jsonDecode(value as String)
                : value,
        if (hasMate && !isAgain) 'mate': mate?.json,
      };
    } finally {
      _isBeingWritten = isAgain;
    }
  }
}

/// Runs [write], unless nobody may write there.
void _try(void Function() write) {
  try {
    write();
  } on UnsupportedError {
    // It says so itself.
  }
}

/// [map] by its names: the order of an original is nobody's business.
String _sorted(Map<String, Object?> map) =>
    '${{for (final key in map.keys.toList()..sort()) key: map[key]}}';

final class _Program {
  _Program(this.r);

  final Random r;
  final models = <_Note>[];
  final twins = <_Twin>[];
  final rows = <int, Map<String, Object?>>{};
  final done = <String>[];

  /// What was handed out, and what it said then.
  final handed = <(String Function(), String)>[];

  Object? value(String column) => switch (column) {
    'title' => oneOf(r, [null, '', 'a', 'é "b"', 'c' * 30]),
    'n' => oneOf(r, [null, 0, 1, -5, 9007199254740993]),
    _ => oneOf(r, [
      null,
      <Object?>[],
      [1, 2],
      {
        'k': [1],
      },
    ]),
  };

  static Object? stored(Object? value) =>
      value is List || value is Map ? jsonEncode(value) : value;

  void add(_Note model, _Twin twin) {
    models.add(model);
    twins.add(twin);
  }

  Future<void> read() async {
    final ids = rows.keys.toList()..sort();
    final found = await _Note.definition.query().orderBy('id').get();
    expect([for (final model in found) model.key], ids);
    for (final (i, model) in found.indexed) {
      add(model, _Twin({...rows[ids[i]]!}));
    }
  }

  Future<void> save(_Note model, _Twin twin) async {
    expect(await model.save(), isTrue);
    saved(model, twin);
  }

  void saved(_Note model, _Twin twin) {
    if (!twin.exists) {
      final id = model.key! as int;
      expect(rows.keys, isNot(contains(id)));
      twin
        ..attributes['id'] = id
        ..exists = true;
      rows[id] = {'id': id, 'title': null, 'n': null, 'tags': null}
        ..addAll(twin.attributes);
    } else if (twin.dirty case final dirty when dirty.isNotEmpty) {
      rows[twin.original['id']]!.addAll(dirty);
      twin.changes = dirty;
    }
    twin.original = {...twin.attributes};
  }

  Future<void> step() async {
    final at = r.nextInt(models.length);
    final model = models[at], twin = twins[at];
    final column = oneOf(r, ['title', 'n', 'tags']);
    void note(String what) => done.add('#$at $what');
    switch (r.nextInt(16)) {
      case 0 || 1 || 2:
        final set = value(column);
        note('$column = $set');
        model.setAttr(column, set);
        twin.attributes[column] = stored(set);
      case 3:
        final filled = {'title': value('title'), 'n': value('n')};
        note('is filled with $filled');
        model.fill(filled);
        twin.attributes.addAll(filled);
      case 4 || 5 || 6:
        note('is saved');
        await save(model, twin);
      case 14 || 15:
        final set = value(column);
        note('$column = $set while it is saved');
        final saving = model.save();
        for (var i = r.nextInt(8); i > 0; i--) {
          await null;
        }
        model.setAttr(column, set);
        expect(await saving, isTrue);
        // It went with this save or is for the next one. What the model says
        // of that is held against the table.
        if (model.original[column] == stored(set)) {
          twin.attributes[column] = stored(set);
          saved(model, twin);
        } else {
          saved(model, twin);
          twin.attributes[column] = stored(set);
        }
        final row = await DB.table('notes').find(model.key);
        expect('$row', '${rows[model.key]}', reason: done.join('\n'));
      case 7:
        note('is synced');
        model.syncOriginal();
        twin.original = {...twin.attributes};
      case 8 when twin.exists && !twin.hasMate:
        note('is read again');
        await model.refresh();
        twin
          ..attributes = {...rows[twin.original['id']]!}
          ..original = {...rows[twin.original['id']]!};
      case 9:
        note('is replicated as #${models.length}');
        final copy = _Twin({...twin.attributes}..remove('id'), exists: false)
          ..hasMate = twin.hasMate
          ..mate = twin.mate;
        add(model.replicate() as _Note, copy);
      case 10:
        final other = r.nextInt(models.length);
        note('has the mate #$other');
        model.setRelation('mate', models[other]);
        twin
          ..hasMate = true
          ..mate = twins[other];
      case 11:
        note('hides $column');
        model.makeHidden([column]);
        twin.hidden.add(column);
      case 12:
        note('hands out its maps, which others write to');
        final attributes = model.attributes, original = model.original;
        final relations = model.relations;
        for (final say in [
          () => '$attributes',
          () => '$original',
          // The mate itself may change, but it stays the same one.
          () => '${relations.values.map(identityHashCode)}',
        ]) {
          handed.add((say, say()));
        }
        for (final map in [
          model.getDirty(),
          model.getChanges(),
          model.toMap(),
        ]) {
          _try(() => map['title'] = 'not yours');
        }
        if (model.getAttr<Object?>('tags') case final List<Object?> tags) {
          _try(() => tags.add('not yours'));
        }
      default:
        if (models.length > 12) return;
        note('reads all rows');
        await read();
    }
  }

  void look() {
    void same(Object? got, Object? wanted, String what) {
      if (got != wanted) {
        expect(got, wanted, reason: '$what after\n${done.join('\n')}');
      }
    }

    for (final (i, model) in models.indexed) {
      final twin = twins[i];
      // Not by `attributes`, which takes the map for lent from then on.
      for (final column in ['id', 'title', 'n']) {
        same(
          model.getAttr<Object?>(column),
          twin.attributes[column],
          '#$i $column',
        );
      }
      same(_sorted(model.original), _sorted(twin.original), '#$i original');
      same('${model.getDirty()}', '${twin.dirty}', '#$i dirty');
      same(_sorted(model.getChanges()), _sorted(twin.changes), '#$i changes');
      same(model.exists, twin.exists, '#$i exists');
    }
    for (final (say, said) in handed) {
      same(say(), said, 'handed out');
    }
    same(
      utf8.decode((Response.json(models).body as BytesBody).bytes),
      jsonEncode([for (final twin in twins) twin.json]),
      'the answer',
    );
  }

  Future<void> run() async {
    await DB.table('notes').delete();
    for (var id = 1; id <= 3; id++) {
      rows[id] = {
        'id': id,
        for (final column in ['title', 'n', 'tags'])
          column: stored(value(column)),
      };
    }
    await DB.table('notes').insert([...rows.values]);
    await read();
    for (var i = 0; i < 20; i++) {
      await step();
      look();
    }
    final held = await DB.table('notes').orderBy('id').get();
    expect(
      '$held',
      '${[for (final id in rows.keys.toList()..sort()) rows[id]]}',
    );
  }
}
