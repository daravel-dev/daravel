import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

void main() {
  final identifier = RegExp(r'^[A-Za-z_][A-Za-z0-9_]*$');

  for (final dialect in SqlDialect.values) {
    final grammar = QueryGrammar.forDialect(dialect);
    String quoted(String name) =>
        '${grammar.quoteOpen}$name${grammar.quoteClose}';

    test('$dialect accepts the same initial and subsequent characters', () {
      for (final unit in [
        ...List.generate(128, (i) => i),
        0xE9,
        0x4E2D,
        0xD800,
      ]) {
        final char = String.fromCharCode(unit);
        for (final text in ['${char}a', 'a$char']) {
          // Whitespace around a component is trimmed before validation.
          final trimmed = text.trim();
          if (identifier.hasMatch(trimmed)) {
            expect(grammar.wrap(text), quoted(trimmed), reason: 'unit $unit');
          } else {
            // A dot separates parts, leaving one empty part in either case.
            final invalid = char == '.' ? '' : text;
            expect(
              () => grammar.wrap(text),
              throwsA(
                isA<ArgumentError>()
                    .having((e) => e.name, 'name', 'identifier')
                    .having((e) => e.invalidValue, 'invalidValue', invalid),
              ),
              reason: 'unit $unit',
            );
          }
        }
      }
    });

    test('$dialect keeps wildcard, qualified, aliased and raw forms', () {
      expect(grammar.wrap('*'), '*');
      expect(grammar.wrap('t.*'), '${quoted('t')}.*');
      expect(grammar.wrap(' t . _X9 '), '${quoted('t')}.${quoted('_X9')}');
      expect(
        grammar.wrap('t._X9\tAs\tx2'),
        '${quoted('t')}.${quoted('_X9')} AS ${quoted('x2')}',
      );
      expect(
        grammar.wrap('t.meta->items[0]->id as item_id'),
        "${grammar.wrap('t.meta->items[0]->id')} AS ${quoted('item_id')}",
      );
      expect(grammar.wrap(const RawExpression('COUNT(*)')), 'COUNT(*)');
      for (final text in [
        '',
        ' ',
        '7id',
        't.7id',
        'id as 7id',
        't..id',
        ' * ',
      ]) {
        expect(() => grammar.wrap(text), throwsArgumentError, reason: text);
      }
    });
  }
}
