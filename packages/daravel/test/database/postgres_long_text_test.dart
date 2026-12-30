import 'package:daravel/src/database/postgres/pg_kept_types.dart';
import 'package:test/test.dart';

/// Every statement is looked at before it is sent or kept, on the event loop
/// of all requests: also one whose text holds a file.
void main() {
  final word = 'abcdef01' * 2560;

  Duration timeOf(void Function() look) {
    final watch = Stopwatch()..start();
    look();
    return watch.elapsed;
  }

  for (final (what, sql, renames) in [
    (
      'a SELECT with a text of 20 KB',
      "SELECT id FROM t WHERE v = '$word'",
      false,
    ),
    ('one with a function behind it', "SELECT '$word', use_tenant('a')", true),
    ('one with a call of 20 KB', 'SELECT $word()', true),
  ]) {
    test('$what is looked through at once', () {
      late bool answer;
      expect(
        timeOf(() => answer = pgMayRename(sql)),
        lessThan(const Duration(seconds: 1)),
      );
      expect(answer, renames);
    });
  }

  test('a text of megabytes is sent, and its statement is not kept', () {
    final text = 'as of now, ' * 600000;
    for (final sql in [
      "INSERT INTO t (v) VALUES ('$text')",
      "SELECT '$text'",
      "SELECT '${text.replaceAll(', ', ',\n')}'",
    ]) {
      late bool hasMoment;
      expect(
        timeOf(() {
          hasMoment = pgHasMoment(sql);
          pgMayRename(sql);
          pgNamesTwice(sql);
        }),
        lessThan(const Duration(seconds: 1)),
        reason: sql.substring(0, 30),
      );
      expect(hasMoment, isTrue);
    }
  });
}
