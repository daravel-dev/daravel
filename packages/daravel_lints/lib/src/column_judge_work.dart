/// The work `prefer_sql_identifier` does on a unit, counted so that its
/// tests can check it stays linear in the code (a count, unlike a clock,
/// does not depend on the machine). Not exported.
abstract final class ColumnJudgeWork {
  /// The initializers judged (each declaration at most once per unit).
  static int judgments = 0;

  /// The names put in a scope's index (each scope indexed once per unit).
  static int names = 0;

  /// Starts counting again.
  static void reset() {
    judgments = 0;
    names = 0;
  }
}
