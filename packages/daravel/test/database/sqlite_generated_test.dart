import 'package:daravel/src/database/schema/sqlite_generated.dart';
import 'package:test/test.dart';

/// The helper that reads SQLite generated-column expressions (#541).
void main() {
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
