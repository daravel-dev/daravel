/// Whether [pattern] matches [value], a value from the input; null when the
/// regular expression engine gives up on it.
///
/// The engine keeps a stack of its own, up to 64 MiB, that grows with the
/// text a repeat such as `[a-z]+` matches. When it is full, the engine
/// throws a [StackOverflowError]: from about 4 200 000 characters, and from
/// under 1 000 000 when the pattern captures several groups in a repeat.
/// The stack of the isolate is not touched, so there is nothing wrong but
/// the length of the value.
bool? matchesInput(RegExp pattern, String value) {
  try {
    return pattern.hasMatch(value);
  } on StackOverflowError {
    return null;
  }
}
