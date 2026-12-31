import 'package:daravel/src/database/postgres/pg_kept_types.dart';
import 'package:test/test.dart';

import '../support/growth.dart';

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
      ("SELECT 'no'\r\n\r\n\r\n'w'", true),
      ("SELECT 'no'${'\n \t' * 500}'w'", true),
      ("SELECT 'to'\n\n\n-- a\n\n\n -- b\n\n\n'day'", true),
      ("SELECT 'to' --${'x' * 101}\n'day'", true),
      ("SELECT 'to'\n --${'x' * 101}\n'day'", true),
      ("SELECT 'to'\n--a\n--b\n--c\n--d\n--e\n'day'", true),
      ("SELECT 'a' --${'x' * 100}\n, 'b'", false),
      ("SELECT 'no'${' ' * 500}'w'", false), // No line break: no SQL.
      ("SELECT 'no' 'w'", false), // No SQL.
      ("SELECT 'no',\n'w'", false),
      ("SELECT replace(a, '\n', ' ')", false),
    ]) {
      expect(pgHasMoment(sql), isMoment, reason: sql);
    }
  });

  group('the time a gap between two literals takes goes with its length', () {
    for (final (name, unit) in [
      ('line breaks', '\r\n'),
      ('blanks', '\n \t'),
      ('comments', '\n--\n'),
      ('quotes in comments', "\n--'"),
      ('quotes in one comment', "--'"),
      ('quotes behind line breaks', "'\n\n\n\n\n\n"),
    ]) {
      test(name, () async {
        await expectLinear(1 << 20, (n) {
          // None of them ends at a literal, so each is looked through whole.
          final sql = "SELECT 'no'${unit * (n ~/ unit.length)}x";
          return () => pgHasMoment(sql);
        });
      });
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
