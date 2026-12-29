import 'package:daravel/daravel.dart';

/// Replaces what [model] holds, the pivot rows [held], by what [give]
/// writes: all of it, or nothing when [give] fails, as Laravel's
/// `syncRoles` and `syncPermissions` do in a transaction.
///
/// The transaction takes the model's own row first, so of two syncs of one
/// model the later one waits for the other to commit, and takes away what
/// that one gave. Only then is what is held read: before the lock it is
/// what the other sync is about to replace. The rows are read without a
/// lock and deleted only when there are any: on MySQL a delete or a locking
/// read that finds none keeps the gap where another model's rows go.
///
/// A model on another connection than the permission tables has no row that
/// this transaction can lock: two syncs of it at once may leave what both
/// gave.
Future<void> replaceHeld(
  Model model, {
  required QueryBuilder Function() held,
  required Future<void> Function() give,
}) => CancellationToken.unbroken(
  () => DB.transaction(() async {
    final definition = model.modelDefinition;
    final main = DB.manager.config.defaultConnection;
    if ((definition.connection ?? main) == main) {
      await DB
          .table(definition.table)
          .where(definition.primaryKey, model.key)
          .select([definition.primaryKey])
          .lockForUpdate()
          .get();
    }
    if (await held().exists()) {
      await held().delete();
    }
    await give();
  }),
);
