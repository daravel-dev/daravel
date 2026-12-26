/// An error whose [message] tells whoever runs a command what is wrong, with
/// no need of the stack trace: a `dartisan` command that fails with it ends
/// with that line (`commandFailureReport`), as it does with a framework error.
abstract interface class OneLineError {
  /// What is wrong.
  String get message;
}
