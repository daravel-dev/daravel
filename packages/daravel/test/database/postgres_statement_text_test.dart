import 'package:daravel/src/database/postgres/pg_kept_types.dart';
import 'package:test/test.dart';

void main() {
  // What is looked at in the text of a statement is read once for each text,
  // on the isolate that serves: a long token, base64 or a list of hashes in it
  // must not cost more than its length.
  test('a long text is read in a time that goes with its length', () {
    int took(String sql) {
      final watch = Stopwatch()..start();
      pgMayRename(sql);
      pgHasMoment(sql);
      pgNamesTwice(sql);
      return watch.elapsedMicroseconds;
    }

    took("SELECT '${'a' * 1000}'");
    for (final unit in [
      'a', 'é', '_', r'$', r'$1 ', ' ', "''", '"', '"a"', '(', 'f(', 'now ', //
      'a.',
      "E'",
      "U&'",
      r'\',
      'set_config',
      "set_config('a'",
      '; ',
      '-',
      '/ ', //
      "'--", "--'\n", "'\n", "' ",
    ]) {
      for (final start in ["SELECT '", 'SELECT ', 'WITH a AS (', 'SET ']) {
        final sql = '$start${unit * (200000 ~/ unit.length)}';
        expect(took(sql), lessThan(2000000), reason: '$start$unit...');
      }
    }
  });

  test('a literal in pieces is read as the server joins it', () {
    for (final (sql, isMoment) in [
      ("SELECT 'no'\n'w'::date", true),
      ("SELECT 'n' \r\n\t 'o'\n''\n'W'", true),
      ("SELECT 'to' -- it's one\n  -- or two\n 'day'", true),
      ("SELECT 'it''s'\n'now'", true),
      ("SELECT 'x' -- 'y'\n, 'now'", true),
      ("SELECT 'no' 'w'", false), // No SQL.
      ("SELECT 'no',\n'w'", false),
      ("SELECT replace(a, '\n', ' ')", false),
    ]) {
      expect(pgHasMoment(sql), isMoment, reason: sql);
    }
  });

  test('a function is found by its whole name', () {
    for (final (sql, changes) in [
      ('SELECT count(*) FROM a', false),
      ('SELECT lower (name) FROM a', false),
      ('SELECT pg_catalog.lower(name) FROM a', false),
      ('SELECT a.b.lower(name) FROM a', false),
      ('SELECT (1)', false),
      ('SELECT mine(1)', true),
      ('SELECT app.mine(1)', true),
      ('SELECT "lowér"(1)', true),
      ('SELECT xlower(1)', true),
      ('SELECT élower(1)', true),
    ]) {
      expect(pgMayRename(sql), changes, reason: sql);
    }
  });
}
