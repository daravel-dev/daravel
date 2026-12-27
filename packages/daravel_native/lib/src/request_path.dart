/// Throws a [FormatException] for a [path] of a request's target that [Uri]
/// makes another path of: with a `\`, of which RFC 3986 allows none and [Uri]
/// makes a `/`, or with a segment `.` or `..`, escaped or not, which it
/// resolves. `RequestFraming` of `daravel` refuses the same for `dart:io`.
void checkRequestPath(String path) {
  if (path.contains(r'\')) {
    throw const FormatException('A path has no backslash');
  }
  // Few paths have either, and none of the others needs the search.
  if ((path.contains('.') || path.contains('%2')) && _dots.hasMatch(path)) {
    throw const FormatException('A path has no dot segment');
  }
}

final RegExp _dots = RegExp(r'(?:^|[/#])(?:\.|%2[eE]){1,2}(?=[/#]|$)');
