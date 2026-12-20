@Tags(['conformance'])
library;

import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

const _fixtures = 'test/conformance/fixtures';
const _generator = '../../tool/conformance/laravel_model_dirty.php';

/// The models of the generator: `probe` with casts and `secret` guarded,
/// `stamp` with timestamps, `soft` with timestamps and soft deletes.
final class Probe extends Model {
  static final ModelDefinition<Probe> definition = ModelDefinition<Probe>(
    table: 'probes',
    factory: Probe.new,
    timestamps: false,
    guarded: ['secret'],
    casts: {
      'count': Cast.integer,
      'price': Cast.decimal,
      'amount': Cast.decimalString(2),
      'flag': Cast.boolean,
      'meta': Cast.json,
      'doc': Cast.json,
      'seen_at': Cast.dateTime,
      'day': Cast.date,
    },
  );

  @override
  ModelDefinition<Probe> get modelDefinition => definition;
}

final class Stamp extends Model {
  static final ModelDefinition<Stamp> definition = ModelDefinition<Stamp>(
    table: 'stamps',
    factory: Stamp.new,
    guarded: [],
  );

  @override
  ModelDefinition<Stamp> get modelDefinition => definition;
}

final class SoftProbe extends Model {
  static final ModelDefinition<SoftProbe> definition =
      ModelDefinition<SoftProbe>(
        table: 'soft_probes',
        factory: SoftProbe.new,
        guarded: [],
        softDeletes: true,
      );

  @override
  ModelDefinition<SoftProbe> get modelDefinition => definition;
}

final Map<String, ModelDefinition<Model>> _models = {
  'probe': Probe.definition,
  'stamp': Stamp.definition,
  'soft': SoftProbe.definition,
};

// Columns without a declared type, so SQLite stores and gives back each
// value as it was bound, as the generator's table does.
const _tables = {
  'probes': [
    'name', 'hits', 'note', 'secret', 'count', 'price', 'amount', 'flag', //
    'meta', 'doc', 'seen_at', 'day', 'deleted_at',
  ],
  'stamps': ['name', 'hits', 'created_at', 'updated_at'],
  'soft_probes': ['name', 'hits', 'created_at', 'updated_at', 'deleted_at'],
};

const _fields = [
  'attributes',
  'original',
  'dirty',
  'isDirty',
  'dirtyKeys',
  'changes',
  'wasChanged',
  'exists',
  'relations',
  'rows',
  'held',
  'read',
  'error',
];

// Why Daravel answers differently, one reason per kind of difference.
const _rawCompare =
    'Daravel compares an attribute with its original as stored (deep '
    'equality); Laravel\'s originalIsEquivalent compares numeric values by '
    'their text, a cast attribute through its cast (a float within an '
    'epsilon, a boolean as a boolean, a decimal at its scale), a date by its '
    'instant and JSON decoded, so a value read in another form is not dirty';
const _castOnSet =
    'Daravel stores what the cast gives when the value is set; Laravel '
    'stores a value as given (dates and JSON aside) and casts it to read '
    'and to compare';
const _jsonZeroFraction =
    'Laravel writes a float without a fraction as an integer in JSON (1.0 '
    'as 1) and compares the decoded values strictly, so it never matches '
    'the 1.0 it read; Daravel writes 1.0 and compares the text';
const _jsonString =
    'Laravel JSON-encodes a string set on a json cast ("[1,2]" is stored '
    'as "\\"[1,2]\\""); Daravel stores a string as the JSON text it is';
const _dateOffset =
    'Daravel stores a date given with an offset as its instant in UTC; '
    'Laravel stores its wall clock in that offset';
const _dateStorage =
    'Laravel stores a date cast as Y-m-d H:i:s; Daravel as Y-m-d';
const _cleanSaveChanges =
    'Daravel\'s save() of a clean model empties getChanges(); Laravel '
    'leaves the changes of the last write';
const _insertChanges =
    'Daravel\'s getChanges() after an insert holds every attribute written; '
    'Laravel does not sync the changes on insert, so they stay as they were '
    '(none on a new model)';
const _incrementChanges =
    'Daravel\'s increment() names in getChanges() only the columns it '
    'wrote (#835, beyond Laravel); Laravel syncs every dirty attribute';
const _incrementStamp =
    'Daravel\'s increment() sets updated_at on the model and marks it saved '
    '(#835, beyond Laravel); Laravel writes it to the row only';
const _incrementNotSaved =
    'increment() on a model that does not exist: Laravel runs it on the '
    'whole table, with no key, and leaves the model as it was; Daravel '
    'writes by the model\'s key (no row here) and the model takes the '
    'value, saved';
const _incrementText =
    'Daravel\'s increment() needs the column to read as a number and '
    'throws for the text "5"; PHP adds to a numeric string (6)';
const _createdAtNull =
    'Laravel keeps a created_at set to null on insert (it is dirty, so not '
    'stamped); Daravel stamps a null created_at';
const _replicateDeletedAt =
    'Daravel\'s replicate() leaves out deleted_at, on a model without soft '
    'deletes too; Laravel leaves out only the key, the timestamps and the '
    'unique ids';
const _replicateRelations =
    'Laravel\'s replicate() copies the loaded relations; Daravel\'s does '
    'not';
const _stampHeld =
    'Daravel holds the DateTime it stamps on created_at, updated_at and '
    'deleted_at, and a DateTime set on a column without a date cast, until '
    'the row is read again; Laravel holds the text Y-m-d H:i:s. The same '
    'instant set in the other form is then dirty in Daravel and not in '
    'Laravel, and a dirty updated_at is not stamped by the next save '
    '(timestamps-same-instant). The DateTime also shows in '
    'increment-timestamps and timestamps-insert-null-created-at';
const _castSaved =
    'Daravel writes what the cast gives to the row (the integer 7, the '
    'decimal "1.50", a date cast as Y-m-d); Laravel writes the value as '
    'given ("7", "1.5") and a date cast as Y-m-d H:i:s';
const _incrementDecimal =
    'Daravel\'s increment() needs the column to read as a number and throws '
    'for the String a Cast.decimalString gives ("1.50"); PHP adds to the '
    'decimal text (2.5)';
const _jsonPlainString =
    'Laravel JSON-encodes a string set on a json cast ("hello" is stored as '
    '"\\"hello\\"") and reads the string back; Daravel stores a string as '
    'the JSON text it is, so text that is not JSON is stored as it is and '
    'reading it throws, which ends the scenario';

/// The cells `id:field:index` of [fields] in the observations [at].
Map<String, String> _differ(
  String id,
  String reason,
  List<String> fields,
  List<int> at,
) => {
  for (final index in at)
    for (final field in fields) '$id:$field:$index': reason,
};

const _dirtiness = ['dirty', 'isDirty', 'dirtyKeys'];

/// The cells where Daravel differs from Laravel, `scenario:field:index`
/// (the index of the observation), each with the reason;
/// `fixtures/daravel_model_dirty.json` holds Laravel's and Daravel's answer
/// for each. Issue #851 sorts these into what Daravel should align with
/// Laravel and what it keeps by design.
final knownDifferences = <String, String>{
  ..._differ('uncast-numeric-string', _rawCompare, _dirtiness, [0]),
  ..._differ('uncast-float-original', _rawCompare, _dirtiness, [0]),
  ..._differ('int-cast', _castOnSet, ['attributes'], [0, 1, 2, 3]),
  ..._differ('int-cast', _castOnSet, ['dirty'], [3]),
  ..._differ('int-cast-string-original', _rawCompare, _dirtiness, [1, 2]),
  ..._differ('int-cast-string-original', _castOnSet, ['attributes'], [2]),
  ..._differ('float-cast', _castOnSet, ['attributes'], [0]),
  ..._differ('float-cast', _rawCompare, _dirtiness, [1]),
  ..._differ(
    'float-cast-null-original',
    _castOnSet,
    ['attributes', 'dirty'],
    [0],
  ),
  ..._differ('float-cast-string-original', _rawCompare, _dirtiness, [1]),
  ..._differ('decimal-cast', _castOnSet, ['attributes'], [0, 1, 2]),
  ..._differ('decimal-cast-float-original', _rawCompare, _dirtiness, [1]),
  ..._differ('boolean-cast', _rawCompare, ['dirty'], [0, 1, 2, 4]),
  ..._differ('boolean-cast', _rawCompare, ['isDirty', 'dirtyKeys'], [0, 1, 2]),
  ..._differ('boolean-cast', _castOnSet, ['attributes'], [1, 2, 4]),
  ..._differ('boolean-cast-zero', _rawCompare, _dirtiness, [0, 1, 2]),
  ..._differ('boolean-cast-zero', _castOnSet, ['attributes'], [1, 2]),
  ..._differ('array-cast-spacing', _rawCompare, _dirtiness, [1]),
  ..._differ(
    'array-cast-number-kind',
    _jsonZeroFraction,
    ['attributes', ..._dirtiness],
    [1],
  ),
  ..._differ('json-cast-list', _jsonString, ['attributes', ..._dirtiness], [1]),
  ..._differ('datetime-cast', _dateOffset, ['attributes', ..._dirtiness], [3]),
  ..._differ('datetime-cast-fraction-original', _rawCompare, _dirtiness, [1]),
  ..._differ('datetime-cast-iso-original', _rawCompare, _dirtiness, [0]),
  ..._differ('date-cast', _dateStorage, ['attributes'], [0, 1, 2, 3]),
  ..._differ('date-cast', _dateStorage, ['dirty'], [3]),
  ..._differ(
    'save-changes',
    _cleanSaveChanges,
    ['changes', 'wasChanged'],
    [1, 3],
  ),
  ..._differ('save-insert', _insertChanges, ['changes', 'wasChanged'], [0]),
  ..._differ('increment', _incrementChanges, ['changes'], [0]),
  ..._differ(
    'increment-string-value',
    _incrementText,
    [
      'attributes',
      'original',
      ..._dirtiness,
      'changes',
      'wasChanged',
      'exists',
      'relations',
      'rows',
      'error',
    ],
    [0],
  ),
  ..._differ(
    'increment-timestamps',
    _incrementStamp,
    ['attributes', 'original', 'changes'],
    [0],
  ),
  ..._differ(
    'increment-not-saved',
    _incrementNotSaved,
    ['attributes', 'original', ..._dirtiness, 'rows'],
    [0],
  ),
  ..._differ('touch', _stampHeld, ['attributes', 'original', 'changes'], [0]),
  ..._differ(
    'timestamps-update',
    _stampHeld,
    ['attributes', 'original', 'changes'],
    [0],
  ),
  ..._differ('timestamps-insert', _stampHeld, ['attributes', 'original'], [0]),
  ..._differ(
    'timestamps-insert',
    _insertChanges,
    ['changes', 'wasChanged'],
    [0],
  ),
  ..._differ(
    'timestamps-insert-null-created-at',
    _createdAtNull,
    ['attributes', 'original', 'rows'],
    [0],
  ),
  ..._differ(
    'timestamps-insert-null-created-at',
    _insertChanges,
    ['changes', 'wasChanged'],
    [0],
  ),
  ..._differ('replicate', _replicateDeletedAt, ['attributes'], [0, 1]),
  ..._differ('replicate', _replicateDeletedAt, ['original', 'rows'], [1]),
  ..._differ('replicate', _replicateDeletedAt, ['dirty', 'dirtyKeys'], [0]),
  ..._differ('replicate', _replicateRelations, ['relations'], [0, 1]),
  ..._differ('replicate', _insertChanges, ['changes', 'wasChanged'], [1]),
  ..._differ('key-change-increment', _incrementChanges, ['changes'], [0]),
  ..._differ('soft-delete', _stampHeld, ['attributes', 'original'], [0]),
  ..._differ(
    'cast-save',
    _castSaved,
    ['attributes', 'original', 'rows'],
    [0, 1],
  ),
  ..._differ('cast-save', _castSaved, ['changes'], [0]),
  ..._differ(
    'increment-decimal',
    _incrementDecimal,
    [
      'attributes',
      'original',
      ..._dirtiness,
      'changes',
      'wasChanged',
      'exists',
      'relations',
      'rows',
      'error',
    ],
    [0],
  ),
  ..._differ(
    'json-cast-plain-string',
    _jsonPlainString,
    ['attributes'],
    [0, 1, 3],
  ),
  ..._differ(
    'json-cast-plain-string',
    _jsonPlainString,
    ['original', 'changes', 'rows'],
    [1, 3],
  ),
  ..._differ('json-cast-plain-string', _jsonPlainString, ['dirty'], [0, 3]),
  ..._differ(
    'json-cast-plain-string',
    _jsonPlainString,
    ['isDirty', 'dirtyKeys', 'wasChanged', 'exists', 'relations', 'held'],
    [3],
  ),
  ..._differ(
    'json-cast-plain-string',
    _jsonPlainString,
    ['read', 'error'],
    [2, 3],
  ),
  ..._differ('timestamps-same-instant', _stampHeld, ['attributes'], [1, 2]),
  ..._differ('timestamps-same-instant', _stampHeld, ['original'], [0, 2]),
  ..._differ('timestamps-same-instant', _stampHeld, _dirtiness, [0, 1]),
  ..._differ('timestamps-same-instant', _stampHeld, ['changes'], [0, 1, 2]),
  ..._differ('timestamps-same-instant', _stampHeld, ['rows'], [2]),
};

/// Eloquent's dirty and original state against Daravel's: each scenario
/// of `fixtures/laravel_model_dirty.json` is a list of steps on a model and
/// what Laravel 13.48.0 reports at each `obs` step (getAttributes(),
/// getRawOriginal(), getDirty(), isDirty() with and without a key,
/// getChanges(), wasChanged(), exists, the relations, the table's rows),
/// written by `tool/conformance/laravel_model_dirty.php`; Laravel 12.77.0
/// gives the same scenarios. Daravel has no cast getOriginal(key): the
/// original is compared as stored, with getRawOriginal(). The test runs the
/// same steps on Daravel, against SQLite in memory, and compares cell by
/// cell, a cell being one field of one observation: a map whatever its key
/// order, a number with its kind (int or double), a date object as
/// `<date Y-m-d H:i:s>` in UTC. A cell either equals Laravel's or is one of
/// [knownDifferences], whose Laravel and Daravel answers are both pinned,
/// so a change on either side fails the test. The test reads the files and
/// needs no PHP; `DARAVEL_PIN_MODEL_DIRTY=1` writes the pinned answers
/// again, on a run of every scenario only.
void main() {
  final golden = jsonDecode(
    File('$_fixtures/laravel_model_dirty.json').readAsStringSync(),
  ) as Map<String, Object?>;
  final scenarios = (golden['scenarios']! as List<Object?>)
      .cast<List<Object?>>();
  final pinnedFile = File('$_fixtures/daravel_model_dirty.json');
  final pinned =
      jsonDecode(pinnedFile.readAsStringSync()) as Map<String, Object?>;
  final repin = Platform.environment['DARAVEL_PIN_MODEL_DIRTY'] == '1';
  final repinned = <String, Object?>{};
  final ran = <String>{};

  group('the golden', () {
    test('is from Laravel 13, with every scenario', () {
      expect(golden['laravel'], startsWith('13.'));
      expect(golden['php'], isA<String>());
      expect(scenarios, hasLength(56));
      expect({for (final row in scenarios) row[0]}, hasLength(56));
    });

    test('holds the scenarios of the generator, in order', () {
      final written = [
        for (final line in File(_generator).readAsLinesSync())
          if (RegExp(r"^    '(\[.*\])',$").firstMatch(line) case final match?)
            jsonDecode(match.group(1)!.replaceAll(r'\\', r'\'))
                as List<Object?>,
      ];
      expect(
        [for (final row in scenarios) jsonEncode(row.sublist(0, 3))],
        [for (final row in written) jsonEncode(row)],
      );
    });

    test('the known differences are cells of it, each with a pinned '
        'answer', () {
      final observed = {
        for (final row in scenarios) row[0]: (row[3]! as List<Object?>).length,
      };
      for (final key in knownDifferences.keys) {
        final [id, field, index] = key.split(':');
        expect(observed, contains(id), reason: key);
        expect(_fields, contains(field), reason: key);
        // One past Laravel's last observation is Daravel's error.
        expect(int.parse(index), lessThanOrEqualTo(observed[id]!), reason: key);
      }
      if (!repin) {
        expect(pinned.keys.toSet(), knownDifferences.keys.toSet());
      }
    });

    test('is compared value for value: maps in any order, an integer with '
        'an integer and a float with a float', () {
      expect(_same(2, 2), isTrue);
      expect(_same(2, 2.0), isFalse);
      expect(_same('2', 2), isFalse);
      expect(_same(true, 1), isFalse);
      expect(_same(null, false), isFalse);
      expect(_same({'a': 1, 'b': 2}, {'b': 2, 'a': 1}), isTrue);
      expect(_same({'a': 1}, {'a': 1, 'b': null}), isFalse);
      expect(_same([1, 2], [2, 1]), isFalse);
      expect(
        _plain(DateTime.utc(2026, 1, 2, 3, 4, 5)),
        '<date 2026-01-02 03:04:05>',
      );
      expect(
        _plain(DateTime.utc(2026, 1, 2, 3, 4, 5, 6)),
        '<date 2026-01-02 03:04:05.006000>',
      );
      expect(_same(_plain(DateTime.utc(2026)), '2026-01-01 00:00:00'), isFalse);
    });
  });

  group('Daravel', () {
    late DatabaseManager db;

    setUp(() async {
      db = DatabaseManager(
        const DatabaseConfig(
          defaultConnection: 'sqlite',
          connections: {
            'sqlite': ConnectionConfig(driver: 'sqlite', database: ':memory:'),
          },
        ),
      );
      for (final MapEntry(key: table, value: columns) in _tables.entries) {
        await db.statement(
          'CREATE TABLE $table (id INTEGER PRIMARY KEY AUTOINCREMENT, '
          '${columns.join(', ')})',
        );
      }
      Clock.fake(DateTime.utc(2026));
    });

    tearDown(() async {
      Clock.restore();
      await db.closeAll();
    });

    tearDownAll(() {
      if (repin) {
        // A run filtered by --name or --plain-name would write a part.
        if (ran.length != scenarios.length) {
          throw StateError(
            'DARAVEL_PIN_MODEL_DIRTY=1 ran ${ran.length} of '
            '${scenarios.length} scenarios; the pinned answers are written '
            'only by a run of all of them',
          );
        }
        final entries = repinned.entries.toList()
          ..sort((a, b) => a.key.compareTo(b.key));
        pinnedFile.writeAsStringSync(
          '{\n${[for (final MapEntry(:key, :value) in entries) '  ${jsonEncode(key)}: ${jsonEncode(value)}'].join(',\n')}\n}\n',
        );
      }
    });

    for (final scenario in scenarios) {
      final [id as String, kind as String, steps as List<Object?>, laravel] =
          scenario;
      test(id, () async {
        ran.add(id);
        final daravel = await _run(db, _models[kind]!, steps.cast());
        final expected = (laravel! as List<Object?>)
            .cast<Map<String, Object?>>();
        final different = <String>[];
        final count = daravel.length > expected.length
            ? daravel.length
            : expected.length;
        for (var index = 0; index < count; index++) {
          for (final field in _fields) {
            Object? at(List<Map<String, Object?>> observations) =>
                index < observations.length
                ? observations[index][field]
                : _noObservation;
            final ours = at(daravel);
            final theirs = at(expected);
            final name = '$id:$field:$index';
            if (knownDifferences.containsKey(name)) {
              final both = {'laravel': theirs, 'daravel': ours};
              repinned[name] = both;
              if (_same(ours, theirs)) {
                different.add(
                  '$name is listed as a known difference, but Daravel '
                  'answers as Laravel does: ${jsonEncode(ours)}',
                );
              } else if (!repin && !_same(both, pinned[name])) {
                different.add(
                  '$name (a known difference):\n'
                  '  pinned  ${jsonEncode(pinned[name])}\n'
                  '  now     ${jsonEncode(both)}',
                );
              }
            } else if (!_same(ours, theirs)) {
              different.add(
                '$name:\n'
                '  Laravel ${jsonEncode(theirs)}\n'
                '  Daravel ${jsonEncode(ours)}',
              );
            }
          }
        }
        expect(different, isEmpty, reason: different.join('\n'));
      });
    }
  });
}

/// Runs [steps] on a model of [definition] and returns the observations.
Future<List<Map<String, Object?>>> _run(
  DatabaseManager db,
  ModelDefinition<Model> definition,
  List<List<Object?>> steps,
) async {
  final table = definition.table;
  final observations = <Map<String, Object?>>[];
  Model? current;
  (Map<String, Object?>, Map<String, Object?>)? held;
  for (final step in steps) {
    try {
      Model model() => current!;
      Map<String, Object?> map(int index) =>
          (step[index]! as Map<String, Object?>).cast();
      switch (step[0]) {
        case 'row':
          await db.table(table).insert(map(1));
        case 'store':
          await db.table(table).where('id', step[1]).update(map(2));
        case 'find':
          current = await definition.query(db: db).find(step[1]!);
        case 'new':
          current = definition.factory()..attachDatabase(db);
        case 'set':
          model().setAttr(step[1]! as String, step[2]);
        case 'setDate':
          model().setAttr(
            step[1]! as String,
            DateTime.parse(step[2]! as String).toUtc(),
          );
        case 'fill':
          model().fill(map(1));
        case 'forceFill':
          model().forceFill(map(1));
        case 'update':
          await model().update(map(1));
        case 'save':
          await model().save();
        case 'refresh':
          await model().refresh();
        case 'touch':
          await model().touch();
        case 'delete':
          await model().delete();
        case 'syncOriginal':
          model().syncOriginal();
        case 'increment':
          await model().increment(step[1]! as String, step[2]! as num, map(3));
        case 'decrement':
          await model().decrement(step[1]! as String, step[2]! as num, map(3));
        case 'replicate':
          current = model().replicate();
        case 'setRelation':
          model().setRelation(step[1]! as String, <Object?>[]);
        case 'readAndChange':
          final value = model().getAttr<Object?>(step[1]! as String);
          (value! as Map<String, Object?>)['changed'] = true;
        case 'hold':
          held = (model().attributes, model().original);
        case 'get':
          observations.add({
            'read': _plain(model().getAttr<Object?>(step[1]! as String)),
          });
        case 'clock':
          Clock.fake(DateTime.parse('${step[1]}Z'));
        case 'obs':
          observations.add(await _observe(db, model(), table, held));
        default:
          fail('unknown step ${step[0]}');
      }
    } on TestFailure {
      rethrow;
    } on Object catch (error) {
      observations.add({'error': '${error.runtimeType}'});
      break;
    }
  }
  return observations;
}

Future<Map<String, Object?>> _observe(
  DatabaseManager db,
  Model model,
  String table,
  (Map<String, Object?>, Map<String, Object?>)? held,
) async {
  final keys = {...model.attributes.keys, ...model.original.keys};
  return {
    'attributes': _plain(model.attributes),
    'original': _plain(model.original),
    'dirty': _plain(model.getDirty()),
    'isDirty': model.isDirty(),
    'dirtyKeys': [
      for (final key in keys)
        if (model.isDirty(key)) key,
    ]..sort(),
    'changes': _plain(model.getChanges()),
    'wasChanged': model.wasChanged(),
    'exists': model.exists,
    'relations': model.relations.keys.toList()..sort(),
    'rows': _plain(await db.table(table).orderBy('id').get()),
    'held': held == null
        ? null
        : {'attributes': _plain(held.$1), 'original': _plain(held.$2)},
  };
}

/// What a cell holds when its side has no observation of that index.
const _noObservation = '<no observation>';

/// [value] as the generator writes it: a [DateTime] as `<date Y-m-d
/// H:i:s>` in UTC, with microseconds when it has them, so that it differs
/// from the text a column holds.
Object? _plain(Object? value) => switch (value) {
  DateTime() => () {
    final utc = value.toUtc();
    String two(int n) => '$n'.padLeft(2, '0');
    final text =
        '${'${utc.year}'.padLeft(4, '0')}-${two(utc.month)}-${two(utc.day)} '
        '${two(utc.hour)}:${two(utc.minute)}:${two(utc.second)}';
    final micros = utc.millisecond * 1000 + utc.microsecond;
    return micros == 0
        ? '<date $text>'
        : '<date $text.${'$micros'.padLeft(6, '0')}>';
  }(),
  Map() => {
    for (final entry in value.entries) '${entry.key}': _plain(entry.value),
  },
  List() => [for (final item in value) _plain(item)],
  _ => value,
};

/// Whether [a] and [b] are the same JSON value: maps whatever their key
/// order, lists in order, numbers of the same kind.
bool _same(Object? a, Object? b) {
  if (a is Map && b is Map) {
    return a.length == b.length &&
        a.keys.every((key) => b.containsKey(key) && _same(a[key], b[key]));
  }
  if (a is List && b is List) {
    if (a.length != b.length) {
      return false;
    }
    for (var i = 0; i < a.length; i++) {
      if (!_same(a[i], b[i])) {
        return false;
      }
    }
    return true;
  }
  if (a is num && b is num) {
    return (a is int) == (b is int) && a == b;
  }
  return a == b;
}
