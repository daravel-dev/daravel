import 'package:daravel/src/database/postgres/pg_kept_types.dart';
import 'package:test/test.dart';

import '../support/growth.dart';

/// Every statement is looked at before it is sent or kept, on the event loop
/// of all requests: also one whose text holds a file.
void main() {
  // Of processor time: what else the machine does meanwhile is not counted.
  const atOnce = Duration(seconds: 1);

  for (final (what, build, renames)
      in <(String, String Function(String), bool)>[
        (
          'a SELECT with a text of 20 KB',
          (word) => "SELECT id FROM t WHERE v = '$word'",
          false,
        ),
        (
          'one with a function behind it',
          (word) => "SELECT '$word', use_tenant('a')",
          true,
        ),
        ('one with a call of 20 KB', (word) => 'SELECT $word()', true),
      ]) {
    test('$what is looked through at once', () async {
      String sql(int size) => build('abcdef01' * (size ~/ 8));
      await expectLinear(20480, within: atOnce, (size) {
        final text = sql(size);
        return () => pgMayRename(text);
      });
      expect(pgMayRename(sql(20480)), renames);
    });
  }

  for (final (what, build) in <(String, String Function(String))>[
    ('an INSERT', (text) => "INSERT INTO t (v) VALUES ('$text')"),
    ('a SELECT', (text) => "SELECT '$text'"),
    ('one of many lines', (text) => "SELECT '${text.replaceAll(', ', ',\n')}'"),
  ]) {
    test('a text of megabytes is sent, and its statement is not kept: '
        '$what', () async {
      String sql(int size) => build('as of now, ' * (size ~/ 11));
      await expectLinear(6600000, within: atOnce, (size) {
        final text = sql(size);
        return () {
          pgMayRename(text);
          pgNamesTwice(text);
          return pgHasMoment(text);
        };
      });
      expect(pgHasMoment(sql(6600000)), isTrue);
    });
  }
}
