/// Throws a [FormatException] for a path of a request's target, [target] up to
/// [end], that [Uri] makes another path of: with a `\`, of which RFC 3986
/// allows none and [Uri] makes a `/`, or with a segment `.` or `..`, escaped or
/// not, which it resolves. `RequestFraming` of `daravel` refuses the same for
/// `dart:io`.
void checkRequestPath(String target, [int? end]) {
  final length = end ?? target.length;
  var isStart = true; // Of a segment.
  var mayHaveDots = false;
  // Once over the characters: every request comes by here, and a search for
  // each of these costs several times as much.
  for (var i = 0; i < length; i++) {
    switch (target.codeUnitAt(i)) {
      case 0x5c: // `\`
        throw const FormatException('A path has no backslash');
      case 0x2f || 0x23: // `/`, `#`
        isStart = true;
      case 0x2e || 0x25 when isStart: // `.`, or the `%` of `%2E`
        mayHaveDots = true;
        isStart = false;
      default:
        isStart = false;
    }
  }
  if (mayHaveDots && _dots.hasMatch(target.substring(0, length))) {
    throw const FormatException('A path has no dot segment');
  }
}

final RegExp _dots = RegExp(r'(?:^|[/#])(?:\.|%2[eE]){1,2}(?=[/#]|$)');
