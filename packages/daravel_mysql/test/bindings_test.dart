import 'dart:convert';
import 'dart:typed_data';

import 'package:daravel_mysql/src/bindings.dart';
import 'package:test/test.dart';

enum _Mood { calm }

/// The values the MySQL driver sends for each binding, without a server.
/// Only a `Uint8List` is bytes; every other list keeps its list meaning and
/// goes out as JSON text (#522).
void main() {
  Object? one(Object? value) => mysqlBindings([value])!.single;

  test('no bindings send none', () {
    expect(mysqlBindings(const []), isNull);
  });

  test('a Uint8List, or a view of one, is sent as the same bytes', () {
    final bytes = Uint8List.fromList([0x0B, 0x9A, 0xFF, 0x00]);
    expect(one(bytes), same(bytes));
    final view = Uint8List.sublistView(bytes, 1, 3);
    expect(one(view), same(view));
    expect(one(Uint8List(0)), isA<Uint8List>());
  });

  test('a plain List<int> is JSON text, whatever its values', () {
    expect(one(const [1, 2]), '[1,2]');
    expect(one(<int>[]), '[]');
    expect(one(List<int>.filled(3, 7)), '[7,7,7]');
    expect(one(<int>[1, 1000, -1]), '[1,1000,-1]');
    expect(
      one([
        ...Uint8List.fromList([200]),
      ]),
      '[200]',
    );
  });

  test('other typed lists are lists too', () {
    expect(one(Int8List.fromList([-1, 2])), '[-1,2]');
    expect(one(Uint8ClampedList.fromList([1, 2])), '[1,2]');
  });

  test('lists of other types and maps are JSON text', () {
    expect(one(<Object?>[1, 'a', null]), '[1,"a",null]');
    expect(one(jsonDecode('[1, 2]')), '[1,2]');
    expect(one(<String>['x']), '["x"]');
    expect(one({'a': 1}), '{"a":1}');
  });

  test('scalars as MySQL stores what Laravel writes', () {
    expect(mysqlBindings([true, false, _Mood.calm, 3, 'x', null]), [
      1,
      0,
      'calm',
      3,
      'x',
      null,
    ]);
    expect(
      one(DateTime.utc(2026, 12, 20, 9, 5, 7, 123)),
      '2026-12-20 09:05:07',
    );
  });
}
