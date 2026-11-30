@Tags(['conformance'])
library;

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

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
    accessors: {
      'label': (Probe model) => 'label of ${model.getAttr<String>('name')}',
    },
  );
  return Probe(definition)
    ..setAttr('id', 1)
    ..setAttr('name', 'Ann');
}

/// `append` for one instance, against Eloquent: each row is
/// `[hidden, visible, calls, keys]`, the keys being those of `toArray()` of
/// a model with the attributes id and name and the accessor `label`, which
/// is not in `$appends`, as Laravel 13.44.1 on PHP 8.4.28 gave them.
const _rows =
    <(List<String>, List<String>, List<(String, List<String>)>, List<String>)>[
      ([], [], [], ['id', 'name']),
      (
        [],
        [],
        [
          ('append', ['label']),
        ],
        ['id', 'name', 'label'],
      ),
      (
        ['label'],
        [],
        [
          ('append', ['label']),
        ],
        ['id', 'name'],
      ),
      (
        [],
        ['id'],
        [
          ('append', ['label']),
        ],
        ['id'],
      ),
      (
        [],
        ['id', 'label'],
        [
          ('append', ['label']),
        ],
        ['id', 'label'],
      ),
      (
        [],
        [],
        [
          ('append', ['label']),
          ('makeHidden', ['label']),
        ],
        ['id', 'name'],
      ),
      (
        [],
        [],
        [
          ('append', ['label']),
          ('append', ['label']),
        ],
        ['id', 'name', 'label'],
      ),
    ];

void main() {
  for (final (hidden, visible, calls, keys) in _rows) {
    test('hidden $hidden, visible $visible, $calls gives $keys', () {
      final model = _probe(hidden, visible);
      for (final (method, names) in calls) {
        switch (method) {
          case 'append':
            model.append(names);
          case 'makeHidden':
            model.makeHidden(names);
          default:
            fail('unknown call $method');
        }
      }
      expect(model.toJson().keys, keys);
    });
  }

  test('the appended accessor has its value', () {
    expect(_probe(const [], const []).append(['label']).toJson(), {
      'id': 1,
      'name': 'Ann',
      'label': 'label of Ann',
    });
  });
}
