/// The limit and offset of an eager-load batch query, applied to each
/// parent instead of the whole batch (#869), as Laravel 11's `groupLimit`:
/// the rows are numbered with `ROW_NUMBER() OVER (PARTITION BY ...)` in a
/// subquery and those of each parent past [offset] up to [offset] +
/// [limit] are kept.
///
/// Internal to eager loading (`ModelQuery.getPerParent`): it is not
/// exported, and the query's own limit and offset are moved here once its
/// global scopes are applied.
final class GroupLimit {
  /// The bounds [limit] and [offset] for each value of [column].
  const GroupLimit({
    required this.column,
    required this.outputColumn,
    required this.table,
    required this.key,
    required this.keyOutput,
    this.limit,
    this.offset,
  });

  /// The column holding the parent's key, qualified (`comments.post_id`,
  /// `role_user.user_id`).
  final String column;

  /// The name [column] has in the rows read (`post_id`, `pivot_user_id`,
  /// `laravel_through_key`), for a `DISTINCT` query numbered after it is
  /// made distinct.
  final String outputColumn;

  /// The related table, which a bare column the query orders by is read
  /// from inside the window.
  final String table;

  /// The related model's key, qualified, breaking ties in the query's
  /// order; null when the rows have no such column (a grouped query).
  final String? key;

  /// The name [key] has in the rows read.
  final String keyOutput;

  /// The rows kept for each parent, or null for every one.
  final int? limit;

  /// The rows skipped for each parent, or null for none.
  final int? offset;

  /// The row number the subquery adds and the rows read drop: a name no
  /// table is expected to have, so a real `laravel_row` column is kept.
  static const String rowNumberColumn = '__daravel_group_row';

  /// The alias of the numbered subquery.
  static const String tableAlias = '__daravel_group';

  /// The alias of the distinct rows a `DISTINCT` query numbers.
  static const String sourceAlias = '__daravel_group_source';
}
