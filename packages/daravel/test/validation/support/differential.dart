import 'dart:async';
import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:daravel/src/validation/input_path.dart';
import 'package:daravel/src/validation/key_pattern.dart';

import 'frozen/frozen.dart' as frozen;
import 'input_path_seed_cases.dart';
import 'rule_catalog.dart';

/// Runs the validator of `package:daravel` and the frozen copy of it
/// (`frozen/`) on the same input and rules, and says where the two differ.
///
/// What is compared ([Outcome]): the exception of building the validator
/// and of `run()` (type and message), `validated()` before `run()`,
/// `errors` (keys, their order, every message), `failed()`, `validated()`
/// (maps and lists by their type, keys in their order), and everything
/// the rules were shown while they ran: a [Probe] among the rules writes
/// down its `ValidationContext`, and a `forEach` callback its item. A
/// [DiffCase.deep] case (the seed cases, and one generated case in four)
/// adds what `ValidatedData.get` and `has` answer, a second round on the
/// same validator through `validate()` (its `ValidationException`), what
/// an `after` hook is shown and adds with `addError`, and a full probe at
/// the end of every rule list.

/// [data] with the keys the frozen copy reads otherwise than the
/// validator does since #832 renamed (each `.` as `·`, each `*` as `∗`),
/// and the counts of the keys holding a dot or an asterisk that were
/// [renamed] and [kept]. The frozen copy reads a key otherwise when:
///
/// - it holds a dot and a wildcard of a rule key (or of a key below one,
///   given by `forEachNested`) meets it: the frozen copy reads it as
///   several levels;
/// - it holds an asterisk on the path of an attribute with a `confirmed`
///   rule without a field, the two copies read different values for
///   `<attribute>_confirmation` (the frozen copy puts keys in place of
///   the asterisks), and it is one of the fewest such keys whose renaming
///   makes both resolve the same path;
/// - it is `*` and on the path of an attribute with a `forEachNested`
///   rule: the frozen copy re-expands `<attribute>.<key>`, where it is a
///   wildcard again;
/// - it holds a dot and is on the path of a leaf whose dotted text a
///   `distinct` pattern matches in one copy and not in the other, and the
///   pattern meets an attribute the rule runs on: the frozen copy matches
///   the dotted text of every leaf.
/// - it holds a dot and is on the path of a leaf that the parameter of an
///   `in_array` rule that runs matches in one copy and not in the other
///   (the frozen copy matches the dot in the key as a nesting dot), or
///   that it matches in the frozen copy where another matching leaf has
///   the same dotted text: the frozen copy keeps one value for that text
///   (#852).
///
/// A rule counts only where it runs: in the arm of `when` or `unless`
/// that the compared data chooses, and on an attribute the validator does
/// not skip it for (missing, blank, or null under a `nullable` in the same
/// rule list).
///
/// The renaming is done in rounds on what the last one gave, until a round
/// finds nothing (a renamed key can change what another rule reads). The
/// arms are chosen once for those rounds; when the result would choose
/// other arms, the rounds start again from [data] with its choice. If that
/// choice is one already tried, the rounds go on from the last result
/// instead, each choosing the arms on the data it is given: nothing
/// misread is left, but a key renamed for an arm the compared data no
/// longer takes can stay renamed.
///
/// Every other key is left as it is, so both copies still read it. A
/// renamed key is renamed in its map wherever that map is held. A map or
/// list that holds a renamed key, or holds one that does, is copied; any
/// other is itself. A copy holds the copy of itself where the original
/// held itself.
({Map<String, Object?> data, int renamed, int kept}) plainKeys(
  Map<String, Object?> data,
  Map<String, List<RuleSpec>> rules,
) {
  final inputKeys = (_inputKeys(rules).toList()..sort());
  String arms(bool Function(String key) holds) =>
      [for (final key in inputKeys) holds(key) ? '1' : '0'].join();

  // Each arm choice is tried at most once, and there are finitely many,
  // so this loop ends. If the choice comes back to one already tried, the
  // rounds go on from that result choosing the arms on the data they are
  // given, which compares a few more keys renamed and never one misread.
  final tried = <String>{};
  var holds = data.containsKey;
  Map<String, Object?> current;
  while (true) {
    tried.add(arms(holds));
    current = _rounds(data, rules, holds);
    final now = arms(current.containsKey);
    if (now == arms(holds)) {
      break;
    }
    if (tried.contains(now)) {
      current = _rounds(current, rules, null);
      break;
    }
    holds = current.containsKey;
  }
  final kept = _dottedKeys(current);
  return (data: current, renamed: _dottedKeys(data) - kept, kept: kept);
}

// [plainKeys] with the arms chosen by [holds], or on the data each round
// is given when it is null. Each round renames only keys that are there
// and hold a `.` or a `*`, into keys that hold neither, and adds no key;
// so each round has fewer such keys than the last, and the rounds end.
Map<String, Object?> _rounds(
  Map<String, Object?> data,
  Map<String, List<RuleSpec>> rules,
  bool Function(String key)? holds,
) {
  var current = data;
  while (true) {
    final renames = _misread(current, rules, holds ?? current.containsKey);
    if (renames.isEmpty) {
      return current;
    }
    current = _renamed(current, renames);
  }
}

// The keys that hold a `.` or a `*` in [data], each map counted once.
int _dottedKeys(Map<String, Object?> data) {
  var count = 0;
  final seen = Set<Object>.identity()..add(data);
  final stack = <Object>[data];
  while (stack.isNotEmpty) {
    final node = stack.removeLast();
    final Iterable<Object?> children;
    if (node is Map<Object?, Object?>) {
      count += node.keys
          .where((k) => k is String && (k.contains('.') || k.contains('*')))
          .length;
      children = node.values;
    } else {
      children = node as List<Object?>;
    }
    for (final child in children) {
      if ((child is Map<Object?, Object?> || child is List<Object?>) &&
          seen.add(child!)) {
        stack.add(child);
      }
    }
  }
  return count;
}

// The input keys that `when` and `unless` in [rules] test, in every arm.
Set<String> _inputKeys(Map<String, List<RuleSpec>> rules) {
  final keys = <String>{};
  void scan(List<RuleSpec> specs) {
    for (final spec in specs) {
      switch (spec) {
        case Each(rules: final list):
          scan(list);
        case EachNested(rules: final map):
          map.values.forEach(scan);
        case Conditional(:final inputKey, :final rules, :final otherwise):
          if (inputKey != null) {
            keys.add(inputKey);
          }
          scan(rules);
          scan(otherwise);
        case Dsl() || Twin() || Probe() || EachAgain():
          break;
      }
    }
  }

  rules.values.forEach(scan);
  return keys;
}

// One round of [_rounds]: the keys of [data] to rename, by the map that
// holds them, with the arms of `when` and `unless` chosen by [holdsKey].
Map<Object, Set<String>> _misread(
  Map<String, Object?> data,
  Map<String, List<RuleSpec>> rules,
  bool Function(String key) holdsKey,
) {
  final patterns = <String>{};
  final nested = <String>{};
  // The rule lists that hold `confirmed` or `distinct`, by pattern.
  final confirmed = <String, List<_RuleList>>{};
  final distinct = <String, List<_RuleList>>{};
  // The rule lists that hold `in_array`, by its parameter and pattern.
  final inArray = <String, Map<String, List<_RuleList>>>{};
  void named(String name, String key, _RuleList list) {
    if (name == 'nullable') {
      list.nullable = true;
    } else if (name == 'confirmed') {
      (confirmed[key] ??= []).add(list);
    } else if (name == 'distinct' || name.startsWith('distinct:')) {
      (distinct[key] ??= []).add(list);
    } else if (name.startsWith('in_array:')) {
      ((inArray[name.substring('in_array:'.length)] ??= {})[key] ??= []).add(
        list,
      );
    }
  }

  // [specs] of the pattern [key], into [list]; [depth] counts the
  // `forEach` rules they are inside, whose `forEachNested` keys the
  // validator plans as lists apart.
  void scan(List<RuleSpec> specs, String key, _RuleList list, int depth) {
    for (final spec in specs) {
      switch (spec) {
        case Dsl(:final text):
          for (final name in text.split('|')) {
            named(name, key, list);
          }
        case Twin(:final label):
          named(label.split('#').first, key, list);
        case Each(rules: final inner):
          scan(inner, key, list, depth + 1);
        case EachNested(rules: final map):
          nested.add(key);
          for (final MapEntry(key: below, value: inner) in map.entries) {
            patterns.add('$key.$below');
            scan(inner, '$key.$below', list.below(depth, below), 0);
          }
        case Conditional(
          :final unless,
          :final constant,
          :final inputKey,
          :final rules,
          :final otherwise,
        ):
          // The arm both copies take on this input: they are given the same
          // condition ([Conditional.today], [Conditional.before]), and
          // decide it once, on the whole input.
          final holds = inputKey == null ? constant : holdsKey(inputKey);
          scan(holds != unless ? rules : otherwise, key, list, depth);
        case Probe() || EachAgain():
          break;
      }
    }
  }

  for (final MapEntry(:key, value: specs) in rules.entries) {
    patterns.add(key);
    scan(specs, key, _RuleList(), 0);
  }

  // Whether the validator runs a rule that is not implicit, such as
  // `confirmed` or `distinct`, on [path] from one of the [lists] that hold
  // it: not when the attribute is missing or blank, or null under a
  // `nullable` in that list.
  bool runs(InputPath path, List<_RuleList> lists) {
    final (:found, :value) = path.lookup(data);
    return found &&
        !(value is String && value.trim().isEmpty) &&
        lists.any((list) => value != null || !list.nullable);
  }

  final renames = Map<Object, Set<String>>.identity();
  // Renames the keys along [path] that [which] picks, by their place.
  void mark(InputPath path, bool Function(int at, String key) which) {
    Object? current = data;
    for (var i = 0; i < path.length; i++) {
      final segment = path.segments[i];
      switch (current) {
        case final Map<Object?, Object?> map:
          // A key the rule writes and the input does not hold (a literal
          // part past the input) is not renamed, and nothing below it is.
          if (!map.containsKey(segment.key)) {
            return;
          }
          if (which(i, segment.key)) {
            (renames[map] ??= {}).add(segment.key);
          }
          current = map[segment.key];
        case final List<Object?> list:
          final index = segment.indexIn(list.length);
          if (index == null) {
            return;
          }
          current = list[index];
        default:
          return;
      }
    }
  }

  String plain(String key) => key.replaceAll('.', '·').replaceAll('*', '∗');

  // `<attribute>_confirmation` of [path] as the frozen copy resolves it,
  // and as today's validator does.
  (String, InputPath) confirmation(InputPath path, String written) => (
    frozen.ValidationContext(
      attribute: path.dotted,
      pattern: written,
      value: null,
      present: false,
      data: const {},
    ).resolve('${path.dotted}_confirmation'),
    path.parent.child(PathSegment('${path.segments.last.key}_confirmation')),
  );

  for (final written in patterns) {
    final pattern = PathPattern.parse(written);
    for (final path in pattern.expand(data)) {
      mark(path, (at, key) => pattern.parts[at] == null && key.contains('.'));
      final holding = confirmed[written];
      if (holding != null && runs(path, holding)) {
        final (then, now) = confirmation(path, written);
        final found = now.lookup(data);
        final agree =
            frozen.ValidationContext.exists(data, then) == found.found &&
            identical(frozen.ValidationContext.dig(data, then), found.value);
        final starred = [
          for (var i = 0; i < path.length; i++)
            if (path.segments[i].key.contains('*')) i,
        ];
        if (then != now.dotted && !agree && starred.isNotEmpty) {
          // The fewest of them whose renaming makes both resolve alike.
          var pick = starred.toSet();
          search:
          for (var size = 1; size < starred.length; size++) {
            for (final subset in _subsets(starred, size)) {
              final renamed = InputPath([
                for (var i = 0; i < path.length; i++)
                  subset.contains(i)
                      ? PathSegment(plain(path.segments[i].key))
                      : path.segments[i],
              ]);
              final (then2, now2) = confirmation(renamed, written);
              if (then2 == now2.dotted) {
                pick = subset;
                break search;
              }
            }
          }
          mark(path, (at, key) => pick.contains(at));
        }
      }
      if (nested.contains(written)) {
        mark(path, (at, key) => key == '*');
      }
    }
  }

  for (final MapEntry(key: written, value: holding) in distinct.entries) {
    if (!PathPattern.parse(written)
        .expand(data)
        .any((path) => runs(path, holding))) {
      continue;
    }
    final pattern = KeyPattern(written, crossDots: false);
    final depth = PathPattern.parse(written).parts.length;
    final keys = <PathSegment>[];
    final holders = <Map<Object?, Object?>?>[];
    void leaf() {
      if (!keys.any((segment) => segment.key.contains('.'))) {
        return;
      }
      final then = pattern.matches(
        keys.map((segment) => segment.key).join('.'),
      );
      final now =
          keys.length == depth &&
          [for (var i = 0; i < depth; i++) pattern.matchesPart(i, keys[i].key)]
              .every((matches) => matches);
      if (then != now) {
        for (var i = 0; i < keys.length; i++) {
          final holder = holders[i];
          if (holder != null && keys[i].key.contains('.')) {
            (renames[holder] ??= {}).add(keys[i].key);
          }
        }
      }
    }

    // The leaves of `Arr::dot` no more levels down than the pattern has
    // parts, as both copies walk them.
    void walk(Object? node) {
      void visit(Map<Object?, Object?>? holder, PathSegment key, Object? v) {
        keys.add(key);
        holders.add(holder);
        final empty = switch (v) {
          Map<Object?, Object?>() => v.isEmpty,
          List<Object?>() => v.isEmpty,
          _ => null,
        };
        if (empty ?? true) {
          leaf();
        } else if (keys.length < depth) {
          walk(v);
        }
        keys.removeLast();
        holders.removeLast();
      }

      switch (node) {
        case final Map<Object?, Object?> map:
          for (final MapEntry(:key, value: held) in map.entries) {
            // Only a String key can be renamed; a key of another type
            // whose text holds a dot would be found again every round.
            visit(key is String ? map : null, PathSegment('$key'), held);
          }
        case final List<Object?> list:
          for (var i = 0; i < list.length; i++) {
            visit(null, PathSegment.element(i), list[i]);
          }
      }
    }

    walk(data);
  }

  for (final MapEntry(key: other, value: holding) in inArray.entries) {
    if (!holding.entries.any(
      (entry) =>
          PathPattern.parse(entry.key)
              .expand(data)
              .any((path) => runs(path, entry.value)),
    )) {
      continue;
    }
    final pattern = KeyPattern(other, crossDots: true);
    // Today's validator writes the dot in a key as a character the
    // parameter does not hold, which only a `*` matches.
    var unit = 0xE000;
    while (other.codeUnits.contains(unit)) {
      unit++;
    }
    final dot = String.fromCharCode(unit);
    final keys = <String>[];
    final holders = <Map<Object?, Object?>?>[];
    // The matching leaves of the frozen copy by dotted text, each as the
    // keys holding a dot on its path (by the map that holds them).
    final byText = <String, List<List<(Map<Object?, Object?>, String)>>>{};
    void leaf() {
      final dotted = [
        for (var i = 0; i < keys.length; i++)
          if (keys[i].contains('.') && holders[i] != null)
            (holders[i]!, keys[i]),
      ];
      final text = keys.isEmpty ? '' : keys.join('.');
      final then = pattern.matches(text);
      final now = pattern.matches(
        keys.isEmpty
            ? ''
            : [for (final key in keys) key.replaceAll('.', dot)].join('.'),
      );
      if (then != now) {
        for (final (holder, key) in dotted) {
          (renames[holder] ??= {}).add(key);
        }
      } else if (then) {
        (byText[text] ??= []).add(dotted);
      }
    }

    // Every leaf of `Arr::dot`, as both copies walk them: a list or map
    // met again inside itself is not walked again.
    final walking = Set<Object>.identity();
    void walk(Object? node) {
      void visit(Map<Object?, Object?>? holder, String key, Object? v) {
        keys.add(key);
        holders.add(holder);
        final empty = switch (v) {
          Map<Object?, Object?>() => v.isEmpty,
          List<Object?>() => v.isEmpty,
          _ => null,
        };
        if (empty ?? true) {
          leaf();
        } else if (walking.add(v!)) {
          walk(v);
          walking.remove(v);
        }
        keys.removeLast();
        holders.removeLast();
      }

      switch (node) {
        case final Map<Object?, Object?> map:
          for (final MapEntry(:key, value: held) in map.entries) {
            visit(key is String ? map : null, '$key', held);
          }
        case final List<Object?> list:
          for (var i = 0; i < list.length; i++) {
            visit(null, '$i', list[i]);
          }
      }
    }

    if (data.isNotEmpty) {
      walking.add(data);
      walk(data);
    }
    for (final leaves in byText.values) {
      if (leaves.length < 2) {
        continue;
      }
      for (final dotted in leaves) {
        for (final (holder, key) in dotted) {
          (renames[holder] ??= {}).add(key);
        }
      }
    }
  }
  return renames;
}

// One rule list as the validator plans it: the rule key's own list (with
// the arm of `when` or `unless` it takes and what its `forEach` rules
// give), or the list of one `forEachNested` key. Each level of `forEach`
// rules has its own `forEachNested` lists.
final class _RuleList {
  bool nullable = false;
  final List<Map<String, _RuleList>> _levels = [];

  _RuleList below(int depth, String key) {
    while (_levels.length <= depth) {
      _levels.add({});
    }
    return _levels[depth][key] ??= _RuleList();
  }
}

// The subsets of [items] with [size] of them, in order.
Iterable<Set<int>> _subsets(List<int> items, int size, [int from = 0]) sync* {
  if (size == 0) {
    yield <int>{};
    return;
  }
  for (var i = from; i <= items.length - size; i++) {
    for (final rest in _subsets(items, size - 1, i + 1)) {
      yield {items[i], ...rest};
    }
  }
}

// [data] with the keys of [renames] renamed: the maps and lists that hold
// one, or hold one that does (a cycle included), are copied; any other is
// itself. Each copy is recorded before what it holds is copied, so a map
// or list met again inside itself is its copy there, and the copy ends.
Map<String, Object?> _renamed(
  Map<String, Object?> data,
  Map<Object, Set<String>> renames,
) {
  final holdersOf = Map<Object, List<Object>>.identity();
  final seen = Set<Object>.identity()..add(data);
  final stack = <Object>[data];
  while (stack.isNotEmpty) {
    final node = stack.removeLast();
    final children = node is Map<Object?, Object?>
        ? node.values
        : node as List<Object?>;
    for (final child in children) {
      if (child is Map<Object?, Object?> || child is List<Object?>) {
        (holdersOf[child!] ??= []).add(node);
        if (seen.add(child)) {
          stack.add(child);
        }
      }
    }
  }
  final dirty = Set<Object>.identity();
  final pending = [...renames.keys];
  while (pending.isNotEmpty) {
    final node = pending.removeLast();
    if (dirty.add(node)) {
      pending.addAll(holdersOf[node] ?? const []);
    }
  }

  final copies = Map<Object, Object>.identity();
  Object? copy(Object? value) {
    if (value == null || !dirty.contains(value)) {
      return value;
    }
    final done = copies[value];
    if (done != null) {
      return done;
    }
    switch (value) {
      case final Map<Object?, Object?> map:
        final out = map is Map<String, Object?>
            ? <String, Object?>{}
            : <Object?, Object?>{};
        copies[map] = out;
        final names = renames[map] ?? const <String>{};
        for (final MapEntry(:key, value: held) in map.entries) {
          final name = key is String && names.contains(key)
              ? key.replaceAll('.', '·').replaceAll('*', '∗')
              : key;
          out[name] = copy(held);
        }
        return out;
      case final List<Object?> list:
        final out = List<Object?>.of(list);
        copies[list] = out;
        for (var i = 0; i < list.length; i++) {
          out[i] = copy(list[i]);
        }
        return out;
      default:
        return value;
    }
  }

  return copy(data)! as Map<String, Object?>;
}

/// [value] as text that tells a list from a map, an int from a double and
/// one key order from another; with [types], the type of each list and map
/// too. An object that is none of those is itself, by identity.
String describe(Object? value, {bool types = false}) {
  final out = StringBuffer();
  _describe(value, out, types);
  return out.toString();
}

void _describe(Object? value, StringBuffer out, bool types) {
  switch (value) {
    case null:
      out.write('null');
    case final String text:
      out
        ..write('"')
        ..write(
          text.contains('"') || text.contains(r'\')
              ? text.replaceAll(r'\', r'\\').replaceAll('"', r'\"')
              : text,
        )
        ..write('"');
    case final int number:
      out
        ..write('int ')
        ..write(number);
    case final double number:
      out
        ..write('double ')
        ..write(number);
    case final bool flag:
      out.write(flag);
    case final List<Object?> list:
      if (types) {
        out.write(list.runtimeType);
      }
      out.write('[');
      for (final item in list) {
        _describe(item, out, types);
        out.write(', ');
      }
      out.write(']');
    case final Map<Object?, Object?> map:
      if (types) {
        out.write(map.runtimeType);
      }
      out.write('{');
      for (final MapEntry(:key, value: held) in map.entries) {
        _describe(key, out, types);
        out.write(': ');
        _describe(held, out, types);
        out.write(', ');
      }
      out.write('}');
    default:
      out
        ..write(value.runtimeType)
        ..write('#')
        ..write(identityHashCode(value));
  }
}

String _thrown(Object error) => '${error.runtimeType}: $error';

// ---------------------------------------------------------------------------
// What a rule sees
// ---------------------------------------------------------------------------

/// A `ValidationContext` of either library.
abstract interface class Seen {
  String get attribute;
  String get pattern;
  Object? get value;
  bool get present;
  bool get numeric;
  String get locale;
  Map<String, Object?> get data;
  Set<String> get booleans;
  Map<String, String> get attributeNames;
  Map<Object, Object?>? get memo;
  String displayName(String attribute);
  String get ownDisplayName;
  String writtenDisplayName(String path);
  String resolve(String path);
  Object? root(String path);
  bool has(String path);
  Object? sibling(String key);
  Object? dig(Object? source, String path);
  bool exists(Object? source, String path);
}

final class _Today implements Seen {
  _Today(this._c);
  final ValidationContext _c;
  @override
  String get attribute => _c.attribute;
  @override
  String get pattern => _c.pattern;
  @override
  Object? get value => _c.value;
  @override
  bool get present => _c.present;
  @override
  bool get numeric => _c.numeric;
  @override
  String get locale => _c.locale;
  @override
  Map<String, Object?> get data => _c.data;
  @override
  Set<String> get booleans => _c.booleans;
  @override
  Map<String, String> get attributeNames => _c.attributeNames;
  @override
  Map<Object, Object?>? get memo => _c.memo;
  @override
  String displayName(String attribute) => _c.displayName(attribute);
  @override
  String get ownDisplayName => _c.ownDisplayName;
  @override
  String writtenDisplayName(String path) => _c.writtenDisplayName(path);
  @override
  String resolve(String path) => _c.resolve(path);
  @override
  Object? root(String path) => _c.root(path);
  @override
  bool has(String path) => _c.has(path);
  @override
  Object? sibling(String key) => _c.sibling(key);
  @override
  Object? dig(Object? source, String path) =>
      ValidationContext.dig(source, path);
  @override
  bool exists(Object? source, String path) =>
      ValidationContext.exists(source, path);
}

final class _Frozen implements Seen {
  _Frozen(this._c);
  final frozen.ValidationContext _c;
  @override
  String get attribute => _c.attribute;
  @override
  String get pattern => _c.pattern;
  @override
  Object? get value => _c.value;
  @override
  bool get present => _c.present;
  @override
  bool get numeric => _c.numeric;
  @override
  String get locale => _c.locale;
  @override
  Map<String, Object?> get data => _c.data;
  @override
  Set<String> get booleans => _c.booleans;
  @override
  Map<String, String> get attributeNames => _c.attributeNames;
  @override
  Map<Object, Object?>? get memo => _c.memo;
  @override
  String displayName(String attribute) => _c.displayName(attribute);
  @override
  String get ownDisplayName => _c.ownDisplayName;
  @override
  String writtenDisplayName(String path) => _c.writtenDisplayName(path);
  @override
  String resolve(String path) => _c.resolve(path);
  @override
  Object? root(String path) => _c.root(path);
  @override
  bool has(String path) => _c.has(path);
  @override
  Object? sibling(String key) => _c.sibling(key);
  @override
  Object? dig(Object? source, String path) =>
      frozen.ValidationContext.dig(source, path);
  @override
  bool exists(Object? source, String path) =>
      frozen.ValidationContext.exists(source, path);
}

// ---------------------------------------------------------------------------
// Rules both validators can be given
// ---------------------------------------------------------------------------

/// One entry of a rule list, as each of the two libraries takes it. What a
/// rule object is shown while validation runs goes to the `log` of its
/// side.
sealed class RuleSpec {
  const RuleSpec();

  /// The entry for the validator of `package:daravel`.
  Object today(List<String> log);

  /// The entry for the frozen validator.
  Object before(List<String> log);
}

/// A string of the rule DSL: the same text for both.
final class Dsl extends RuleSpec {
  const Dsl(this.text);
  final String text;
  @override
  Object today(List<String> log) => text;
  @override
  Object before(List<String> log) => text;
  @override
  String toString() => "'$text'";
}

/// A rule object of each library, built to do the same.
final class Twin extends RuleSpec {
  const Twin(this.label, this._today, this._before);
  final String label;
  final Object _today;
  final Object _before;
  @override
  Object today(List<String> log) => _today;
  @override
  Object before(List<String> log) => _before;
  @override
  String toString() => 'Twin($label)';
}

/// A rule that writes down what its `ValidationContext` shows it: the
/// attribute, the rule key, the value, its own display name, and for each
/// of [paths] what `resolve`, `has`, `root`, `displayName`,
/// `writtenDisplayName`, `dig` and `exists` answer, for each of [keys] its
/// `sibling`, then the `boolean` attributes and the keys of the memo in
/// the order they hold them, and the input as the rule holds it. A [full]
/// probe also asks for the paths written from its own attribute and rule
/// key (`<attribute>_confirmation`, `<pattern>.*`). It passes, or fails
/// with [failure].
final class Probe extends RuleSpec {
  const Probe({
    required this.paths,
    required this.keys,
    required this.implicit,
    this.failure,
    this.full = false,
  });
  final List<String> paths;
  final List<String> keys;
  final bool implicit;
  final String? failure;
  final bool full;

  @override
  Object today(List<String> log) => _ProbeToday(this, log);
  @override
  Object before(List<String> log) => _ProbeBefore(this, log);

  String? observe(Seen c, List<String> log) {
    final line = StringBuffer()
      ..write('probe ${c.attribute} of ${c.pattern}')
      ..write(' present=${c.present} numeric=${c.numeric} ${c.locale}')
      ..write(' value=${describe(c.value)} own=${c.ownDisplayName}');
    final asked = [
      ...paths,
      if (full) ...[
        c.attribute,
        c.pattern,
        '${c.attribute}_confirmation',
        '${c.pattern}.*',
      ],
    ];
    for (final path in asked) {
      line
        ..write(' [$path -> ${c.resolve(path)}')
        ..write(' has=${c.has(path)} root=${describe(c.root(path))}')
        ..write(' name=${c.displayName(path)}')
        ..write(' written=${c.writtenDisplayName(path)}')
        ..write(' dig=${describe(c.dig(c.data, path))}')
        ..write(' exists=${c.exists(c.data, path)}]');
    }
    for (final key in keys) {
      line.write(' <$key: ${describe(c.sibling(key))}>');
    }
    line
      // The frozen copy adds the key a rule was written under.
      ..write(
        ' booleans=${[for (final b in c.booleans)
          if (!b.contains('*')) b]}',
      )
      ..write(' names=${c.attributeNames}')
      ..write(' data=${_dataOf(c.data, log)}')
      ..write(' memo=${_memoKeys(c.memo)}');
    log.add(line.toString());
    return failure;
  }

  // The input that the last probe writing to a log described, by the log.
  static final Expando<Map<String, Object?>> _described = Expando();

  // [data] described, or `same` when the last probe of [log] described
  // this same map: the input changes, on both sides at once, only when an
  // attribute is excluded.
  static String _dataOf(Map<String, Object?> data, List<String> log) {
    if (identical(_described[log], data)) {
      return 'same';
    }
    _described[log] = data;
    return describe(data);
  }

  // What [memo] keeps, in its order: each kind once, by its key without the
  // input it was read from. The frozen copy reads the input again after each
  // exclusion, and today what was left out ([LeftOut]) is taken off. It also
  // keeps each text it reads as a number, and today only a long one is kept.
  static List<String> _memoKeys(Map<Object, Object?>? memo) => memo == null
      ? const ['none']
      : {
          for (final key in memo.keys)
            if (key != LeftOut)
              ?switch (key) {
                ('PhpLooseString', String()) => null,
                Type() => 'type $key',
                (final String rule, Map<Object?, Object?>(), final String of) ||
                ((final String rule, final String of), Object()) => '$rule $of',
                (final String a, final String b) => '($a, $b)',
                _ => 'other ${key.runtimeType}',
              },
        }.toList();

  @override
  String toString() =>
      'Probe(paths: $paths, keys: $keys, implicit: $implicit, '
      'failure: $failure, full: $full)';
}

final class _ProbeToday extends Rule {
  _ProbeToday(this._spec, this._log);
  final Probe _spec;
  final List<String> _log;
  @override
  String get name => 'probe';
  @override
  bool get implicit => _spec.implicit;
  @override
  String? passes(ValidationContext context) =>
      _spec.observe(_Today(context), _log);
}

final class _ProbeBefore extends frozen.Rule {
  _ProbeBefore(this._spec, this._log);
  final Probe _spec;
  final List<String> _log;
  @override
  String get name => 'probe';
  @override
  bool get implicit => _spec.implicit;
  @override
  String? passes(frozen.ValidationContext context) =>
      _spec.observe(_Frozen(context), _log);
}

String _itemLine(ForEachItem item) =>
    'each ${item.attribute} value=${describe(item.value)} '
    'parent=${describe(item.parent)} input=${describe(item.input)}';

/// `Rules.forEach`: [rules] for each element, whose item is written down.
final class Each extends RuleSpec {
  const Each(this.rules);
  final List<RuleSpec> rules;
  @override
  Object today(List<String> log) => Rules.forEach((item) {
    log.add(_itemLine(item));
    return RuleParser.parseValue([for (final rule in rules) rule.today(log)]);
  });
  @override
  Object before(List<String> log) => frozen.Rules.forEach((item) {
    log.add(_itemLine(item));
    return frozen.RuleParser.parseValue([
      for (final rule in rules) rule.before(log),
    ]);
  });
  @override
  String toString() => 'Each($rules)';
}

/// `Rules.forEachNested`: [rules] for keys of each element.
final class EachNested extends RuleSpec {
  const EachNested(this.rules);
  final Map<String, List<RuleSpec>> rules;
  @override
  Object today(List<String> log) => Rules.forEachNested((item) {
    log.add(_itemLine(item));
    return {
      for (final MapEntry(:key, value: list) in rules.entries)
        key: RuleParser.parseValue([for (final rule in list) rule.today(log)]),
    };
  });
  @override
  Object before(List<String> log) => frozen.Rules.forEachNested((item) {
    log.add(_itemLine(item));
    return {
      for (final MapEntry(:key, value: list) in rules.entries)
        key: frozen.RuleParser.parseValue([
          for (final rule in list) rule.before(log),
        ]),
    };
  });
  @override
  String toString() => 'EachNested($rules)';
}

/// A `forEach` whose callback returns itself: the validator refuses it.
final class EachAgain extends RuleSpec {
  const EachAgain();
  @override
  Object today(List<String> log) {
    late final Rule self;
    return self = Rules.forEach((item) => [self]);
  }

  @override
  Object before(List<String> log) {
    late final frozen.Rule self;
    return self = frozen.Rules.forEach((item) => [self]);
  }

  @override
  String toString() => 'EachAgain()';
}

/// `Rules.when` and `Rules.unless`: on [constant], or with [inputKey] on
/// whether the input holds that key.
final class Conditional extends RuleSpec {
  const Conditional({
    required this.unless,
    required this.constant,
    required this.rules,
    required this.otherwise,
    this.inputKey,
  });
  final bool unless;
  final bool constant;
  final String? inputKey;
  final List<RuleSpec> rules;
  final List<RuleSpec> otherwise;

  @override
  Object today(List<String> log) {
    final key = inputKey;
    final then = RuleParser.parseValue([for (final r in rules) r.today(log)]);
    final or = RuleParser.parseValue([for (final r in otherwise) r.today(log)]);
    bool holds(Map<String, Object?> input) => input.containsKey(key);
    return switch ((unless, key == null)) {
      (false, true) => Rules.when(constant, then, otherwise: or),
      (true, true) => Rules.unless(constant, then, otherwise: or),
      (false, false) => Rules.whenInput(holds, then, otherwise: or),
      (true, false) => Rules.unlessInput(holds, then, otherwise: or),
    };
  }

  @override
  Object before(List<String> log) {
    final key = inputKey;
    final then = frozen.RuleParser.parseValue([
      for (final r in rules) r.before(log),
    ]);
    final or = frozen.RuleParser.parseValue([
      for (final r in otherwise) r.before(log),
    ]);
    bool holds(Map<String, Object?> input) => input.containsKey(key);
    return switch ((unless, key == null)) {
      (false, true) => frozen.Rules.when(constant, then, otherwise: or),
      (true, true) => frozen.Rules.unless(constant, then, otherwise: or),
      (false, false) => frozen.Rules.whenInput(holds, then, otherwise: or),
      (true, false) => frozen.Rules.unlessInput(holds, then, otherwise: or),
    };
  }

  @override
  String toString() =>
      'Conditional(unless: $unless, constant: $constant, inputKey: $inputKey, '
      'rules: $rules, otherwise: $otherwise)';
}

// ---------------------------------------------------------------------------
// A case and its outcome
// ---------------------------------------------------------------------------

/// One validation both validators run.
final class DiffCase {
  DiffCase({
    required this.kind,
    required this.data,
    required this.rules,
    this.messages = const <String, String>{},
    this.attributes = const <String, String>{},
    this.stopOnFirstFailure = false,
    this.features = const <String>{},
    this.deep = false,
  });

  /// Where the case comes from: `fuzz`, `seed` or the name of a rule of
  /// the catalogue.
  final String kind;
  final Map<String, Object?> data;
  final Map<String, List<RuleSpec>> rules;
  final Map<String, String> messages;
  final Map<String, String> attributes;
  final bool stopOnFirstFailure;

  /// What the generator put into the case, for the count of what the
  /// cases reached.
  final Set<String> features;

  /// Whether the comparison goes past the first round: `ValidatedData.get`
  /// and `has`, a second round through `validate()`, an `after` hook that
  /// adds errors, and a probe at the end of every rule list. A deep case
  /// costs a few plain ones, so the generator makes one in four of them.
  final bool deep;

  /// This case on [data] instead.
  DiffCase withData(Map<String, Object?> data) => DiffCase(
    kind: kind,
    data: data,
    rules: rules,
    messages: messages,
    attributes: attributes,
    stopOnFirstFailure: stopOnFirstFailure,
    features: features,
    deep: deep,
  );

  /// This case compared [deep], with a full [Probe] at the end of every
  /// rule list, the lists that `forEach`, `forEachNested`, `when` and
  /// `unless` give included: what every attribute is shown is written
  /// down.
  DiffCase probedEverywhere({required bool implicit}) {
    List<RuleSpec> probed(List<RuleSpec> specs) => [
      for (final spec in specs)
        switch (spec) {
          Each(:final rules) => Each(probed(rules)),
          EachNested(:final rules) => EachNested({
            for (final MapEntry(:key, :value) in rules.entries)
              key: probed(value),
          }),
          Conditional() => Conditional(
            unless: spec.unless,
            constant: spec.constant,
            inputKey: spec.inputKey,
            rules: probed(spec.rules),
            otherwise: probed(spec.otherwise),
          ),
          _ => spec,
        },
      Probe(
        paths: const [],
        keys: const ['id', 'a'],
        implicit: implicit,
        full: true,
      ),
    ];
    return DiffCase(
      kind: kind,
      data: data,
      rules: {
        for (final MapEntry(:key, :value) in rules.entries) key: probed(value),
      },
      messages: messages,
      attributes: attributes,
      stopOnFirstFailure: stopOnFirstFailure,
      features: {...features, 'deep, a probe in every rule list'},
      deep: true,
    );
  }

  @override
  String toString() =>
      'kind: $kind\n'
      'data: ${describe(data, types: true)}\n'
      'rules: ${{for (final e in rules.entries) '"${e.key}"': e.value}}\n'
      'messages: $messages\n'
      'attributes: $attributes\n'
      'stopOnFirstFailure: $stopOnFirstFailure';
}

/// What one validator did with a [DiffCase]: `validated()` before any
/// run, then a first round (`run()`) with its errors, `failed()` and
/// `validated()`. A [DiffCase.deep] case goes on: what `ValidatedData.get`
/// and `has` answer, and a second round on the same validator
/// (`validate()`, which runs again and throws a `ValidationException` on
/// failure); an `after` hook writes down the errors it is shown and adds
/// two with `addError` when there are any.
final class Outcome {
  /// The exception of building the validator, null when it was built.
  String? built;

  /// `validated()` before `run()`.
  String early = '';

  /// The exception of `run()`, null when it returned.
  String? ran;
  String errors = '';
  String failed = '';
  String validated = '';

  /// `ValidatedData.get` and `has` after the first round.
  String read = '';

  /// What `validate()` returned or threw, and the round's errors,
  /// `failed()` and `validated()`.
  String second = '';
  String log = '';

  /// Whether the first round ended with an error message.
  bool hasErrors = false;

  /// Whether `validated()` held anything after the first round.
  bool hasValidated = false;

  /// The first thing in which this outcome is not [other], with both; null
  /// when they are the same. Each is compared as [asRead] gives it.
  String? differsFrom(Outcome other, [String? Function(String?)? asRead]) {
    final fields = <(String, String?, String?)>[
      ('the exception of the constructor', built, other.built),
      ('validated() before run()', early, other.early),
      ('the exception of run()', ran, other.ran),
      ('errors', errors, other.errors),
      ('failed()', failed, other.failed),
      ('validated()', validated, other.validated),
      ('ValidatedData.get and has', read, other.read),
      ('the second round, validate()', second, other.second),
      ('what the rules and hooks were shown', log, other.log),
    ];
    for (final (name, mine, theirs) in fields) {
      if (asRead == null ? mine != theirs : asRead(mine) != asRead(theirs)) {
        return '$name\n  today:  $mine\n  frozen: $theirs';
      }
    }
    return null;
  }
}

/// `validated()` of either library: the map, and its `get` and `has`.
typedef _Validated = ({
  Map<String, Object?> map,
  Object? Function(String path) get,
  bool Function(String path) has,
});

typedef _Running = ({
  Future<void> Function() run,
  Future<Map<String, Object?>> Function() validate,
  Map<String, List<String>> Function() errors,
  Map<String, List<String>> Function() failed,
  _Validated Function() validated,
});

/// The paths `ValidatedData.get` and `has` are asked for besides the ones
/// `validated()` holds and the rule keys: wildcards, missing keys, keys
/// that look like an index, dotted ones.
const List<String> _readPaths = [
  '',
  '*',
  'missing',
  '0',
  '01',
  '-1',
  ' 1',
  '1.5',
  '.',
  'a.b',
  'a..b',
  'k.1',
  'items.0',
  'items.01',
  'items.*',
  'items.0.v',
  'items.*.id',
];

/// The dotted paths of [value], the outermost first, at most [max].
List<String> _pathsOf(Object? value, {int max = 12}) {
  final found = <String>[];
  void walk(Object? value, String? at) {
    if (found.length >= max) {
      return;
    }
    if (at != null) {
      found.add(at);
    }
    if (value is Map<Object?, Object?>) {
      for (final MapEntry(:key, value: held) in value.entries) {
        walk(held, at == null ? '$key' : '$at.$key');
      }
    } else if (value is List<Object?>) {
      for (var i = 0; i < value.length; i++) {
        walk(value[i], at == null ? '$i' : '$at.$i');
      }
    }
  }

  walk(value, null);
  return found;
}

/// What the `after` hook of either validator does: writes down the
/// errors and `failed()` it is shown and, when there are errors, adds one
/// to the first attribute and one of its own.
void _afterHook(
  List<String> log,
  Map<String, List<String>> errors,
  Map<String, List<String>> failed,
  void Function(String attribute, String message) addError,
) {
  log.add('after ${describe(errors)} ${describe(failed)}');
  if (errors.isNotEmpty) {
    addError(errors.keys.first, 'After :attribute.');
    addError('after', 'Added by a hook.');
  }
}

String _attempt(Object? Function() body) {
  try {
    return describe(body());
  } on Object catch (error) {
    return 'throws ${_thrown(error)}';
  }
}

Future<Outcome> _observe(
  List<String> log,
  DiffCase c,
  _Running Function() build,
) async {
  final outcome = Outcome();
  final _Running running;
  try {
    running = build();
  } on Object catch (error) {
    outcome.built = _thrown(error);
    return outcome;
  }
  outcome.early = _attempt(() => running.validated().map);
  try {
    await running.run();
  } on Object catch (error) {
    outcome.ran = _thrown(error);
  }
  final errors = running.errors();
  outcome
    ..hasErrors = errors.isNotEmpty
    ..errors = describe(errors)
    ..failed = describe(running.failed());
  try {
    final validated = running.validated();
    outcome
      ..hasValidated = validated.map.isNotEmpty
      ..validated = describe(validated.map, types: true);
    if (c.deep) {
      outcome.read = [
        for (final path in {
          ..._pathsOf(validated.map),
          ...c.rules.keys,
          ..._readPaths,
        })
          // One with an escaped dot is read as a rule key is, which the
          // frozen copy does not know (`escaped_dot_test.dart`).
          if (!path.contains(r'\.'))
            '$path: ${_attempt(() => validated.get(path))} '
                '${_attempt(() => validated.has(path))}',
      ].join('; ');
    }
  } on Object catch (error) {
    outcome.validated = 'throws ${_thrown(error)}';
  }
  if (!c.deep) {
    outcome.log = log.join('\n');
    return outcome;
  }
  String returned;
  try {
    returned = describe(await running.validate(), types: true);
  } on ValidationException catch (error) {
    returned =
        'ValidationException ${error.status} ${error.message} '
        '${describe(error.errors)}';
  } on Object catch (error) {
    returned = 'throws ${_thrown(error)}';
  }
  outcome
    ..second =
        '$returned | ${describe(running.errors())} | '
        '${describe(running.failed())} | '
        '${_attempt(() => running.validated().map)}'
    ..log = log.join('\n');
  return outcome;
}

/// The two validators, side by side.
final class Differential {
  /// With [container] for the rules that need one: it gets the stand-ins
  /// the frozen rules ask for by their own types.
  Differential(this.container) {
    container
      ..instance<frozen.CurrentPasswordVerifier>(const _FrozenVerifier())
      ..instance<frozen.AbilityChecker>(const _FrozenChecker());
  }

  final Container container;

  /// What the validator of `package:daravel` does with [c].
  Future<Outcome> today(DiffCase c) {
    final log = <String>[];
    return _observe(log, c, () {
      // `named` and not `validated`, which throws after a failure; the frozen
      // copy gives there what the rules name.
      final validator = Validator(
        c.data,
        {
          for (final MapEntry(:key, value: specs) in c.rules.entries)
            key: [for (final spec in specs) spec.today(log)],
        },
        messages: c.messages,
        attributes: c.attributes,
        container: container,
        stopOnFirstFailure: c.stopOnFirstFailure,
      );
      if (c.deep) {
        validator.after(
          (v) => _afterHook(log, v.errors, v.failed(), v.addError),
        );
      }
      return (
        run: validator.run,
        validate: () async => (await validator.validate()).toMap(),
        errors: () => validator.errors,
        failed: validator.failed,
        validated: () {
          final data = validator.named();
          return (map: data.toMap(), get: data.get, has: data.has);
        },
      );
    });
  }

  /// What the frozen validator does with [c].
  Future<Outcome> before(DiffCase c) {
    final log = <String>[];
    return _observe(log, c, () {
      final validator = frozen.Validator(
        c.data,
        {
          for (final MapEntry(:key, value: specs) in c.rules.entries)
            key: [for (final spec in specs) spec.before(log)],
        },
        messages: c.messages,
        attributes: c.attributes,
        container: container,
        stopOnFirstFailure: c.stopOnFirstFailure,
      );
      if (c.deep) {
        validator.after(
          (v) => _afterHook(log, v.errors, v.failed(), v.addError),
        );
      }
      return (
        run: validator.run,
        validate: () async => (await validator.validate()).toMap(),
        errors: () => validator.errors,
        failed: validator.failed,
        validated: () {
          final data = validator.validated();
          return (map: data.toMap(), get: data.get, has: data.has);
        },
      );
    });
  }

  /// Runs [c] on both; where they differ, null when they do not.
  ///
  /// The keys of the data that the frozen copy reads otherwise than the
  /// validator since #832 are renamed first ([plainKeys]): it is no
  /// reference for them (`wildcard_dotted_keys_test.dart` tests those
  /// keys). Every other key, one with a dot or an asterisk included, is
  /// compared as it is. [stats] counts [c] as it was generated.
  Future<String?> compare(DiffCase c, [DiffStats? stats]) async {
    final (:data, :renamed, :kept) = plainKeys(c.data, c.rules);
    final plain = c.withData(data);
    var now = await today(plain);
    var then = await before(plain);
    if ('${then.early} ${then.validated}'.contains(_cannotModify) &&
        !'${now.early} ${now.validated}'.contains(_cannotModify)) {
      // The frozen copy writes into the input when it puts what a rule below
      // names into a parent it took whole. On an input that cannot be
      // written to it is no reference, so both get one that can.
      final writable = plain.withData(_writable(data)! as Map<String, Object?>);
      now = await today(writable);
      then = await before(writable);
    }
    stats?.count(c, then, renamed: renamed, kept: kept);
    final difference = now.differsFrom(then);
    if (difference != null && _leavesOutElements(plain)) {
      stats?.elementsLeftOut++;
      return null;
    }
    if (difference != null && _keysMeet(plain)) {
      stats?.keysMeeting++;
      return null;
    }
    if (difference != null && _escapesDot(plain, now)) {
      stats?.dotsEscaped++;
      return null;
    }
    if (difference != null &&
        '${plain.rules}'.contains('distinct') &&
        (_holdsEmptyKey(plain.data) ||
            _partialAsterisk.hasMatch('${plain.rules}'))) {
      stats?.distinctOverEmptyKeys++;
      return null;
    }
    if (difference != null && now.differsFrom(then, _sizeAside) == null) {
      stats?.sizesOfBooleans++;
      return null;
    }
    return difference;
  }

  /// Whether a key somewhere in [value] is empty. `distinct` compares the
  /// values below one too, which the frozen copy does not.
  static bool _holdsEmptyKey(Object? value) => switch (value) {
    final Map<Object?, Object?> map =>
      map.containsKey('') || map.values.any(_holdsEmptyKey),
    final List<Object?> list => list.any(_holdsEmptyKey),
    _ => false,
  };

  /// A `*` that is a part of a key (`a*`): in `distinct` it stands for no
  /// character too, which the frozen copy does not know either.
  static final RegExp _partialAsterisk = RegExp(r'[\w\\]\*|\*[\w\\]|\*\*');

  /// Whether an exclude rule of [c] can leave out an element of a list. The
  /// frozen copy leaves it in place, so it is no reference for what follows
  /// (`excluded_elements_test.dart` has the rules for it).
  static bool _leavesOutElements(DiffCase c) {
    for (final MapEntry(:key, value: specs) in c.rules.entries) {
      final written = '$specs';
      if (!written.contains('exclude')) {
        continue;
      }
      if (written.contains('Each')) {
        return true;
      }
      for (final path in PathPattern.parse(key).expand(c.data)) {
        Object? held = c.data;
        for (final segment in path.segments) {
          if (held is List) {
            return true;
          }
          held = held is Map ? held[segment.key] : null;
        }
      }
    }
    return false;
  }

  /// Whether several keys of [c] reach one attribute. The frozen copy runs
  /// their rules apart, so it is no reference for what they do together
  /// (`rules_of_one_attribute_test.dart` has the rules for it).
  static bool _keysMeet(DiffCase c) {
    final seen = <String>{};
    bool meets(PathPattern pattern, List<Object?> specs) {
      Iterable<MapEntry<String, List<Object?>>> below(Object? spec) =>
          switch (spec) {
            EachNested(:final rules) => rules.entries,
            Each(:final rules) => rules.expand(below),
            Conditional(:final rules, :final otherwise) => [
              ...rules,
              ...otherwise,
            ].expand(below),
            _ => const [],
          };
      final nested = [for (final spec in specs) ...below(spec)];
      for (final path in pattern.expand(c.data)) {
        // A key given by two forEach of one attribute is one key.
        if (!seen.add(path.dotted) ||
            nested.any(
              (e) => meets(PathPattern.exact(path).append(e.key), e.value),
            )) {
          return true;
        }
      }
      return false;
    }

    return c.rules.entries.any((e) => meets(PathPattern.parse(e.key), e.value));
  }

  /// Whether a rule key or a field a rule names in [c] holds an escaped dot,
  /// whose backslash the frozen copy takes for one of the key
  /// (`escaped_dot_test.dart` has the rules for it), or a probe looked for
  /// the name of an attribute that reads like one: a key of the input ends
  /// with a backslash or holds `\.`.
  static bool _escapesDot(DiffCase c, Outcome outcome) =>
      '${c.rules}${outcome.log}'.contains(r'\.');

  /// [text] without the size that `gt`, `gte`, `lt` and `lte` name of a
  /// boolean: 1 or 0, where the frozen copy says "null".
  static String? _sizeAside(String? text) => text?.replaceAllMapped(
    _sizeOfBoolean,
    (match) => '${match[1]} (a boolean)',
  );

  static final RegExp _sizeOfBoolean = RegExp(
    r'(than|than or equal to|have) (?:null|[01])(?= characters| items|\.)',
  );

  static const String _cannotModify = 'Unsupported operation: Cannot modify';

  static Object? _writable(Object? value) => switch (value) {
    final List<Object?> list => <Object?>[
      for (final item in list) _writable(item),
    ],
    final Map<String, Object?> map => <String, Object?>{
      for (final MapEntry(:key, :value) in map.entries) key: _writable(value),
    },
    _ => value,
  };

  /// The parts of the path API that are called without a validator, on
  /// [data]: `ValidationContext.dig` and `exists` and
  /// `Validator.expandPattern` for [path], and a `ValidationContext` built
  /// by its public constructor for [attribute] of [pattern], which [probe]
  /// reads. Where the two libraries differ, null when they do not or only by
  /// an escaped dot ([_escapesDot]), which `dig` and `exists` do not know.
  String? compareDirect({
    required Map<String, Object?> data,
    required String path,
    required String attribute,
    required String pattern,
    required Map<String, String> attributes,
    required Probe probe,
    DiffStats? stats,
  }) {
    String attempt(Object? Function() body) {
      try {
        return describe(body());
      } on Object catch (error) {
        return 'throws ${_thrown(error)}';
      }
    }

    final now = <String>[
      attempt(() => ValidationContext.dig(data, path)),
      attempt(() => ValidationContext.exists(data, path)),
      attempt(() => Validator.expandPattern(data, path)),
    ];
    final then = <String>[
      attempt(() => frozen.ValidationContext.dig(data, path)),
      attempt(() => frozen.ValidationContext.exists(data, path)),
      attempt(() => frozen.Validator.expandPattern(data, path)),
    ];
    now.add(
      attempt(() {
        probe.observe(
          _Today(
            ValidationContext(
              attribute: attribute,
              pattern: pattern,
              value: ValidationContext.dig(data, attribute),
              present: ValidationContext.exists(data, attribute),
              data: data,
              attributeNames: attributes,
            ),
          ),
          now,
        );
        return null;
      }),
    );
    then.add(
      attempt(() {
        probe.observe(
          _Frozen(
            frozen.ValidationContext(
              attribute: attribute,
              pattern: pattern,
              value: frozen.ValidationContext.dig(data, attribute),
              present: frozen.ValidationContext.exists(data, attribute),
              data: data,
              attributeNames: attributes,
            ),
          ),
          then,
        );
        return null;
      }),
    );
    for (var i = 0; i < now.length || i < then.length; i++) {
      final mine = i < now.length ? now[i] : '(nothing)';
      final theirs = i < then.length ? then[i] : '(nothing)';
      if (mine != theirs) {
        if (i > 1 && '$path $pattern $probe'.contains(r'\.')) {
          stats?.dotsEscaped++;
          return null;
        }
        return 'the path API, answer $i\n  today:  $mine\n  frozen: $theirs';
      }
    }
    return null;
  }
}

final class _FrozenVerifier implements frozen.CurrentPasswordVerifier {
  const _FrozenVerifier();
  @override
  Future<bool> verify(String password, {String? guard}) async =>
      password == 'secret';
}

final class _FrozenChecker implements frozen.AbilityChecker {
  const _FrozenChecker();
  @override
  Future<bool> allows(String ability, List<Object?> arguments) async => true;
}

/// What the cases reached, counted on the frozen validator's outcome.
final class DiffStats {
  int cases = 0;
  int direct = 0;
  int notBuilt = 0;
  int threw = 0;
  int withErrors = 0;
  int clean = 0;
  int validatedSomething = 0;
  int shown = 0;

  /// Cases by where they come from (`fuzz`, `seed`, a rule's name).
  final Map<String, int> byKind = {};

  /// Cases of a rule of the catalogue that ended with an error message.
  final Map<String, int> failedByKind = {};

  /// Cases by what the generator put into them.
  final Map<String, int> byFeature = {};

  /// The same, of the cases that ended with an error message.
  final Map<String, int> failedByFeature = {};

  /// The exceptions thrown, by their type.
  final Map<String, int> exceptions = {};

  /// Cases that differ where an exclude rule can leave out an element of a
  /// list, for which the frozen copy is no reference.
  int elementsLeftOut = 0;

  /// Cases that differ where several keys reach one attribute.
  int keysMeeting = 0;

  /// Cases that differ where a rule holds an escaped dot.
  int dotsEscaped = 0;

  /// Cases that differ where `distinct` meets an empty key, or a `*` of it
  /// can stand for nothing.
  int distinctOverEmptyKeys = 0;

  /// Cases that differ only in the size of a boolean that a field is
  /// compared with.
  int sizesOfBooleans = 0;

  /// Keys holding a dot or an asterisk that both copies were given as
  /// they are, and those renamed first ([plainKeys]).
  int keptKeys = 0;
  int renamedKeys = 0;

  void count(DiffCase c, Outcome outcome, {int renamed = 0, int kept = 0}) {
    cases++;
    renamedKeys += renamed;
    keptKeys += kept;
    byKind[c.kind] = (byKind[c.kind] ?? 0) + 1;
    for (final feature in c.features) {
      byFeature[feature] = (byFeature[feature] ?? 0) + 1;
    }
    void thrown(String exception) {
      final type = exception.split(':').first;
      exceptions[type] = (exceptions[type] ?? 0) + 1;
    }

    if (outcome.built != null) {
      notBuilt++;
      thrown(outcome.built!);
      return;
    }
    if (outcome.ran != null) {
      threw++;
      thrown(outcome.ran!);
    } else if (outcome.hasErrors) {
      withErrors++;
      failedByKind[c.kind] = (failedByKind[c.kind] ?? 0) + 1;
      for (final feature in c.features) {
        failedByFeature[feature] = (failedByFeature[feature] ?? 0) + 1;
      }
    } else {
      clean++;
    }
    if (outcome.hasValidated) {
      validatedSomething++;
    }
    // A line of a rule or a forEach callback, not of the after hook.
    if (outcome.log
        .split('\n')
        .any((line) => line.isNotEmpty && !line.startsWith('after '))) {
      shown++;
    }
  }

  String summary() {
    final features = byFeature.keys.toList()..sort();
    return 'Differential of the validator against its frozen copy\n'
        '  validations compared: $cases '
        '($withErrors with errors, $clean without, $threw threw in run(), '
        '$notBuilt threw in the constructor); validated() held something in '
        '$validatedSomething, a rule or a forEach callback wrote down what it '
        'was shown in $shown\n'
        '  differ where an exclude rule can leave out an element: '
        '$elementsLeftOut, where several keys reach one attribute: '
        '$keysMeeting, where a rule holds an escaped dot: $dotsEscaped, '
        'where a * of distinct stands for nothing: $distinctOverEmptyKeys, '
        'only in the size of a boolean compared with: $sizesOfBooleans\n'
        '  exceptions, the same from both: $exceptions\n'
        '  path API calls compared without a validator: $direct sets\n'
        '  data keys with a dot or an asterisk: $keptKeys compared as they '
        'are, $renamedKeys renamed first\n'
        '  by origin: fuzz ${byKind['fuzz'] ?? 0}, seed ${byKind['seed'] ?? 0}, '
        'catalogue ${cases - (byKind['fuzz'] ?? 0) - (byKind['seed'] ?? 0)}\n'
        '  cases (and of them with errors) by what they hold:\n'
        '${[for (final f in features) '    $f: ${byFeature[f]} '
              '(${failedByFeature[f] ?? 0})'].join('\n')}';
  }
}

// ---------------------------------------------------------------------------
// The frozen twins of the catalogue's rule objects
// ---------------------------------------------------------------------------

enum _Status { draft, published }

/// The rules of `rule_catalog.dart` that are objects, not strings, built
/// again from the frozen library: by the name of the catalogue entry, one
/// for each entry of its rule list.
Map<String, List<Object>> frozenCatalogTwins() => {
  'password': [
    frozen.Rules.password(
      letters: true,
      mixedCase: true,
      numbers: true,
      symbols: true,
    ),
  ],
  'can': [frozen.Rules.can('update')],
  'enum': [frozen.Rules.enum_(_Status.values)],
  'custom': [
    frozen.Rules.custom(
      (frozen.ValidationContext c) => c.value is String ? null : 'text',
    ),
  ],
  'when': [
    frozen.Rules.when(true, [frozen.Rules.string()]),
    frozen.Rules.whenInput((input) => input.containsKey('items'), [
      frozen.Rules.max(20),
    ]),
  ],
  'unless': [
    frozen.Rules.unless(false, [frozen.Rules.string()]),
    frozen.Rules.unlessInput((input) => input.isEmpty, [frozen.Rules.max(20)]),
  ],
  'for_each': [
    frozen.Rules.forEach((item) => [frozen.Rules.map()]),
    frozen.Rules.forEachNested(
      (item) => {
        'a': [frozen.Rules.string()],
      },
    ),
  ],
  'any_of': [
    frozen.Rules.anyOf([
      [frozen.Rules.integer()],
      [frozen.Rules.map()],
    ]),
    frozen.Rules.anyOfKeyed([
      {
        'a': [frozen.Rules.integer()],
      },
      {
        'a': [frozen.Rules.string()],
      },
    ]),
  ],
};

/// The rule list of the catalogue entry [name] as [RuleSpec]s: a string as
/// it is, a rule object with its twin of [twins]. Null when an object has
/// no twin, or one that is not the same rule.
List<RuleSpec>? catalogSpecs(
  String name,
  RuleCase entry,
  Map<String, List<Object>> twins,
) {
  final rules = entry.rules;
  final specs = <RuleSpec>[];
  for (var i = 0; i < rules.length; i++) {
    final rule = rules[i];
    if (rule is String) {
      specs.add(Dsl(rule));
      continue;
    }
    final twin = twins[name]?.elementAtOrNull(i);
    if (rule is! Rule ||
        twin is! frozen.Rule ||
        twin.name != rule.name ||
        _className(twin) != _className(rule)) {
      return null;
    }
    specs.add(Twin('$name#$i', rule, twin));
  }
  return specs;
}

String _className(Object rule) => '${rule.runtimeType}'.split('<').first;

// ---------------------------------------------------------------------------
// The generator
// ---------------------------------------------------------------------------

const List<String> _plainKeys = [
  'a',
  'b',
  'c',
  'v',
  'id',
  'items',
  'meta',
  'x',
  'flag',
  'name',
  'list',
  'k',
];
const List<String> _indexKeys = ['0', '1', '2', '3', '10'];
const List<String> _oddIndexKeys = [
  '01',
  '-1',
  '+1',
  '1.5',
  ' 1',
  '1 ',
  '-0',
  '00',
  '0x1',
  '1e1',
];
const List<String> _dotKeys = [
  'a.b',
  'a.b.c',
  'k.1',
  '.',
  '..',
  'a.',
  '.a',
  'v.x',
  'items.0',
  '0.1',
  'a..b',
  'b.v',
];
const List<String> _starKeys = [
  '*',
  'a*',
  '*a',
  'x*y',
  '**',
  '*.*',
  'a.*',
  '*.v',
  'a.*.b',
];
// Keys that hold an asterisk and are not one: `confirmed` on them reads a
// key in which the asterisk is replaced.
const List<String> _starredKeys = ['a*', '*a', 'x*y', '**', 'k*1', '0*'];
const List<String> _emptyKeys = ['', ' '];
const List<String> _slashKeys = [
  r'\',
  r'a\.b',
  r'a\',
  r'\.',
  r'\*',
  r'a\\.b',
  r'a\*',
  r'k\.1',
];
const List<String> _confirmKeys = [
  'v_confirmation',
  'a_confirmation',
  'b_confirmation',
  'x_confirmation',
  'a.b_confirmation',
  '*_confirmation',
];
const List<String> _nameKeys = ['a_b', 'first_name', 'A', 'Aa'];
const List<String> _siblingKeys = ['b', 'c', 'v', 'id', 'a', 'flag', 'x'];

const List<Object?> _leaves = [
  null,
  null,
  '',
  ' ',
  'x',
  'x',
  'y',
  'abc',
  'true',
  'false',
  'yes',
  'no',
  'on',
  'off',
  '0',
  '1',
  '1',
  '01',
  '1.0',
  '5',
  '10',
  'null',
  'a@b.co',
  '2026-01-01',
  '2026-02-01',
  'k.1',
  0,
  1,
  1,
  2,
  5,
  10,
  1.0,
  1.5,
  -1,
  true,
  false,
];

const List<String> _ruleValues = [
  'x',
  'y',
  '1',
  '0',
  'true',
  'false',
  'null',
  'abc',
  '5',
  'yes',
  'k.1',
  '1.0',
];

const List<String> _plainRules = [
  'required',
  'required',
  'present',
  'filled',
  'prohibited',
  'missing',
  'string',
  'integer',
  'numeric',
  'boolean',
  'boolean:strict',
  'array',
  'list',
  'map',
  'min:1',
  'max:3',
  'size:1',
  'between:1,5',
  'in:x,y,1',
  'not_in:x',
  'accepted',
  'declined',
  'array:a,b,0',
  'required_array_keys:a',
  'required_array_keys:0,1',
  'required_array_keys:01,a.b',
  'in_array_keys:a,0',
  'array_keys:a,b,v,0,1',
  'email',
  'date',
  'alpha',
  'digits:1',
  'starts_with:x,a',
  'contains:x',
  // Refused when the validator is built: a value is missing.
  'required_if:a',
];

const List<String> _suffixes = [
  '*',
  '*',
  'v',
  'id',
  'missing',
  '',
  'b',
  '0',
  '01',
  '*.v',
  '*.*',
  'a.b',
  r'a\.b',
];

const List<String> _nestedKeys = [
  'v',
  'id',
  'a',
  'b',
  '*',
  '*.v',
  'a.b',
  '',
  '0',
  'meta.*',
  'x*y',
];

const List<String> _messageTexts = [
  'Custom :attribute message.',
  'M :other / :value / :values / :date.',
  'plain',
  ':attribute :ATTRIBUTE :Attribute',
];

const List<String> _attributeNames = [
  'Shown Name',
  'name_one',
  '',
  '0',
  'the item',
];

/// Makes the cases, the same ones for the same seed.
///
/// What it is after: paths. The keys of the input hold dots, asterisks,
/// backslashes, nothing at all, and text that looks like an index (`0`,
/// `01`, `-1`, `1.5`, ` 1`); lists and maps are mixed and nested up to six
/// deep, with null and missing leaves. The rule keys are written from the
/// paths the input has, with wildcards at any position, dots at the start,
/// the end and doubled, `\.`, and asterisks escaped or not. The rules are
/// mostly the ones that name another field, which is written the same way.
final class CaseGenerator {
  CaseGenerator(int seed, {required this.catalog, required this.twins})
    : _r = Random(seed),
      _names = catalog.keys.toList();

  final Random _r;

  /// `rule_catalog.dart`: every rule of the registry.
  final Map<String, RuleCase> catalog;
  final Map<String, List<Object>> twins;
  final List<String> _names;
  final List<SeedCase> _seeds = inputPathSeedCases();

  Set<String> _features = {};

  bool _chance(int percent) => _r.nextInt(100) < percent;
  T _pick<T>(List<T> from) => from[_r.nextInt(from.length)];

  /// The next case.
  DiffCase next() {
    _features = {};
    final roll = _r.nextInt(100);
    final made = roll < 60
        ? _fuzz()
        : roll < 64
        ? _confirming()
        : roll < 90
        ? _ofCatalog()
        : _ofSeed();
    // One case in four is compared deep.
    return _chance(25) ? made.probedEverywhere(implicit: _chance(50)) : made;
  }

  /// Whether the next thing to compare is the path API on its own
  /// ([direct]) and not a validation ([next]).
  bool get nextIsDirect => _chance(8);

  /// What `Differential.compareDirect` is called with: an input, a path,
  /// and an attribute with its rule key for a `ValidationContext` built by
  /// hand, which need not belong together.
  ({
    Map<String, Object?> data,
    String path,
    String attribute,
    String pattern,
    Map<String, String> attributes,
    Probe probe,
  })
  direct() {
    _features = {};
    final data = this.data();
    final found = paths(data);
    final pattern = this.pattern(found);
    final attribute = _chance(75)
        ? _concrete(data, pattern)
        : this.pattern(found);
    return (
      data: data,
      path: _chance(50) ? this.pattern(found) : other(pattern, found),
      attribute: attribute,
      pattern: _chance(85) ? pattern : this.pattern(found),
      attributes: _chance(40)
          ? {
              pattern: _pick(_attributeNames),
              attribute: _pick(_attributeNames),
              other(pattern, found): _pick(_attributeNames),
            }
          : const {},
      probe: _probe(pattern, found),
    );
  }

  /// A key of the input.
  String key() {
    final roll = _r.nextInt(100);
    if (roll < 50) {
      return _pick(_plainKeys);
    }
    if (roll < 62) {
      return _pick(_indexKeys);
    }
    if (roll < 68) {
      _features.add('data key like an index (01, -1, 1.5)');
      return _pick(_oddIndexKeys);
    }
    if (roll < 78) {
      _features.add('data key with a dot');
      return _pick(_dotKeys);
    }
    if (roll < 86) {
      _features.add('data key with an asterisk');
      return _pick(_starKeys);
    }
    if (roll < 90) {
      _features.add('data key empty or blank');
      return _pick(_emptyKeys);
    }
    if (roll < 95) {
      _features.add('data key with a backslash');
      return _pick(_slashKeys);
    }
    if (roll < 98) {
      return _pick(_confirmKeys);
    }
    return _pick(_nameKeys);
  }

  Object? _leaf() {
    final roll = _r.nextInt(100);
    return roll < 6
        ? <Object?>[]
        : roll < 10
        ? <String, Object?>{}
        : _pick(_leaves);
  }

  Object? _value(int depth, {bool nest = false}) {
    if (depth <= 0) {
      return _leaf();
    }
    final roll = _r.nextInt(100);
    if (!nest && roll < 40) {
      return _leaf();
    }
    if (roll < 64) {
      return _map(depth - 1, nest: nest);
    }
    if (roll < 80) {
      return _list(depth - 1, nest: nest);
    }
    if (roll < 95) {
      return _records(depth - 1);
    }
    return _exotic();
  }

  Map<String, Object?> _map(int depth, {bool nest = false, int least = 0}) {
    final map = <String, Object?>{};
    for (var n = least + _r.nextInt(4); n > 0; n--) {
      map[key()] = _value(depth, nest: nest && n == 1);
    }
    if (_chance(35)) {
      _twin(map, depth);
    }
    return map;
  }

  // Beside a key of [map] that holds a dot, what its dotted form also
  // reads as: beside `a.b`, an `a` that holds `b`; or, when `a.b` holds
  // `c`, an `a` that holds `b.c`, two places that one wildcard pattern
  // renders alike.
  void _twin(Map<String, Object?> map, int depth) {
    final dotted = [
      for (final key in map.keys)
        if (key.contains('.')) key,
    ];
    if (dotted.isEmpty) {
      return;
    }
    final key = _pick(dotted);
    final dot = key.indexOf('.');
    final head = key.substring(0, dot);
    final tail = key.substring(dot + 1);
    final held = map[key];
    final beside = map[head];
    final twin = <String, Object?>{
      if (beside is Map<String, Object?>) ...beside,
    };
    if (held is Map<Object?, Object?> && held.isNotEmpty && _chance(50)) {
      for (final child in held.keys) {
        twin['$tail.$child'] = _chance(50) ? held[child] : _leaf();
      }
      _features.add('two places with one dotted form');
    } else {
      twin[tail] = _chance(50) ? held : _value(depth);
      _features.add('data key with a dot beside the path it reads as');
    }
    map[head] = twin;
  }

  List<Object?> _list(int depth, {bool nest = false}) {
    if (!nest && _chance(8)) {
      // Long enough for an index of two digits.
      _features.add('list of more than ten');
      return [for (var n = 11 + _r.nextInt(3); n > 0; n--) _leaf()];
    }
    return [
      for (var n = _r.nextInt(4) + (nest ? 1 : 0); n > 0; n--)
        _value(depth, nest: nest && n == 1),
    ];
  }

  // Items with the same fields, in a list or a map: what `items.*.field`
  // is written for.
  Object _records(int depth) {
    final fields = <String>{
      for (var n = 1 + _r.nextInt(3); n > 0; n--)
        _chance(75) ? _pick(_siblingKeys) : key(),
    };
    Map<String, Object?> item() => {
      for (final field in fields)
        if (!_chance(12)) field: _chance(85) ? _leaf() : _value(depth),
    };
    final count = _chance(5) ? 11 + _r.nextInt(2) : _r.nextInt(5);
    if (count > 10) {
      _features.add('list of more than ten');
    }
    if (_chance(68)) {
      return <Object?>[for (var i = 0; i < count; i++) item()];
    }
    return <String, Object?>{for (var i = 0; i < count; i++) key(): item()};
  }

  // Lists and maps of other types than a decoded request holds.
  Object _exotic() {
    _features.add('typed or int-keyed container');
    return switch (_r.nextInt(10)) {
      0 => <Object?, Object?>{
        1: 'x',
        'a': 'y',
        2: <Object?>['z'],
      },
      1 => <String, String>{'a': 'x', 'b': 'y', 'v': 'x'},
      2 => <int>[1, 2, 3, 1],
      3 => <String>['a', 'b', 'a'],
      4 => <String, int>{'a': 1, '0': 2, 'v': 1},
      5 => List<Object?>.unmodifiable(<Object?>['x', 1, null]),
      6 => Map<String, Object?>.unmodifiable(<String, Object?>{
        'a': 'x',
        'v': null,
      }),
      7 => <Map<String, Object?>>[
        {'v': 1, 'b': 'x'},
        {'v': 2, 'b': 'y'},
      ],
      8 => <String, List<int>>{
        'a': [1, 2],
        'v': [1],
      },
      _ => <Object?, Object?>{
        0: {'v': 'x'},
        1: {'v': 'y'},
      },
    };
  }

  /// An input: one to six levels deep.
  Map<String, Object?> data() {
    final depth = _r.nextInt(6);
    final chain = _chance(25);
    if (chain && depth >= 4) {
      _features.add('nested five or six deep');
    }
    final map = _map(depth, nest: chain, least: 1);
    if (_chance(35)) {
      map['items'] = _records(depth);
    }
    return map;
  }

  /// The paths [data] has, each as its keys: maps and lists, at any depth.
  List<List<String>> paths(Object? data) {
    final found = <List<String>>[];
    void walk(Object? value, List<String> at) {
      if (found.length >= 80) {
        return;
      }
      if (at.isNotEmpty) {
        found.add(at);
      }
      if (value is Map<Object?, Object?>) {
        for (final MapEntry(:key, value: held) in value.entries) {
          walk(held, [...at, '$key']);
        }
      } else if (value is List<Object?>) {
        for (var i = 0; i < value.length; i++) {
          walk(value[i], [...at, '$i']);
        }
      }
    }

    walk(data, const []);
    return found;
  }

  String _mutated(String part) {
    final roll = _r.nextInt(100);
    if (roll < 56) {
      return part;
    }
    if (roll < 78) {
      _features.add('rule key with a wildcard');
      return '*';
    }
    if (roll < 85) {
      if (part.contains('.') || part.contains('*')) {
        _features.add(r'rule key with \. or \*');
      }
      return part.replaceAll('.', r'\.').replaceAll('*', r'\*');
    }
    if (roll < 91) {
      return key();
    }
    if (roll < 94) {
      _features.add('rule key with an asterisk inside a part');
      return '$part*';
    }
    return part;
  }

  /// A rule key, written from one of [paths].
  String pattern(List<List<String>> paths) {
    if (paths.isEmpty || _chance(10)) {
      return [
        for (var n = 1 + _r.nextInt(4); n > 0; n--) _chance(30) ? '*' : key(),
      ].join('.');
    }
    var parts = [..._pick(paths)];
    if (parts.length > 1 && _chance(20)) {
      parts = parts.sublist(0, 1 + _r.nextInt(parts.length - 1));
    }
    parts = [for (final part in parts) _mutated(part)];
    if (_chance(25)) {
      parts.add(_pick(_suffixes));
    }
    final written = parts.join('.');
    if (_chance(4)) {
      _features.add('rule key with a leading, trailing or double dot');
      return _pick(['.$written', '$written.', written.replaceFirst('.', '..')]);
    }
    return written;
  }

  String _siblingKey() => _chance(70) ? _pick(_siblingKeys) : key();

  /// A field named by a rule of [ruleKey].
  String other(String ruleKey, List<List<String>> paths) {
    final parts = ruleKey.split('.');
    final above = parts.sublist(0, parts.length - 1);
    final roll = _r.nextInt(100);
    if (roll < 45) {
      return [...above, _siblingKey()].join('.');
    }
    if (roll < 56) {
      return ruleKey;
    }
    if (roll < 72) {
      return pattern(paths);
    }
    if (roll < 82) {
      return [
        for (final part in [...above, _siblingKey()])
          part == '*' ? _pick(['0', '1', 'a', '*', key()]) : part,
      ].join('.');
    }
    if (roll < 93) {
      final changed = [...above, _siblingKey()];
      changed[_r.nextInt(changed.length)] = _pick(['*', '**', 'x*', '*.*']);
      return changed.join('.');
    }
    return key();
  }

  String _dependent(String ruleKey, List<List<String>> paths) {
    String p() => other(ruleKey, paths);
    String v() => _pick(_ruleValues);
    final text = switch (_r.nextInt(48)) {
      0 => 'required_if:${p()},${v()}',
      1 => 'required_if:${p()},${v()},${v()}',
      2 => 'required_unless:${p()},${v()}',
      3 => 'required_with:${p()}',
      4 => 'required_with:${p()},${p()}',
      5 => 'required_with_all:${p()},${p()}',
      6 => 'required_without:${p()}',
      7 => 'required_without_all:${p()},${p()}',
      8 => 'required_if_accepted:${p()}',
      9 => 'required_if_declined:${p()}',
      10 => 'present_if:${p()},${v()}',
      11 => 'present_unless:${p()},${v()}',
      12 => 'present_with:${p()}',
      13 => 'present_with_all:${p()},${p()}',
      14 => 'missing_if:${p()},${v()}',
      15 => 'missing_unless:${p()},${v()}',
      16 => 'missing_with:${p()}',
      17 => 'missing_with_all:${p()},${p()}',
      18 => 'prohibited_if:${p()},${v()}',
      19 => 'prohibited_unless:${p()},${v()}',
      20 => 'prohibits:${p()}',
      21 => 'prohibits:${p()},${p()}',
      22 => 'prohibited_if_accepted:${p()}',
      23 => 'prohibited_if_declined:${p()}',
      24 => 'accepted_if:${p()},${v()}',
      25 => 'declined_if:${p()},${v()}',
      26 || 45 => 'exclude_if:${p()},${v()}',
      27 => 'exclude_unless:${p()},${v()}',
      28 => 'exclude_with:${p()}',
      29 => 'exclude_without:${p()}',
      30 => 'exclude',
      31 => 'same:${p()}',
      32 => 'different:${p()}',
      33 => 'different:${p()},${p()}',
      34 || 44 => 'confirmed',
      35 => 'confirmed:${p()}',
      36 => '${_pick(['gt', 'gte', 'lt', 'lte'])}:${p()}',
      37 => 'in_array:${p()}',
      38 => 'in_array:${p()}.*',
      39 ||
      43 => _pick(['distinct', 'distinct:strict', 'distinct:ignore_case']),
      40 =>
        '${_pick(['after', 'before', 'after_or_equal', 'before_or_equal', 'date_equals'])}:${p()}',
      41 => 'boolean',
      // The column is the last part of the rule key.
      46 => 'unique:$rulesTable',
      47 => 'exists:$rulesTable',
      _ => 'exclude_without:${p()},${p()}',
    };
    final name = text.split(':').first;
    _features.add(
      name.startsWith('exclude')
          ? 'rule exclude*'
          : name == 'distinct' || name == 'in_array'
          ? 'rule distinct or in_array'
          : name == 'confirmed'
          ? 'rule confirmed'
          : (name == 'unique' || name == 'exists') && !text.contains(',')
          ? 'rule unique or exists without a column'
          : 'rule that names another field',
    );
    return text;
  }

  Probe _probe(String ruleKey, List<List<String>> paths) {
    _features.add('probe of the context');
    final roll = _r.nextInt(100);
    return Probe(
      paths: [
        for (var n = 1 + _r.nextInt(3); n > 0; n--) other(ruleKey, paths),
      ],
      keys: [
        for (var n = 1 + _r.nextInt(2); n > 0; n--)
          _chance(60) ? _siblingKey() : _pick(['a.b', '*', '', 'a.*', key()]),
      ],
      implicit: _chance(60),
      failure: roll < 25
          ? 'required'
          : roll < 35
          ? 'The :attribute probe said no.'
          : null,
    );
  }

  RuleSpec _rule(String ruleKey, List<List<String>> paths, int depth) {
    final roll = _r.nextInt(100);
    if (roll < 55) {
      return Dsl(_dependent(ruleKey, paths));
    }
    if (roll < 87 || depth >= 2) {
      return Dsl(_pick(_plainRules));
    }
    if (roll < 91) {
      _features.add('forEach');
      return Each([
        for (var n = 1 + _r.nextInt(2); n > 0; n--)
          _rule(ruleKey, paths, depth + 1),
        if (_chance(30)) _probe(ruleKey, paths),
      ]);
    }
    if (roll < 96) {
      _features.add('forEach with keys');
      return EachNested({
        for (var n = 1 + _r.nextInt(2); n > 0; n--)
          (_chance(80) ? _pick(_nestedKeys) : key()): [
            for (var m = 1 + _r.nextInt(2); m > 0; m--)
              _rule(ruleKey, paths, depth + 1),
            if (_chance(30)) _probe(ruleKey, paths),
          ],
      });
    }
    if (roll < 99) {
      _features.add('when or unless');
      return Conditional(
        unless: _chance(50),
        constant: _chance(50),
        inputKey: _chance(50) ? key() : null,
        rules: [_rule(ruleKey, paths, depth + 1)],
        otherwise: [if (_chance(50)) _rule(ruleKey, paths, depth + 1)],
      );
    }
    _features.add('forEach that returns itself');
    return const EachAgain();
  }

  /// The rules of [ruleKey].
  List<RuleSpec> ruleList(String ruleKey, List<List<String>> paths) {
    if (_chance(2)) {
      _features.add('rule key with no rule');
      return [];
    }
    final specs = <RuleSpec>[
      if (_chance(12)) const Dsl('sometimes'),
      if (_chance(15)) const Dsl('nullable'),
      if (_chance(15)) const Dsl('bail'),
      for (var n = 1 + _r.nextInt(3); n > 0; n--) _rule(ruleKey, paths, 0),
    ];
    if (_chance(14)) {
      specs.insert(_r.nextInt(specs.length + 1), _probe(ruleKey, paths));
    }
    // Without a column, `unique` and `exists` read the last part of the
    // rule key: a wildcard there is the key of the attribute.
    if (ruleKey.split('.').last == '*' && _chance(20)) {
      _features.add('rule unique or exists without a column');
      specs.insert(
        _r.nextInt(specs.length + 1),
        Dsl('${_pick(['unique', 'exists'])}:$rulesTable'),
      );
    }
    return specs;
  }

  String _ruleName(List<RuleSpec> specs) {
    final names = [
      for (final spec in specs)
        if (spec is Dsl)
          spec.text.split(':').first
        else if (spec is Probe)
          'probe',
    ];
    return names.isEmpty || _chance(15)
        ? _pick(['required', 'same', 'string', 'in', 'confirmed'])
        : _pick(names);
  }

  // A concrete attribute of [ruleKey], or the key with a guess for each
  // wildcard.
  String _concrete(Map<String, Object?> data, String ruleKey) {
    final attributes = frozen.Validator.expandPattern(data, ruleKey);
    return attributes.isEmpty || _chance(10)
        ? ruleKey.replaceAll('*', _pick(['0', '1', 'a']))
        : _pick(attributes);
  }

  Map<String, String> _messages(
    Map<String, Object?> data,
    Map<String, List<RuleSpec>> rules,
  ) {
    if (rules.isEmpty) {
      return const {};
    }
    _features.add('custom messages');
    final keys = rules.keys.toList();
    final messages = <String, String>{};
    for (var n = 1 + _r.nextInt(3); n > 0; n--) {
      final ruleKey = _pick(keys);
      final name = _ruleName(rules[ruleKey]!);
      final roll = _r.nextInt(100);
      final key = roll < 35
          ? '$ruleKey.$name'
          : roll < 75
          ? '${_concrete(data, ruleKey)}.$name'
          : name;
      messages[key] = _pick(_messageTexts);
    }
    return messages;
  }

  Map<String, String> _attributes(
    Map<String, Object?> data,
    Map<String, List<RuleSpec>> rules,
    List<List<String>> paths,
  ) {
    if (rules.isEmpty) {
      return const {};
    }
    _features.add('custom attribute names');
    final keys = rules.keys.toList();
    final names = <String, String>{};
    for (var n = 1 + _r.nextInt(4); n > 0; n--) {
      final ruleKey = _pick(keys);
      final roll = _r.nextInt(100);
      final key = roll < 30
          ? ruleKey
          : roll < 60
          ? _concrete(data, ruleKey)
          : roll < 80
          ? other(ruleKey, paths)
          : _concrete(data, other(ruleKey, paths));
      names[key] = _pick(_attributeNames);
    }
    return names;
  }

  // Keys that hold an asterisk, each beside its `_confirmation`, under a
  // rule key whose wildcard meets them: `confirmed` writes the key it
  // reads from the attribute, and reads it back.
  DiffCase _confirming() {
    _features.add('confirmed on a key holding an asterisk');
    Map<String, Object?> pairs() {
      final map = <String, Object?>{};
      for (var n = 1 + _r.nextInt(3); n > 0; n--) {
        final key = _pick(_starredKeys);
        final value = _pick<Object?>(['x', 'y', '1', 1]);
        map[key] = value;
        if (_chance(85)) {
          map['${key}_confirmation'] = _chance(80) ? value : _pick(['x', 'z']);
        }
      }
      if (_chance(40)) {
        map[key()] = _leaf();
      }
      return map;
    }

    final Map<String, Object?> data;
    final String ruleKey;
    if (_chance(30)) {
      data = pairs();
      ruleKey = '*';
    } else {
      final parent = _pick(['items', 'a', '0', '*', 'k.1']);
      final inList = _chance(30);
      data = {
        parent: inList ? [pairs(), pairs()] : pairs(),
      };
      ruleKey = inList ? '$parent.*.*' : _pick(['$parent.*', '*.*']);
    }
    final found = paths(data);
    final rules = <String, List<RuleSpec>>{
      ruleKey: [
        if (_chance(20)) const Dsl('bail'),
        const Dsl('confirmed'),
        if (_chance(30)) Dsl(_pick(_plainRules)),
        if (_chance(20)) _probe(ruleKey, found),
      ],
    };
    if (_chance(25)) {
      final extra = pattern(found);
      rules.putIfAbsent(extra, () => ruleList(extra, found));
    }
    return DiffCase(
      kind: 'fuzz',
      data: data,
      rules: rules,
      messages: _chance(20) ? _messages(data, rules) : const {},
      attributes: _chance(20) ? _attributes(data, rules, found) : const {},
      stopOnFirstFailure: _chance(10),
      features: _features,
    );
  }

  DiffCase _fuzz() {
    final data = this.data();
    final found = paths(data);
    final rules = <String, List<RuleSpec>>{};
    for (var n = 1 + _r.nextInt(4); n > 0; n--) {
      final ruleKey = pattern(found);
      rules[ruleKey] = ruleList(ruleKey, found);
    }
    return DiffCase(
      kind: 'fuzz',
      data: data,
      rules: rules,
      messages: _chance(25) ? _messages(data, rules) : const {},
      attributes: _chance(25) ? _attributes(data, rules, found) : const {},
      stopOnFirstFailure: _chance(10),
      features: _features,
    );
  }

  // A rule of the catalogue on a few items: the values it passes on, some
  // of them replaced or left out so that it fails too.
  DiffCase _ofCatalog() {
    final name = _pick(_names);
    final entry = catalog[name]!;
    final specs = catalogSpecs(name, entry, twins)!;
    final count = 1 + _r.nextInt(4);
    Map<String, Object?> item(int i) {
      final own = _chance(68)
          ? entry.value(i)
          : _chance(30)
          ? absent
          : _leaf();
      final others = {...entry.others(i, identical(own, absent) ? null : own)};
      if (others.isNotEmpty && _chance(20)) {
        final changed = _pick(others.keys.toList());
        if (_chance(50)) {
          others.remove(changed);
        } else {
          others[changed] = _leaf();
        }
      }
      return {if (!identical(own, absent)) field: own, ...others};
    }

    final data = <String, Object?>{
      'items': _chance(60)
          ? <Object?>[for (var i = 0; i < count; i++) item(i)]
          : <String, Object?>{
              for (var i = 0; i < count; i++)
                (_chance(75) ? 'k$i' : key()): item(i),
            },
      ...entry.root(count),
    };
    final found = paths(data);
    final rules = <String, List<RuleSpec>>{
      ruleKey: [
        if (_chance(8)) const Dsl('sometimes'),
        if (_chance(10)) const Dsl('nullable'),
        if (_chance(10)) const Dsl('bail'),
        ...specs,
        if (_chance(10)) _probe(ruleKey, found),
      ],
    };
    if (_chance(15)) {
      final extra = pattern(found);
      rules.putIfAbsent(extra, () => ruleList(extra, found));
    }
    return DiffCase(
      kind: name,
      data: data,
      rules: rules,
      messages: _chance(15) ? _messages(data, rules) : const {},
      attributes: _chance(15) ? _attributes(data, rules, found) : const {},
      stopOnFirstFailure: _chance(5),
      features: _features,
    );
  }

  // A seed case with something added: a rule key more, a probe, messages.
  DiffCase _ofSeed() {
    final seed = _pick(_seeds);
    final found = paths(seed.data);
    final rules = seedRules(seed);
    if (_chance(60)) {
      final extra = pattern(found);
      rules.putIfAbsent(extra, () => ruleList(extra, found));
    }
    if (_chance(40)) {
      final ruleKey = _pick(rules.keys.toList());
      rules[ruleKey] = [...rules[ruleKey]!, _probe(ruleKey, found)];
    }
    if (_chance(15)) {
      final ruleKey = _pick(rules.keys.toList());
      final rewritten = ruleKey.replaceAll(r'\.', _pick(['.', '.*.', r'\']));
      rules.putIfAbsent(rewritten, () => rules[ruleKey]!);
    }
    return DiffCase(
      kind: 'seed',
      data: seed.data,
      rules: rules,
      messages: {
        ...seed.messages,
        if (_chance(25)) ..._messages(seed.data, rules),
      },
      attributes: {
        ...seed.attributes,
        if (_chance(25)) ..._attributes(seed.data, rules, found),
      },
      stopOnFirstFailure: _chance(15),
      features: _features,
    );
  }
}

/// The rules of [seed] as [RuleSpec]s.
Map<String, List<RuleSpec>> seedRules(SeedCase seed) => {
  for (final MapEntry(:key, :value) in seed.rules.entries)
    key: [
      if (value is String)
        Dsl(value)
      else
        for (final rule in value as List<Object>) Dsl(rule as String),
    ],
};
