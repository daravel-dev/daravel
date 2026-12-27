/// Where an attribute is in the input, as the validator holds it: a list of
/// segments made once, where a dotted string was split again by every
/// reader.
///
/// Not exported. `ValidationContext.attribute`, the keys of the errors and
/// the messages keep the dotted string, which [InputPath.dotted] renders.
library;

import 'dart:collection';

/// One step of a path: a key. Whether it is the key of a map or the index
/// of a list is decided by the container met while resolving, so `'1'` is
/// the key `'1'` of a map and the element 1 of a list.
final class PathSegment {
  /// The segment [key]; [index] is read from it.
  PathSegment(this.key) : index = canonicalIndex(key);

  /// The segment of element [index] of a list.
  PathSegment.element(this.index) : assert(index >= 0), key = '$index';

  /// The key as it is in the input, or as the rule key writes it.
  final String key;

  /// The list index [key] is the canonical form of, else -1.
  final int index;

  /// [text] as a list index when it is the canonical form of one (`'1'`,
  /// not `'01'`, `'+1'`, `'-1'`, `' 1'` or `'1.0'`), else -1. PHP reads
  /// `'01'` as a string key, never as the index 1 (`Arr::get` and
  /// `Arr::exists` use `array_key_exists`, `laravel/framework` 12.x
  /// `src/Illuminate/Collections/Arr.php` :263-279, :480-510).
  ///
  /// The one place of the validator that reads text as an index.
  static int canonicalIndex(String text) {
    // The canonical form of an index starts with a digit and has no more of
    // them than the largest integer: anything else is answered without parsing
    // it, for a key may be long.
    if (text.isEmpty || text.length > 19) {
      return -1;
    }
    final first = text.codeUnitAt(0);
    if (first < 0x30 || first > 0x39) {
      return -1;
    }
    final index = int.tryParse(text);
    return index != null && index >= 0 && '$index' == text ? index : -1;
  }

  /// [index] when it is one of a list of [length], else null.
  int? indexIn(int length) => index >= 0 && index < length ? index : null;

  @override
  String toString() => key;
}

/// A list of the input without the elements an exclude rule left out: the
/// others keep their index, [InputPath.lookup] finds nothing in the place of
/// one, and it reads as null.
///
/// The gaps are shared by the lists made one after the other, each with one
/// more, so leaving out n elements does not copy the list n times.
final class ListWithGaps extends ListBase<Object?> {
  ListWithGaps._(this._values, this._gaps, this._count);

  /// [source] with a gap at [index] too. [source] stays as it is.
  factory ListWithGaps.at(List<Object?> source, int index) {
    if (source is! ListWithGaps) {
      return ListWithGaps._(source, {index: 1}, 1);
    }
    final gaps = source._gaps.length == source._count
        ? source._gaps
        : {
            for (final MapEntry(:key, :value) in source._gaps.entries)
              if (value <= source._count) key: value,
          };
    gaps.putIfAbsent(index, () => gaps.length + 1);
    return ListWithGaps._(source._values, gaps, gaps.length);
  }

  /// A list with the elements and the gaps of [source], to be changed.
  static List<Object?> copy(List<Object?> source) => source is ListWithGaps
      ? ListWithGaps._([...source._values], source._gaps, source._count)
      : [...source];

  /// Whether [list] has a gap at [index].
  static bool isGap(List<Object?> list, int index) =>
      list is ListWithGaps && list._isGap(index);

  final List<Object?> _values;

  // Each gap with its number, from 1. Those above [_count] came later, in a
  // list made from this one.
  final Map<int, int> _gaps;
  final int _count;

  bool _isGap(int index) => (_gaps[index] ?? _count + 1) <= _count;

  @override
  int get length => _values.length;

  @override
  set length(int length) => _values.length = length;

  @override
  Object? operator [](int index) => _isGap(index) ? null : _values[index];

  @override
  void operator []=(int index, Object? value) => _values[index] = value;
}

/// What the exclude rules of a run left out of its input, for a rule that
/// counts the values of the whole input: it takes them off its count. To read
/// what is left again after each of them takes time quadratic in their number.
///
/// The validator keeps it in the memo of the run, under this type, from the
/// first of them on.
final class LeftOut {
  /// The one in [memo], when [data] is what it has left of the input.
  static LeftOut? of(Map<Object, Object?> memo, Map<String, Object?> data) =>
      switch (memo[LeftOut]) {
        final LeftOut leftOut when identical(leftOut._input, data) => leftOut,
        _ => null,
      };

  Map<String, Object?>? _input;

  /// Each change of the input, in their order: the [value] that is [gone]
  /// from [path], or the empty map that is left there of what held one.
  final List<({InputPath path, Object? value, bool gone})> changes = [];

  /// Notes that [input] is what the rules see now, and that nothing is at
  /// [path], where [was] was before.
  void note(InputPath path, PathLookup was, Map<String, Object?> input) {
    _input = input;
    // Below a map without a key type nothing is left out, for it is not
    // written to.
    if (!was.found || path.lookup(input).found) {
      return;
    }
    changes.add((path: path, value: was.value, gone: true));
    final holder = path.parent;
    if (holder.lookup(input).value case Map<Object?, Object?>(isEmpty: true)) {
      changes.add((
        path: holder,
        value: const <String, Object?>{},
        gone: false,
      ));
    }
  }
}

/// What [InputPath.lookup] found.
typedef PathLookup = ({bool found, Object? value});

const PathLookup _missing = (found: false, value: null);

/// A concrete place in the input: `items.2.id` as the segments `items`,
/// `2` and `id`.
final class InputPath {
  /// The path of [segments].
  InputPath(Iterable<PathSegment> segments)
    : this._(List.unmodifiable(segments));

  InputPath._(this.segments);

  /// The input itself: no segment.
  static final InputPath root = InputPath._(const <PathSegment>[]);

  /// A path as code writes it (`ValidationContext.dig`, a sibling key):
  /// one segment for each part between dots.
  static InputPath parse(String written) => InputPath._([
    for (final part in _writtenParts(written)) PathSegment(part),
  ]);

  /// [dotted], an attribute as [InputPath.dotted] rendered it, read back as
  /// a path: split at every dot, so a key that holds a dot comes back as
  /// several segments.
  ///
  /// Only for a `ValidationContext` built from a dotted attribute alone;
  /// the validator keeps the path it found, so a key that holds a dot or
  /// an asterisk stays one key there (Laravel's `Validator::parseData`).
  static InputPath legacyReparse(String dotted) =>
      InputPath._([for (final part in dotted.split('.')) PathSegment(part)])
        .._dotted = dotted;

  /// The segments, the outermost first. Not to be changed.
  final List<PathSegment> segments;

  /// The number of segments.
  int get length => segments.length;

  String? _dotted;

  /// The path as an error key and a message show it: the keys joined with
  /// dots, as they are. Nothing is escaped, so two paths can render alike
  /// (the key `a.b` and the keys `a` then `b`).
  String get dotted {
    final kept = _dotted;
    if (kept != null) {
      return kept;
    }
    // A long key is in the name of all that is below it, and the client writes
    // the keys: only a short name is kept.
    final rendered = _render();
    return rendered.length > 256 ? rendered : _dotted = rendered;
  }

  String _render() {
    // Rendered for each item of a list: the short ones without a buffer.
    switch (segments) {
      case [final only]:
        return only.key;
      case [final a, final b]:
        return '${a.key}.${b.key}';
      case [final a, final b, final c]:
        return '${a.key}.${b.key}.${c.key}';
    }
    final out = StringBuffer();
    for (var i = 0; i < segments.length; i++) {
      if (i > 0) {
        out.write('.');
      }
      out.write(segments[i].key);
    }
    return out.toString();
  }

  /// This path one [segment] deeper.
  InputPath child(PathSegment segment) => InputPath._([...segments, segment]);

  /// This path continued by [below].
  InputPath descend(InputPath below) =>
      InputPath._([...segments, ...below.segments]);

  /// An input with [value] at this path and nothing else.
  Map<String, Object?> holding(Object? value) {
    var input = value;
    for (final segment in segments.reversed) {
      input = <String, Object?>{segment.key: input};
    }
    return input! as Map<String, Object?>;
  }

  /// The path of what holds this one. The root has none.
  InputPath get parent => segments.isEmpty
      ? throw StateError('The root of the input has no parent.')
      : InputPath._(segments.sublist(0, segments.length - 1));

  /// Whether this path, or one that holds it, is one of [paths].
  bool isAtOrBelowAny(Set<InputPath> paths) {
    if (paths.isEmpty) {
      return false;
    }
    if (paths.contains(this)) {
      return true;
    }
    for (var length = segments.length - 1; length > 0; length--) {
      if (paths.contains(InputPath._(segments.sublist(0, length)))) {
        return true;
      }
    }
    return false;
  }

  /// What is at this path in [data], and whether the path exists there (a
  /// `null` value still counts). In a map a segment is its key; in a list,
  /// the canonical form of an index that exists.
  PathLookup lookup(Object? data) {
    Object? current = data;
    final segments = this.segments;
    for (var i = 0; i < segments.length; i++) {
      final segment = segments[i];
      if (current is Map<Object?, Object?>) {
        final value = current[segment.key];
        if (value == null && !current.containsKey(segment.key)) {
          return _missing;
        }
        current = value;
      } else if (current is List<Object?>) {
        final index = segment.indexIn(current.length);
        if (index == null || ListWithGaps.isGap(current, index)) {
          return _missing;
        }
        current = current[index];
      } else {
        return _missing;
      }
    }
    return (found: true, value: current);
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) {
      return true;
    }
    if (other is! InputPath || other.segments.length != segments.length) {
      return false;
    }
    for (var i = 0; i < segments.length; i++) {
      if (segments[i].key != other.segments[i].key) {
        return false;
      }
    }
    return true;
  }

  @override
  late final int hashCode = _hash();

  int _hash() {
    var hash = segments.length;
    for (final segment in segments) {
      hash = Object.hash(hash, segment.key);
    }
    return hash;
  }

  @override
  String toString() => dotted;
}

/// A rule key, or the field a rule names: a path in which a part may be
/// `*`, any key of the list or map there (`items.*.id`).
final class PathPattern {
  PathPattern._(this.written, this.parts);

  /// [written] as a pattern: one part for each part between dots, and a
  /// part that is `*` alone a wildcard.
  static PathPattern parse(String written) => PathPattern._(written, [
    for (final part in _writtenParts(written)) part == '*' ? null : part,
  ]);

  /// [parse] for the key of a rule, kept for the next validation: the keys
  /// are the application's and the same each time.
  static PathPattern ofRule(String written) {
    final kept = _kept[written];
    if (kept != null) {
      return kept;
    }
    if (_kept.length == _mostKept) {
      _kept.remove(_kept.keys.first);
    }
    return _kept[written] = parse(written);
  }

  static final Map<String, PathPattern> _kept = {};
  static const int _mostKept = 512;

  /// [concrete] as a pattern, for what is written below it: each segment
  /// the key it is, a key that holds a dot or is an asterisk included, so
  /// the pattern matches [concrete] alone.
  static PathPattern exact(InputPath concrete) => PathPattern._(
    concrete.dotted,
    [for (final segment in concrete.segments) segment.key],
  );

  /// The pattern as it was written: what `ValidationContext.pattern` holds
  /// and custom messages and attribute names are keyed by.
  final String written;

  /// The parts, the outermost first; null is a wildcard.
  final List<String?> parts;

  /// [parts] as segments; null is a wildcard.
  late final List<PathSegment?> segments = [
    for (final part in parts) part == null ? null : PathSegment(part),
  ];

  /// Whether [written] holds an asterisk anywhere, as a part or in one.
  late final bool hasAsterisk = written.contains('*');

  /// The last part as written (the name of the field, for a column).
  String get lastPart => parts.last ?? '*';

  /// This pattern continued by the written [key] (`items.*` and `meta.id`
  /// are `items.*.meta.id`).
  PathPattern append(String key) =>
      PathPattern._('$written.$key', [...parts, ...parse(key).parts]);

  /// Whether one path can match both this pattern and [other].
  bool meets(PathPattern other) {
    final theirs = other.parts;
    if (theirs.length != parts.length) {
      return false;
    }
    // From the end: the keys of one list differ in their last part.
    for (var i = parts.length - 1; i >= 0; i--) {
      final a = parts[i];
      final b = theirs[i];
      if (a != b && a != null && b != null) {
        return false;
      }
    }
    return true;
  }

  /// The concrete paths of [data] this pattern matches: one for each key
  /// or element a wildcard meets, in the order [data] holds them. A part
  /// that is not a wildcard is followed whether [data] holds it or not, so
  /// a pattern without an asterisk is its own single path.
  List<InputPath> expand(Object? data) {
    if (!hasAsterisk) {
      return [own];
    }
    final results = <InputPath>[];
    final literal = segments;
    final stack = <PathSegment>[];
    void walk(Object? current, int at) {
      if (at == parts.length) {
        results.add(InputPath._(List.of(stack)));
        return;
      }
      final segment = literal[at];
      if (segment == null) {
        if (current is List<Object?>) {
          for (var i = 0; i < current.length; i++) {
            stack.add(PathSegment.element(i));
            walk(current[i], at + 1);
            stack.removeLast();
          }
        } else if (current is Map<Object?, Object?>) {
          for (final key in current.keys) {
            stack.add(PathSegment('$key'));
            walk(current[key], at + 1);
            stack.removeLast();
          }
        }
        return;
      }
      final child = switch (current) {
        Map<Object?, Object?>() => current[segment.key],
        List<Object?>() => switch (segment.indexIn(current.length)) {
          final int index => current[index],
          null => null,
        },
        _ => null,
      };
      stack.add(segment);
      walk(child, at + 1);
      stack.removeLast();
    }

    walk(data, 0);
    return results;
  }

  /// This pattern as [concrete] sees it, an attribute that [matchedBy]
  /// matched: each asterisk here is replaced by the key [concrete] has at
  /// the matching wildcard of [matchedBy], in order, so `items.*.b` is
  /// `items.2.b` seen from `items.2.a` of `items.*.a` (Laravel's
  /// `getExplicitKeys` and `replaceAsterisksInParameters`). An asterisk
  /// with no key left stays the key `*`; without an asterisk here or in
  /// [matchedBy], every part is the key it writes.
  InputPath resolveAgainst(
    InputPath concrete, {
    required PathPattern matchedBy,
  }) {
    if (!hasAsterisk || !matchedBy.hasAsterisk) {
      return own;
    }
    final keys = <String>[];
    final matched = matchedBy.parts;
    final from = concrete.segments;
    for (var i = 0; i < matched.length && i < from.length; i++) {
      if (matched[i] == null) {
        keys.add(from[i].key);
      }
    }
    var next = 0;
    String key() => next < keys.length ? keys[next++] : '*';
    return InputPath._([
      for (final part in parts)
        PathSegment(
          part == null
              ? key()
              : part.contains('*')
              ? part.replaceAllMapped('*', (_) => key())
              : part,
        ),
    ]);
  }

  /// Every part as the key it writes, a wildcard as the key `*`.
  late final InputPath own = InputPath._([
    for (final part in parts) PathSegment(part ?? '*'),
  ]).._dotted = written;

  // By its parts: a key may hold a dot, so two patterns may be written alike.
  @override
  bool operator ==(Object other) {
    if (identical(this, other)) {
      return true;
    }
    if (other is! PathPattern || other.parts.length != parts.length) {
      return false;
    }
    for (var i = 0; i < parts.length; i++) {
      if (parts[i] != other.parts[i]) {
        return false;
      }
    }
    return true;
  }

  @override
  int get hashCode => Object.hashAll(parts);

  @override
  String toString() => written;
}

// The parts of a path or pattern as code writes it: the text between its
// dots. The one reader of a written path.
List<String> _writtenParts(String written) => written.split('.');
