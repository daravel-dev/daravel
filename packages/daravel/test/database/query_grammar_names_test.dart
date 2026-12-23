import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

void main() {
  const names = {
    'id': '"id"',
    'chirps.id': '"chirps"."id"',
    'chirps.*': '"chirps".*',
    '*': '*',
    'name as label': '"name" AS "label"',
    'a.b AS c': '"a"."b" AS "c"',
  };

  test('a name is quoted the same way each time, in each dialect', () {
    for (var i = 0; i < 3; i++) {
      for (final MapEntry(:key, :value) in names.entries) {
        for (final dialect in SqlDialect.values) {
          final backticks = dialect == .mysql || dialect == .mariadb;
          expect(
            QueryGrammar.forDialect(dialect).wrap(key),
            backticks ? value.replaceAll('"', '`') : value,
          );
        }
      }
    }
  });

  test('a name that is no name is refused each time', () {
    final grammar = QueryGrammar.forDialect(.sqlite);
    for (var i = 0; i < 3; i++) {
      for (final name in ['id"; drop table x', 'a.b"c', 'a as b"', '']) {
        expect(() => grammar.wrap(name), throwsArgumentError, reason: name);
      }
    }
  });

  test('more names than are kept stay right', () {
    final grammar = QueryGrammar.forDialect(.sqlite);
    for (var round = 0; round < 2; round++) {
      for (var i = 0; i < 2500; i++) {
        expect(grammar.wrap('t$i.c as a$i'), '"t$i"."c" AS "a$i"');
      }
    }
  });
}
