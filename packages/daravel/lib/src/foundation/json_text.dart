/// Whether [text] is JSON: whether `jsonDecode` reads it, asked without
/// making the value, which takes many times as much memory as the text and,
/// where the keys of an object collide, the square of the time.
///
/// The grammar is that of RFC 8259, a lone string, number or word included.
/// The lists and objects that are open are kept in a list, so a text may nest
/// as deep as it likes.
bool isJsonText(String text) {
  final length = text.length;
  // For each open list or object, the innermost last, whether it is an object.
  final open = <bool>[];
  var at = _afterSpace(text, 0);
  while (true) {
    // Here a value begins.
    if (at == length) {
      return false;
    }
    final first = text.codeUnitAt(at);
    if (first == _openObject || first == _openList) {
      final isObject = first == _openObject;
      at = _afterSpace(text, at + 1);
      if (at < length &&
          text.codeUnitAt(at) == (isObject ? _closeObject : _closeList)) {
        at++;
      } else {
        open.add(isObject);
        if (isObject) {
          at = _afterKey(text, at);
          if (at < 0) {
            return false;
          }
        }
        continue;
      }
    } else {
      at = switch (first) {
        _quote => _afterString(text, at),
        0x74 => _afterWord(text, at, 'true'),
        0x66 => _afterWord(text, at, 'false'),
        0x6E => _afterWord(text, at, 'null'),
        _ => _afterNumber(text, at),
      };
      if (at < 0) {
        return false;
      }
    }
    // And here one has ended.
    while (true) {
      at = _afterSpace(text, at);
      if (open.isEmpty) {
        return at == length;
      }
      if (at == length) {
        return false;
      }
      final isObject = open.last;
      final next = text.codeUnitAt(at++);
      if (next == _comma) {
        at = _afterSpace(text, at);
        if (isObject) {
          at = _afterKey(text, at);
          if (at < 0) {
            return false;
          }
        }
        break;
      }
      if (next != (isObject ? _closeObject : _closeList)) {
        return false;
      }
      open.removeLast();
    }
  }
}

int _afterSpace(String text, int at) {
  while (at < text.length) {
    final unit = text.codeUnitAt(at);
    if (unit > 0x20 ||
        unit != 0x20 && unit != 0x0A && unit != 0x0D && unit != 0x09) {
      return at;
    }
    at++;
  }
  return at;
}

/// Behind the key at [at], its colon and the space after that; -1 when there
/// is none.
int _afterKey(String text, int at) {
  if (at == text.length || text.codeUnitAt(at) != _quote) {
    return -1;
  }
  final end = _afterString(text, at);
  if (end < 0) {
    return -1;
  }
  final colon = _afterSpace(text, end);
  return colon < text.length && text.codeUnitAt(colon) == 0x3A
      ? _afterSpace(text, colon + 1)
      : -1;
}

int _afterString(String text, int at) {
  final length = text.length;
  var i = at + 1;
  while (i < length) {
    final unit = text.codeUnitAt(i++);
    if (unit == _quote) {
      return i;
    }
    if (unit < 0x20) {
      return -1;
    }
    if (unit == 0x5C) {
      if (i == length) {
        return -1;
      }
      switch (text.codeUnitAt(i++)) {
        // " \ / b f n r t
        case _quote || 0x5C || 0x2F || 0x62 || 0x66 || 0x6E || 0x72 || 0x74:
          break;
        case 0x75: // u
          for (final end = i + 4; i < end; i++) {
            if (i >= length || !_isHex(text.codeUnitAt(i))) {
              return -1;
            }
          }
        default:
          return -1;
      }
    }
  }
  return -1;
}

int _afterWord(String text, int at, String word) =>
    text.startsWith(word, at) ? at + word.length : -1;

int _afterNumber(String text, int at) {
  final length = text.length;
  var i = at;
  if (text.codeUnitAt(i) == 0x2D) {
    i++;
  }
  final whole = i;
  i = _afterDigits(text, i);
  if (i == whole || i - whole > 1 && text.codeUnitAt(whole) == 0x30) {
    return -1;
  }
  if (i < length && text.codeUnitAt(i) == 0x2E) {
    final fraction = ++i;
    i = _afterDigits(text, i);
    if (i == fraction) {
      return -1;
    }
  }
  if (i < length && text.codeUnitAt(i) | 0x20 == 0x65) {
    i++;
    if (i < length &&
        (text.codeUnitAt(i) == 0x2B || text.codeUnitAt(i) == 0x2D)) {
      i++;
    }
    final exponent = i;
    i = _afterDigits(text, i);
    if (i == exponent) {
      return -1;
    }
  }
  return i;
}

int _afterDigits(String text, int at) {
  while (at < text.length && text.codeUnitAt(at) ^ 0x30 <= 9) {
    at++;
  }
  return at;
}

bool _isHex(int unit) =>
    unit ^ 0x30 <= 9 || (unit | 0x20) >= 0x61 && (unit | 0x20) <= 0x66;

const int _quote = 0x22;
const int _comma = 0x2C;
const int _openObject = 0x7B;
const int _closeObject = 0x7D;
const int _openList = 0x5B;
const int _closeList = 0x5D;
