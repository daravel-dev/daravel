import 'package:daravel/daravel.dart';

/// Replaces what [model] holds, the pivot rows [held], by what [give]
/// writes: all of it, or nothing when [give] fails, as Laravel's
/// `syncRoles` and `syncPermissions` do in a transaction.
///
/// The transaction takes the model's own row first, so of two syncs of one
/// model the later one waits for the other to commit, and takes away what
/// that one gave. Work that is cancelled gives up that wait and changes
/// nothing; once it has the row, it finishes the change.
///
/// The rows are deleted only when there are any: on MySQL a delete that
/// finds none keeps the gap where another model's rows go. Not so in a
/// transaction of the caller, which on MySQL may have read before the other
/// sync committed: a question would be answered as of then, so the delete,
/// which goes by the rows there are now, is made without one, and may keep
/// changes of other models waiting until the caller commits.
///
/// A model that was deleted meanwhile gets nothing, which the next one with
/// its key would hold: a [ModelNotFoundException].
///
/// A model on another connection than the permission tables has no row that
/// this transaction can lock: two syncs of it at once may leave what both
/// gave.
Future<void> replaceHeld(
  Model model, {
  required QueryBuilder Function() held,
  required Future<void> Function() give,
}) async {
  final work = CancellationToken.current?..throwIfCancelled();
  final nested = DB.manager.inTransaction;
  // Cancelled with the work until the row is ours, and never after.
  final wait = CancellationToken();
  Future<void> replace() => DB.transaction(() async {
    if (_isBesidePivots(model)) {
      final definition = model.modelDefinition;
      final row = await DB
          .table(definition.table)
          .where(definition.primaryKey, model.key)
          .select([definition.primaryKey])
          .lockForUpdate()
          .get();
      if (row.isEmpty && model.exists) {
        throw ModelNotFoundException(Relation.morphClassOf(definition), [
          model.key,
        ]);
      }
    }
    wait.throwIfCancelled();
    // ignore: invalid_use_of_internal_member (what a wait is for)
    wait.unfollow();
    await CancellationToken.uncancellable(() async {
      if (nested || await held().exists()) {
        await held().delete();
      }
      await give();
    });
  });

  if (work == null) {
    return replace();
  }
  // ignore: invalid_use_of_internal_member (what a wait is for)
  wait.follow(work);
  try {
    await wait.run(replace);
  } finally {
    // ignore: invalid_use_of_internal_member (what a wait is for)
    wait.unfollow();
  }
}

/// Deletes [model] by [steps], its row and then what it holds: all of it,
/// or nothing when one of them fails, and then [model] can be deleted again.
///
/// A model on another connection than the permission tables cannot be in one
/// transaction with them: its row stays deleted when a later step fails.
Future<bool> deleteWhole(Model model, Future<bool> Function() steps) =>
    CancellationToken.unbroken(() async {
      if (!_isBesidePivots(model)) {
        return steps();
      }
      final existed = model.exists;
      try {
        return await DB.transaction(steps);
      } on Object {
        model.exists = existed;
        rethrow;
      }
    });

/// Whether [model] is on the connection of the permission tables.
bool _isBesidePivots(Model model) {
  final main = DB.manager.config.defaultConnection;
  return (model.modelDefinition.connection ?? main) == main;
}
