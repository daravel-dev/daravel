import 'dart:convert';
import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:daravel/src/http/entry_map.dart';
import 'package:test/test.dart';

/// Resources and dates are written without the maps and strings there were
/// between: these tests hold them to what those gave.
final class _Resource extends JsonResource<Map<String, Object?>> {
  _Resource(super.resource);

  @override
  Map<String, Object?> toArray(Request? request) => resource;
}

/// The attributes as Laravel's `filter()` and `mergeData()` resolve them,
/// each map a new one: what is before the first merge, the merge, and the
/// rest, filtered for itself; of a key that is there twice the first stays,
/// and only then what is missing goes.
Map<String, Object?> _resolved(Map<String, Object?> data) {
  final entries = data.entries.toList();
  final at = entries.indexWhere((entry) => entry.value is MergeValue);
  final result = <String, Object?>{};
  void add(Map<String, Object?> more) =>
      more.forEach((key, value) => result.putIfAbsent(key, () => value));

  add(Map.fromEntries(at < 0 ? entries : entries.take(at)));
  if (at >= 0) {
    add(_resolved((entries[at].value! as MergeValue).values));
    add(_resolved(Map.fromEntries(entries.skip(at + 1))));
  }
  return {
    for (final MapEntry(:key, :value) in result.entries)
      if (value is! MissingValue) key: _value(value),
  };
}

Object? _value(Object? value) => switch (value) {
  JsonResource<Object?>() => _resolved(value.toArray(null)),
  ResourceCollection<Map<String, Object?>>() => [
    for (final item in value.items)
      _resolved(value.factory(item).toArray(null)),
  ],
  Map<String, Object?>() => _resolved(value),
  List<Object?>() => [
    for (final v in value)
      if (v is! MissingValue) _value(v),
  ],
  _ => value,
};

const _names = ['id', 'name', 'état', 'a"b', 'c\\d', '😀', '', 'x\u0001y'];

Map<String, Object?> _map(Random random, int depth) => {
  for (var i = random.nextInt(6); i > 0; i--)
    _names[random.nextInt(_names.length)]: _any(random, depth),
};

DateTime _date(Random random) {
  final micros = switch (random.nextInt(4)) {
    // Every date there is, years past 9999 and before 0 among them.
    0 => (random.nextDouble() * 2 - 1) * 8640000000000000000,
    1 => random.nextInt(1 << 32) * 1000000.0,
    2 => random.nextInt(1 << 32) * 1000.0,
    _ => (random.nextDouble() * 2 - 1) * 300000000000000000,
  }.toInt();
  final date = DateTime.fromMicrosecondsSinceEpoch(
    micros,
    isUtc: random.nextBool(),
  );
  return random.nextInt(5) == 0
      ? DatabaseDateTime(DateTime.utc(2026, 1, 2), '2026-01-02 "é"')
      : date;
}

Object? _any(Random random, int depth) => switch (random.nextInt(
  depth == 0 ? 7 : 13,
)) {
  0 => null,
  1 => random.nextInt(1 << 32) - (1 << 31),
  2 => random.nextDouble(),
  3 => random.nextBool(),
  4 => _names[random.nextInt(_names.length)],
  5 => _date(random),
  6 => missing,
  7 => MergeValue(_map(random, depth - 1)),
  8 => _Resource(_map(random, depth - 1)),
  9 => ResourceCollection<Map<String, Object?>>([
    for (var i = random.nextInt(3); i > 0; i--) _map(random, depth - 1),
  ], _Resource.new),
  10 => _map(random, depth - 1),
  // A merge has no place in a list.
  _ => [
    for (var i = random.nextInt(4); i > 0; i--)
      if (_any(random, depth - 1) case final value when value is! MergeValue)
        value,
  ],
};

List<int> _bytes(Response response) => (response.body as BytesBody).bytes;

void main() {
  test('resources give the bytes of the maps they were resolved to', () {
    final request = Request.fake(path: '/');
    for (var seed = 0; seed < 20000; seed++) {
      final data = _map(Random(seed), 3);
      final expected = _resolved(data);
      final wrapped = {'data': expected};
      expect(
        utf8.decode(_bytes(Response.json(_Resource(data).resolve()))),
        Response.encodeJson(expected),
        reason: 'seed $seed',
      );
      expect(
        utf8.decode(_bytes(_Resource(data).toResponse(request))),
        // Data with a `data` of its own is not wrapped again.
        Response.encodeJson(expected.containsKey('data') ? expected : wrapped),
        reason: 'seed $seed',
      );
      expect(
        utf8.decode(
          _bytes(Response.json(_Resource(data).resolve(), phpCompatible: true)),
        ),
        utf8.decode(_bytes(Response.json(expected, phpCompatible: true))),
        reason: 'seed $seed',
      );
      // Used as a map first, it is written the same way.
      final used = _Resource(data).resolve();
      expect(used, expected);
      expect(used.keys.toList(), expected.keys.toList());
      expect(
        utf8.decode(_bytes(Response.json(used))),
        Response.encodeJson(expected),
      );
    }
  });

  test('dates are written as jsonDate gives them', () {
    final random = Random(133);
    final dates = [
      for (var i = 0; i < 20000; i++) _date(random),
      DateTime.utc(0),
      DateTime.utc(1),
      DateTime.utc(-1),
      DateTime.utc(0, 12, 31, 23, 59, 59, 999, 999),
      DateTime.utc(9999, 12, 31, 23, 59, 59, 999, 999),
      DateTime.utc(10000),
      DateTime.utc(2000, 2, 29),
      DateTime.utc(1900, 3),
      DateTime.utc(1969, 12, 31, 23, 59, 59, 999, 999),
      DateTime.fromMicrosecondsSinceEpoch(8640000000000000000, isUtc: true),
      DateTime.fromMicrosecondsSinceEpoch(-8640000000000000000, isUtc: true),
    ];
    for (final date in dates) {
      expect(
        utf8.decode(_bytes(Response.json(date))),
        jsonEncode(jsonDate(date)),
      );
    }
  });

  test('an entry map does what a map does', () {
    for (var seed = 0; seed < 3000; seed++) {
      final random = Random(seed);
      final model = <String, Object?>{
        for (var i = random.nextInt(6); i > 0; i--) _names[i]: i,
      };
      final flat = <Object?>[
        for (final MapEntry(:key, :value) in model.entries) ...[key, value],
        // Room it did not use.
        null, null,
      ];
      final map = EntryMap(flat, model.length * 2);
      expect(map.length, model.length);
      expect(map.isEmpty, model.isEmpty);
      for (var step = 0; step < 6; step++) {
        final name = _names[random.nextInt(_names.length)];
        switch (random.nextInt(8)) {
          case 0:
            map[name] = step;
            model[name] = step;
          case 1:
            expect(map.remove(name), model.remove(name));
          case 2:
            expect(map[name], model[name]);
          case 3:
            expect(map.containsKey(name), model.containsKey(name));
          case 4:
            map.addAll({name: -step});
            model.addAll({name: -step});
          case 5:
            expect({...map}, model);
          case 6:
            map.removeWhere((key, value) => key == name);
            model.removeWhere((key, value) => key == name);
          case 7:
            expect('$map', '$model');
        }
        expect(map, model);
        expect(map.keys.toList(), model.keys.toList());
        expect(map.values.toList(), model.values.toList());
        expect(map.length, model.length);
        expect(map.isNotEmpty, model.isNotEmpty);
      }
    }
  });

  test('a resource is written without a second map', () {
    final data = _Resource({
      'a': 1,
      'b': _Resource({'c': missing, 'd': 2}),
    }).resolve();
    expect(utf8.decode(_bytes(Response.json(data))), '{"a":1,"b":{"d":2}}');
    expect((data as EntryMap).flat, isNotNull);
    expect(data['a'], 1);
    expect(data.flat, isNull);
  });

  test('a map changed while it is written is written as it was', () {
    late final Map<String, Object?> data;
    data = _Resource({'a': _Changing(() => data['b'] = 2), 'b': 1}).resolve();
    expect(utf8.decode(_bytes(Response.json(data))), '{"a":"done","b":1}');
    expect(data['b'], 2);
  });
}

final class _Changing implements JsonSerializable {
  _Changing(this.change);
  final void Function() change;

  @override
  Object? toJson() {
    change();
    return 'done';
  }
}
