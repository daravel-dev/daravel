/// Laravel's `Str::is`: `*` matches anything, across `/` and `.` too, and
/// the rest of [pattern] matches itself, case included.
bool teobiefyPatternMatches(String pattern, String value) {
  if (pattern == value) {
    return true;
  }
  return _compiled(pattern).hasMatch(value);
}

/// The expressions of the patterns seen so far. Patterns come from the
/// application's code and configuration, not from requests, so there are
/// few; the cap only bounds a misuse.
final Map<String, RegExp> _expressions = <String, RegExp>{};

RegExp _compiled(String pattern) {
  if (_expressions[pattern] case final cached?) {
    return cached;
  }
  if (_expressions.length >= 256) {
    _expressions.clear();
  }
  final regex = pattern.split('*').map(RegExp.escape).join('.*');
  return _expressions[pattern] = RegExp('^$regex\$', dotAll: true);
}
