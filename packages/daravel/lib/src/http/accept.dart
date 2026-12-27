import 'dart:collection';

import '../foundation/secret_hash.dart';

/// The media types of the `Accept` lines [values], the preferred one first:
/// by `q`, then in the order they were sent, without their parameters. The
/// order Laravel gets them in: a `q` is what PHP's `(float)` reads of it, so
/// one that is no number is 0, one of 0 comes last, and a type that is there
/// twice counts as it was given last.
List<String> acceptableTypes(List<String> values) {
  final header = values.length == 1 ? values.first : values.join(',');
  if (!header.contains(',') && !header.contains('"')) {
    final end = header.indexOf(';');
    final only = (end < 0 ? header : header.substring(0, end)).trim();
    return [if (only.isNotEmpty) only];
  }
  final found =
      LinkedHashMap<String, ({String type, double quality, int index})>(
        hashCode: secretHash,
      );
  for (final (index, item) in _split(header, ',').indexed) {
    final parts = _split(item, ';');
    if (parts.isEmpty) {
      continue;
    }
    var quality = 1.0;
    final key = StringBuffer(parts.first);
    for (final parameter in parts.skip(1)) {
      final equals = parameter.indexOf('=');
      final name = equals < 0 ? parameter : parameter.substring(0, equals);
      if (name.trim().toLowerCase() != 'q') {
        key.write(';$parameter');
        continue;
      }
      if (equals >= 0) {
        final value = parameter.substring(equals + 1).replaceAll('"', '');
        quality = double.tryParse(_number.stringMatch(value) ?? '') ?? 0;
      }
    }
    found['$key'] = (type: parts.first, quality: quality, index: index);
  }
  final sorted = found.values.toList()
    ..sort((a, b) {
      final byQuality = b.quality.compareTo(a.quality);
      return byQuality != 0 ? byQuality : a.index.compareTo(b.index);
    });
  return [for (final item in sorted) item.type];
}

/// What PHP's `(float)` reads of a text: the number it begins with.
final RegExp _number = RegExp(
  r'^\s*[+-]?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][+-]?\d+)?',
);

/// The parts of [text] between each [separator] that is not in quotes,
/// trimmed, without the empty ones.
List<String> _split(String text, String separator) {
  final mark = separator.codeUnitAt(0);
  final parts = <String>[];
  var start = 0;
  var quoted = false;
  for (var i = 0; i <= text.length; i++) {
    final unit = i == text.length ? mark : text.codeUnitAt(i);
    if (quoted && i < text.length) {
      if (unit == 0x5C && i + 1 < text.length) {
        i++; // What a backslash escapes ends no quotes.
      } else if (unit == 0x22) {
        quoted = false;
      }
    } else if (unit == 0x22) {
      quoted = true;
    } else if (unit == mark) {
      final part = text.substring(start, i).trim();
      if (part.isNotEmpty) {
        parts.add(part);
      }
      start = i + 1;
    }
  }
  return parts;
}
