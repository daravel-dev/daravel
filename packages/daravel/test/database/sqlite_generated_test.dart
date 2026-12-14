import 'package:daravel/daravel.dart';
import 'package:daravel/src/database/schema/sqlite_generated.dart';
import 'package:test/test.dart';

/// The helpers that read and rename SQLite generated-column expressions
/// (#541): what is a column name and what only looks like one.
void main() {
  const grammar = SqliteSchemaGrammar();
  String rename(String expression, [String from = 'a', String to = 'b']) =>
      sqliteRenameColumnReferences(expression, from, to, grammar.wrap);

  group('sqliteRenameColumnReferences', () {
    test('bare and quoted names, in any case', () {
      expect(rename('a + A'), '"b" + "b"');
      expect(rename('"a" || `a` || [a]'), '"b" || "b" || "b"');
      expect(rename('[A] + "A"'), '"b" + "b"');
      expect(rename('ab + ba + a_1'), 'ab + ba + a_1');
    });

    test('a bracket-quoted name of another column stays', () {
      expect(rename('[ab] + [a b]'), '[ab] + [a b]');
      expect(rename('[a b] + 1', 'a b', 'c'), '"c" + 1');
    });

    test('a function of the same name stays a function', () {
      expect(rename('lower(lower)', 'lower', 'x'), 'lower("x")');
      expect(rename('lower (lower)', 'lower', 'x'), 'lower ("x")');
      expect(rename('max(a, 1)'), 'max("b", 1)');
    });

    test('strings, comments and qualified names stay', () {
      expect(rename("a || 'a' || 'it''s a'"), "\"b\" || 'a' || 'it''s a'");
      expect(rename('a /* a */ + 1 -- a\n'), '"b" /* a */ + 1 -- a\n');
      expect(rename('t.a + a'), 't.a + "b"');
    });

    test('the type of a CAST stays, its operand is renamed', () {
      expect(
        rename('CAST(text AS TEXT)', 'text', 'body'),
        'CAST("body" AS TEXT)',
      );
      expect(
        rename('cast(text as text) || text', 'text', 'body'),
        'cast("body" as text) || "body"',
      );
      expect(
        rename('CAST(real AS VARCHAR(10)) + real', 'real', 'r'),
        'CAST("r" AS VARCHAR(10)) + "r"',
      );
      expect(
        rename('CAST((a + 1) AS UNSIGNED BIG INT) + a'),
        'CAST(("b" + 1) AS UNSIGNED BIG INT) + "b"',
      );
    });

    test('a collation name stays', () {
      expect(
        rename('nocase COLLATE nocase', 'nocase', 'n'),
        '"n" COLLATE nocase',
      );
      expect(rename('a collate "a" || a'), '"b" collate "a" || "b"');
    });

    test('the x of a blob literal stays', () {
      expect(
        rename("x || x'00' || X'ff'", 'x', 'y'),
        "\"y\" || x'00' || X'ff'",
      );
    });
  });

  group('sqliteGenerationExpressions', () {
    test('only the definitions with their own AS (...)', () {
      expect(
        sqliteGenerationExpressions(
          'CREATE TABLE t (a TEXT DEFAULT (1), '
          'b TEXT CHECK (b <> \'x\') AS (lower(a)), '
          'c VARCHAR(10) GENERATED ALWAYS AS ( a || \'(,)\' ) STORED, '
          'CONSTRAINT k CHECK (a <> \'AS (no)\'))',
        ),
        {'b': 'lower(a)', 'c': "a || '(,)'"},
      );
    });

    test('no generated column, no expression', () {
      expect(sqliteGenerationExpressions('CREATE TABLE t (a TEXT)'), isEmpty);
      expect(sqliteGenerationExpressions(''), isEmpty);
    });
  });
}
