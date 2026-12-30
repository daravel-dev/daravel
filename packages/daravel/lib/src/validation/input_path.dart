/// Where an attribute is in the input, as the validator holds it: a list of
/// segments made once, where a dotted string was split again by every
/// reader.
///
/// Not exported. `ValidationContext.attribute`, the keys of the errors and
/// the messages keep the dotted string, which [InputPath.dotted] renders.
library;

import 'dart:collection';

import '../foundation/key_index.dart';
import '../foundation/secret_hash.dart';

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

  /// What [key] adds to the hash code of a path. The client writes the keys
  /// of the input, and few of one map can have one `hashCode`; but in maps of
  /// maps they make many paths, which would all have one hash code. It is
  /// kept, for a key may be long and stand above many others.
  late final int hash = secretHash(key);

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

/// The maps that a run of the validator follows its paths through.
///
/// A path is followed from the root of the input for each element of a list,
/// and again by each rule that names another field. The client writes the
/// keys, and can choose them so that a map goes through all of them to find
/// one. So a map with many is looked at when paths have led through it many
/// times, and where a key meets many others a copy is read in its place,
/// whose hash codes the client does not know.
final class InputMaps {
  /// To find a key, a run goes past no more than this many others.
  static const int _few = 64;

  // For each map with more keys than that. By identity.
  Map<Map<Object?, Object?>, _InputMap>? _maps;
  Map<String, Object?>? _view;

  /// The map to look for a key of [map] in.
  Map<Object?, Object?> of(Map<Object?, Object?> map) {
    if (map.length <= _few) {
      return map;
    }
    final known = (_maps ??= Map.identity())[map] ??= _InputMap();
    final read = known.read;
    if (read != null) {
      return read;
    }
    // To look at a map takes longer than to find a few keys in it: a row of a
    // wide sheet, validated by itself, is asked for no more than those.
    if (++known.asked <= _few || known.asked <= map.length >> 3) {
      return map;
    }
    return known.read = _isCrowded(map)
        ? (HashMap(hashCode: newSecretHash())..addAll(map))
        : map;
  }

  static bool _isCrowded(Map<Object?, Object?> map) {
    final index = KeyIndex(map.length);
    for (final key in map.keys) {
      if (index.add(key.hashCode, isNew: true) > _few) {
        return true;
      }
    }
    return false;
  }

  /// A copy of [map] that the run may change.
  Map<Object?, Object?> copy(Map<Object?, Object?> map) {
    if (map.length <= _few) {
      return map is Map<String, Object?>
          ? <String, Object?>{...map}
          : <Object?, Object?>{...map};
    }
    final copy = map is Map<String, Object?>
        ? LinkedHashMap<String, Object?>(hashCode: newSecretHash())
        : LinkedHashMap<Object?, Object?>(hashCode: newSecretHash());
    copy.addAll(map);
    (_maps ??= Map.identity())[copy] = _InputMap()..read = copy;
    return copy;
  }

  /// A view of [map], a [copy], in place of the one before.
  Map<String, Object?> view(Map<String, Object?> map) {
    final view = MapView(map);
    if (map.length > _few) {
      (_maps ??= Map.identity())
        ..remove(_view)
        ..[view] = (_InputMap()..read = map);
      _view = view;
    }
    return view;
  }
}

/// What [InputMaps] knows of a map.
final class _InputMap {
  /// How many times a key was looked for in it.
  int asked = 0;

  /// The map to read in its place, or itself, once it was looked at.
  Map<Object?, Object?>? read;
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
  void note(
    InputPath path,
    PathLookup was,
    Map<String, Object?> input,
    InputMaps maps,
  ) {
    _input = input;
    if (!was.found || path.lookup(input, maps).found) {
      return;
    }
    changes.add((path: path, value: was.value, gone: true));
    final holder = path.parent;
    if (holder.lookup(input, maps).value case Map<Object?, Object?>(
      isEmpty: true,
    )) {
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
  /// one segment for each part between dots, as Laravel's `data_get` reads it.
  static InputPath parse(String written) =>
      InputPath._([for (final part in written.split('.')) PathSegment(part)]);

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
  /// the canonical form of an index that exists. A run of the validator gives
  /// its [maps].
  PathLookup lookup(Object? data, [InputMaps? maps]) {
    Object? current = data;
    final segments = this.segments;
    for (var i = 0; i < segments.length; i++) {
      final segment = segments[i];
      if (current is Map<Object?, Object?>) {
        final map = maps == null ? current : maps.of(current);
        final value = map[segment.key];
        if (value == null && !map.containsKey(segment.key)) {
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
      hash = Object.hash(hash, segment.hash);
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
  /// part that is `*` alone a wildcard. A dot behind a backslash is one of
  /// the key, without the backslash: `a\.b` is the key `a.b`.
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

  /// The pattern as it was written: what `ValidationContext.pattern` holds.
  final String written;

  /// The pattern as custom messages and attribute names are keyed by: as
  /// [written], an escaped dot without its backslash.
  late final String dotted = written.contains(_escapedDot)
      ? [for (final part in parts) part ?? '*'].join('.')
      : written;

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

  /// Whether a `*` of this pattern stands for a key of [path] that holds a
  /// dot. `[^.]*`, which Laravel compares names with, does not match it.
  bool takesDot(InputPath path) {
    final segments = path.segments;
    for (var i = 0; i < segments.length; i++) {
      final key = segments[i].key;
      if (key.contains('.') && (i >= parts.length || parts[i] != key)) {
        return true;
      }
    }
    return false;
  }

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
  /// a pattern without an asterisk is its own single path. A run of the
  /// validator gives its [maps].
  List<InputPath> expand(Object? data, [InputMaps? maps]) {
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
          for (final MapEntry(:key, :value) in current.entries) {
            stack.add(PathSegment('$key'));
            walk(value, at + 1);
            stack.removeLast();
          }
        }
        return;
      }
      final child = switch (current) {
        Map<Object?, Object?>() => (maps?.of(current) ?? current)[segment.key],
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
    // The segments themselves, which know their hash code by now.
    final keys = <PathSegment>[];
    final matched = matchedBy.parts;
    final from = concrete.segments;
    for (var i = 0; i < matched.length && i < from.length; i++) {
      if (matched[i] == null) {
        keys.add(from[i]);
      }
    }
    var next = 0;
    PathSegment key() => next < keys.length ? keys[next++] : PathSegment('*');
    return InputPath._([
      for (final part in parts)
        part == null
            ? key()
            : PathSegment(
                part.contains('*')
                    ? part.replaceAllMapped('*', (_) => key().key)
                    : part,
              ),
    ]);
  }

  /// Every part as the key it writes, a wildcard as the key `*`.
  late final InputPath own = InputPath._([
    for (final part in parts) PathSegment(part ?? '*'),
  ]).._dotted = dotted;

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
  int get hashCode =>
      Object.hashAll([for (final segment in segments) segment?.hash]);

  @override
  String toString() => written;
}

const String _escapedDot = r'\.';

// The parts of a pattern: the text between its dots, but for those behind a
// backslash, which are of the key (Laravel's `encodeAttributeWithPlaceholder`,
// 12.75 Validator.php :1756-1759). The one reader of a pattern.
List<String> _writtenParts(String written) {
  if (!written.contains(_escapedDot)) {
    return written.split('.');
  }
  final parts = <String>[];
  var part = '';
  final keys = written.split(_escapedDot);
  for (var i = 0; i < keys.length; i++) {
    final between = keys[i].split('.');
    part = i == 0 ? between.first : '$part.${between.first}';
    for (final next in between.skip(1)) {
      parts.add(part);
      part = next;
    }
  }
  return parts..add(part);
}
