import 'dart:convert';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// `toJson` starts from a copy of the attributes when all of them show.
final class _Item extends Model {
  static final definition = ModelDefinition<_Item>(
    table: 'items',
    factory: _Item.new,
    casts: {'made_at': Cast.dateTime, 'tags': Cast.json},
    accessors: {
      // Writes to the model while toJson reads it: later attributes show it.
      'code': (model) {
        model.setAttr('late', 'written');
        return 'accessor';
      },
    },
  );

  @override
  ModelDefinition<_Item> get modelDefinition => definition;
}

const _row = <String, Object?>{
  'id': 1,
  'made_at': '2026-01-01 00:00:00',
  'code': 'raw',
  'tags': '["a"]',
  'late': 'original',
  'gone': null,
};

void main() {
  const json =
      '{"id":1,"made_at":"2026-01-01T00:00:00.000000Z","code":"accessor",'
      '"tags":["a"],"late":"written","gone":null}';

  test('a model just read: every key in order, each value as JSON', () {
    expect(jsonEncode(_Item()..hydrateFrom(_row)), json);
  });

  test('hidden and shown attributes still leave and return', () {
    final model = _Item()..hydrateFrom(_row);
    model.makeHidden(['id', 'code']);
    expect(model.toJson().keys, ['made_at', 'tags', 'late', 'gone']);
    model.makeVisible(['id']);
    expect(model.toJson().keys, ['id', 'made_at', 'tags', 'late', 'gone']);
  });

  test('the result is the caller\'s own', () {
    final model = _Item()..hydrateFrom(_row);
    final result = model.toJson();
    result['id'] = 2;
    result['added'] = true;
    result.remove('gone');
    expect(model.attributes['id'], 1);
    expect(model.original, _row);
    expect(model.toJson().keys, _row.keys);
  });

  test('a written model, and one with a relation of an attribute\'s name', () {
    final model = _Item()..hydrateFrom(_row);
    model.setAttr('id', 5);
    model.setRelation('gone', _Item()..hydrateFrom(const {'id': 9}));
    final result = model.toJson();
    expect(result.keys, _row.keys);
    expect(result['id'], 5);
    expect(result['gone'], {'id': 9});
  });
}
