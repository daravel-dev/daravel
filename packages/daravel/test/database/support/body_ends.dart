import 'package:daravel/daravel.dart';

/// Runs [body] in `DB.transaction` on [db], each of its texts with
/// `DB.unprepared`, and with `DB.statement` when it begins with `one:`. Behind
/// `caught:` its error is caught. The row 1 is written before them, and `{t}`
/// stands for [table].
///
/// Gives how the call ended ('done', or 'ended' for the error of a body that
/// ended its transaction itself), the rows that are there then, and which of
/// the callbacks ran.
Future<String> bodyEnd(
  DatabaseManager db,
  String table,
  List<String> body, {
  void Function(String message)? onEnded,
}) async {
  await db.table(table).delete();
  final heard = <String>[];
  String end;
  try {
    await db.transaction(() async {
      await db.afterCommit(() => heard.add('committed'));
      db.afterRollback(() => heard.add('undone'));
      await db.table(table).insert({'n': 1});
      for (final text in body) {
        final isCaught = text.startsWith('caught: ');
        final rest = isCaught ? text.substring(8) : text;
        final isOne = rest.startsWith('one: ');
        final sql = (isOne ? rest.substring(5) : rest).replaceAll('{t}', table);
        try {
          await (isOne ? db.statement(sql) : db.unprepared(sql));
        } on Exception {
          if (!isCaught) {
            rethrow;
          }
        }
      }
    }, attempts: 2);
    end = 'done';
  } on StateError catch (error) {
    if (!error.message.contains('ended the transaction itself')) {
      rethrow;
    }
    onEnded?.call(error.message);
    end = 'ended';
  }
  final rows = [
    for (final row in await db.table(table).orderBy('n').get()) row['n'],
  ];
  return '$end $rows ${heard.join(', ')}';
}

/// Which callbacks ran of a body that ends its transaction with each of
/// [scripts] in turn, and at last by returning: before each, and behind the
/// last, it writes a row and registers one of each kind. The first are named
/// 1, those behind the first script 2, and so on.
Future<List<String>> callbacksOfEnds(
  DatabaseManager db,
  String table,
  List<String> scripts,
) async {
  await db.table(table).delete();
  final heard = <String>[];
  await db.transaction(() async {
    for (var n = 1; n <= scripts.length; n++) {
      // Of a savepoint, which hands them on, and of the body itself.
      await db.transaction(
        () => db.afterCommit(() => heard.add('$n committed')),
      );
      db.afterRollback(() => heard.add('$n undone'));
      await db.table(table).insert({'n': n});
      await db.unprepared(scripts[n - 1]);
    }
  });
  return heard;
}

/// What [callbacksOfEnds] gives on every server.
const Map<String, List<String>> endsOfCallbacks = {
  'ROLLBACK; BEGIN; COMMIT': ['1 undone'],
  'ROLLBACK; BEGIN|COMMIT': ['1 undone', '2 committed'],
  'COMMIT; BEGIN|COMMIT': ['1 committed', '2 committed'],
  'COMMIT; ROLLBACK; BEGIN; COMMIT': ['1 committed'],
  'COMMIT; BEGIN|ROLLBACK; BEGIN|COMMIT': [
    '2 undone',
    '1 committed',
    '3 committed',
  ],
};
