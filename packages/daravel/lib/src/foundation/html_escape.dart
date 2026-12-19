/// [value] with `& < > " '` escaped, for HTML text and attribute values:
/// Laravel's `e()` (`htmlspecialchars` with `ENT_QUOTES`), so `'` becomes
/// `&#039;`.
///
/// One declaration, exported by both `package:daravel/daravel.dart` and
/// `package:daravel/html.dart`, so a file importing both can call it.
String escapeHtml(String value) {
  var i = _nextEscape(value, 0);
  if (i == value.length) {
    return value;
  }

  // Copy unchanged spans between escapes without rescanning the prefix.
  final out = StringBuffer();
  var start = 0;
  while (i < value.length) {
    if (start < i) {
      out.write(value.substring(start, i));
    }
    switch (value.codeUnitAt(i)) {
      case 0x26:
        out.write('&amp;');
      case 0x3C:
        out.write('&lt;');
      case 0x3E:
        out.write('&gt;');
      case 0x22:
        out.write('&quot;');
      case 0x27:
        out.write('&#039;');
    }
    start = i + 1;
    i = _nextEscape(value, start);
  }
  if (start < value.length) {
    out.write(value.substring(start));
  }
  return out.toString();
}

int _nextEscape(String value, int start) {
  for (var i = start; i < value.length; i++) {
    switch (value.codeUnitAt(i)) {
      case 0x26 || 0x3C || 0x3E || 0x22 || 0x27:
        return i;
    }
  }
  return value.length;
}
