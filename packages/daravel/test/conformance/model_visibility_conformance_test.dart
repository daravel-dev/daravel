@Tags(['conformance'])
library;

import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// A model whose definition is its own, so each row has its `hidden` and
/// `visible` lists.
final class Probe extends Model {
  Probe(this._definition);

  final ModelDefinition<Probe> _definition;

  @override
  ModelDefinition<Probe> get modelDefinition => _definition;
}

Probe _probe(List<String> hidden, List<String> visible) {
  late final ModelDefinition<Probe> definition;
  definition = ModelDefinition<Probe>(
    table: 'probes',
    factory: () => Probe(definition),
    timestamps: false,
    hidden: hidden,
    visible: visible,
    appends: const ['label'],
    accessors: {
      'label': (Probe model) => 'label of ${model.getAttr<String>('name')}',
    },
  );
  return Probe(definition)
    ..setAttr('id', 1)
    ..setAttr('name', 'Ann')
    ..setAttr('email', 'ann@example.com')
    ..setAttr('password', 'secret')
    ..setRelation('posts', <Object?>[])
    ..setRelation('blogPosts', <Object?>[]);
}

/// What a model's JSON holds under `hidden`, `visible`, `makeVisible` and
/// `makeHidden`, against Eloquent itself: each row of
/// `fixtures/laravel_model_visibility.json` is the list of keys of
/// `toArray()` in Laravel 13.44.1 (`HidesAttributes`, `getArrayableItems`),
/// written by `tool/conformance/laravel_model_visibility.php`; Laravel
/// 12.74.0 gives the same file. A row is `[hidden, visible, calls, keys]`.
/// The test reads the file and needs no PHP.
void main() {
  final golden = jsonDecode(
    File('test/conformance/fixtures/laravel_model_visibility.json')
        .readAsStringSync(),
  ) as Map<String, Object?>;
  final rows = (golden['rows']! as List<Object?>).cast<List<Object?>>();

  List<String> names(Object? list) => (list! as List<Object?>).cast<String>();

  test('the golden is from Laravel 13, with every row', () {
    expect(golden['laravel'], startsWith('13.'));
    expect(rows, hasLength(936));
  });

  test('the keys of toJson are those of Eloquent toArray, in order', () {
    final different = <String>[];
    for (final row in rows) {
      final model = _probe(names(row[0]), names(row[1]));
      final calls = (row[2]! as List<Object?>).cast<List<Object?>>();
      for (final call in calls) {
        switch (call[0]) {
          case 'makeVisible':
            model.makeVisible(names(call[1]));
          case 'makeHidden':
            model.makeHidden(names(call[1]));
          default:
            fail('unknown call ${call[0]}');
        }
      }
      final expected = names(row[3]);
      final actual = model.toJson().keys.toList();
      if ('$actual' != '$expected') {
        different.add(
          'hidden ${row[0]}, visible ${row[1]}, ${jsonEncode(calls)}: '
          'Laravel $expected, Daravel $actual',
        );
      }
    }
    expect(
      different,
      isEmpty,
      reason:
          '${different.length} of ${rows.length} rows differ; the first '
          'ten:\n${different.take(10).join('\n')}',
    );
  });

  test('makeVisible on a model without a visible list keeps every other '
      'attribute', () {
    final model = _probe(const ['password'], const [])
      ..makeVisible(['password']);
    expect(model.toJson(), {
      'id': 1,
      'name': 'Ann',
      'email': 'ann@example.com',
      'password': 'secret',
      'label': 'label of Ann',
      'posts': <Object?>[],
      'blog_posts': <Object?>[],
    });
  });

  test('a collection makes every model visible the same way', () {
    final models = ModelCollection<Probe>([
      _probe(const ['password'], const []),
      _probe(const ['password'], const []),
    ])..makeVisible(['password']);
    for (final model in models) {
      expect(model.toJson().keys, [
        'id',
        'name',
        'email',
        'password',
        'label',
        'posts',
        'blog_posts',
      ]);
    }
  });
}
