import 'dart:collection';

import '../foundation/secret_hash.dart';
import 'input_path.dart';

/// The rule keys as a tree, and what they name of an input
/// (`Validator.validated`): the tree and the input are walked together,
/// once. Nothing of the input is written to: what is given in part is a new
/// map or list.
///
/// Not exported.
final class ValidatedShape {
  /// A tree of no keys. The attributes in [unnamed] are not named by their
  /// own rule key, and those in [parents] have an `array` rule their key does
  /// not show. With [wholeParents] a map or list is given whole whatever is
  /// named below it.
  ValidatedShape({
    required this.unnamed,
    required this.parents,
    required this.wholeParents,
  });

  /// The attributes whose rules are for their keys only.
  final Set<InputPath> unnamed;

  /// The attributes a `forEach` gave an `array`, `list` or `map` rule.
  final Set<InputPath> parents;

  /// Whether a parent is given whole.
  final bool wholeParents;

  late final bool _tracks = unnamed.isNotEmpty || parents.isNotEmpty;

  final _Node _root = _Node();
  final List<PathSegment> _path = [];
  int _keys = 0;

  /// Adds a rule key. With [parent] its rules say of a map or list only that
  /// it is one; with [leavesOut] one of them is `exclude`, which names what
  /// to leave out of the rest.
  void add(PathPattern pattern, {bool parent = false, bool leavesOut = false}) {
    var node = _root;
    final order = _keys++;
    for (final part in pattern.parts) {
      node
        ..partsBelow |= parent
        ..namesBelow |= !leavesOut;
      if (order < node.firstBelow) {
        node.firstBelow = order;
      }
      node = part == null ? node.any ??= _Node() : node.at(part);
    }
    node.parent |= parent;
    if (order < node.order) {
      node.order = order;
    }
  }

  /// Leaves out the attribute at [path]: an exclude rule did. With [gap] it
  /// is an element of a list, which has a gap in its place.
  void leaveOut(InputPath path, {required bool gap}) {
    var node = _root;
    for (final segment in path.segments) {
      node.gapsBelow |= gap;
      node = node.at(segment.key);
    }
    node.leftOut = true;
  }

  /// What is named of [input]: each level the shape it has there, its keys
  /// in the order the rules name them. An element of a list with nothing
  /// named, before one that has, is `null`.
  Map<String, Object?> of(Map<String, Object?> input) {
    final result = _parts(_root, input);
    return identical(result, _nothing)
        ? <String, Object?>{}
        : result! as Map<String, Object?>;
  }

  static final Object _nothing = Object();

  // The first rule key that named something of what was given last, and
  // whether a key named something that is not in the input.
  int _order = 0;
  bool _missed = false;

  /// What [node] names of [value], the attribute at [_path].
  Object? _given(_Node node, Object? value) {
    if (node.leftOut) {
      return _nothing;
    }
    var named = node.order != _never;
    var parent = node.parent;
    if (_tracks) {
      final path = InputPath(_path);
      named = named && !unnamed.contains(path);
      parent = parent || parents.contains(path);
    }
    final container = value is Map<Object?, Object?> || value is List<Object?>;
    if (!named) {
      return _parts(node, value);
    }
    if (!container || !node.hasBelow) {
      _order = node.order;
      return value;
    }
    if (wholeParents || !parent || !node.namesBelow) {
      var order = node.order;
      if (node.firstBelow < order) {
        // A key below it came first, so its place is there.
        if (!identical(_parts(node, value), _nothing) && _order < order) {
          order = _order;
        }
      }
      final whole =
          node.gapsBelow ||
              !wholeParents && (node.partsBelow || parents.isNotEmpty)
          ? _whole(node, value)
          : value;
      _order = order;
      return whole;
    }
    final missedBefore = _missed;
    _missed = false;
    final parts = _parts(node, value);
    final missed = _missed;
    _missed = missedBefore || missed;
    if (!identical(parts, _nothing)) {
      return parts;
    }
    if (missed) {
      return _nothing;
    }
    _order = node.order;
    return value is List<Object?> ? <Object?>[] : <String, Object?>{};
  }

  /// The parts of [value] that the keys below [node] name.
  Object? _parts(_Node node, Object? value) {
    node.fold();
    final keys = node.keys;
    final any = node.any;
    var first = _never;
    if (value is List<Object?>) {
      List<Object?>? parts;
      void put(int index, Object? given) {
        if (identical(given, _nothing)) {
          return;
        }
        final list = parts ??= <Object?>[];
        while (list.length <= index) {
          list.add(null);
        }
        list[index] = given;
        if (_order < first) {
          first = _order;
        }
      }

      if (any != null) {
        for (var i = 0; i < value.length; i++) {
          final segment = _tracks || keys != null
              ? PathSegment.element(i)
              : null;
          put(
            i,
            _below(
              segment,
              (segment == null ? null : keys?[segment.key]) ?? any,
              value[i],
            ),
          );
        }
      }
      if (keys != null) {
        for (final MapEntry(:key, value: next) in keys.entries) {
          final segment = PathSegment(key);
          final index = segment.indexIn(value.length);
          if (index == null) {
            _miss(next);
          } else if (any == null) {
            put(index, _below(segment, next, value[index]));
          }
        }
      }
      _order = first;
      return parts ?? _nothing;
    }
    if (value is! Map<Object?, Object?>) {
      if (keys != null) {
        keys.values.forEach(_miss);
      }
      return _nothing;
    }
    Map<String, Object?>? parts;
    List<int>? orders;
    var last = -1;
    var sorted = true;
    void put(String key, Object? given) {
      if (identical(given, _nothing)) {
        return;
      }
      (parts ??= <String, Object?>{})[key] = given;
      (orders ??= []).add(_order);
      sorted = sorted && _order >= last;
      last = _order;
      if (_order < first) {
        first = _order;
      }
    }

    if (any != null) {
      for (final key in value.keys) {
        final name = '$key';
        final next = keys?[name] ?? any;
        final segment = _tracks ? PathSegment(name) : null;
        if (key is String || value.containsKey(name)) {
          put(name, _below(segment, next, value[name]));
        } else {
          _miss(next);
        }
      }
    }
    if (keys != null) {
      for (final MapEntry(:key, value: next) in keys.entries) {
        final segment = _tracks ? PathSegment(key) : null;
        final child = value[key];
        if (child == null && !value.containsKey(key)) {
          _miss(next);
        } else if (any == null) {
          put(key, _below(segment, next, child));
        }
      }
    }
    _order = first;
    final result = parts;
    if (result == null) {
      return _nothing;
    }
    return sorted ? result : _inOrder(result, orders!);
  }

  /// [parts] by [orders], one for each; equal ones stay as they are.
  static Map<String, Object?> _inOrder(
    Map<String, Object?> parts,
    List<int> orders,
  ) {
    final entries = parts.entries.toList();
    final places = [for (var i = 0; i < entries.length; i++) i]
      ..sort((a, b) {
        final by = orders[a].compareTo(orders[b]);
        return by != 0 ? by : a.compareTo(b);
      });
    return {for (final i in places) entries[i].key: entries[i].value};
  }

  Object? _below(PathSegment? segment, _Node node, Object? value) {
    if (segment == null || !_tracks) {
      return _given(node, value);
    }
    _path.add(segment);
    final given = _given(node, value);
    _path.removeLast();
    return given;
  }

  /// The input has nothing at [node]: whether it, or a key without a
  /// wildcard below it, names something there that was not left out.
  void _miss(_Node node) {
    if (_missed || node.leftOut) {
      return;
    }
    if (node.order != _never) {
      _missed = true;
    } else {
      node.keys?.values.forEach(_miss);
    }
  }

  /// [value], named whole, with what the keys below [node] give in part.
  Object? _whole(_Node node, Object? value) {
    node.fold();
    Object? inside(String key, Object? child) {
      final next = node.keys?[key] ?? node.any;
      if (next == null) {
        return child;
      }
      final segment = _tracks ? PathSegment(key) : null;
      if (next.order != _never || next.leftOut) {
        return _below(segment, next, child);
      }
      if (child is! Map<Object?, Object?> && child is! List<Object?>) {
        return child;
      }
      if (segment != null) {
        _path.add(segment);
      }
      final whole = _whole(next, child);
      if (segment != null) {
        _path.removeLast();
      }
      return whole;
    }

    if (value is List<Object?>) {
      final copy = <Object?>[];
      for (var i = 0; i < value.length; i++) {
        final given = inside('$i', value[i]);
        if (identical(given, _nothing)) {
          continue;
        }
        while (copy.length < i) {
          copy.add(null);
        }
        copy.add(given);
      }
      return copy;
    }
    // The keys as they are: input that code made can have others than text.
    final copy = value is Map<String, Object?>
        ? <String, Object?>{}
        : <Object?, Object?>{};
    for (final MapEntry(:key, value: child)
        in (value! as Map<Object?, Object?>).entries) {
      final given = inside('$key', child);
      if (!identical(given, _nothing)) {
        copy[key] = given;
      }
    }
    return copy;
  }
}

// The order of a node no rule key ends at.
const int _never = 0x3fffffff;

final class _Node {
  /// The place of the first rule key that ends here.
  int order = _never;

  /// The place of the first rule key that ends below.
  int firstBelow = _never;

  /// Whether the rules here name what is below them, where something is.
  bool parent = false;

  /// Whether a node below is a [parent].
  bool partsBelow = false;

  /// Whether an exclude rule left this out.
  bool leftOut = false;

  /// Whether a list below has a gap where one did.
  bool gapsBelow = false;

  /// Whether a rule key below names something.
  bool namesBelow = false;

  /// The nodes below. An exclude rule may leave out many keys of a map, and
  /// the client writes those.
  Map<String, _Node>? keys;

  /// The node of a wildcard: any key but [keys] once folded.
  _Node? any;

  /// The node of [key], made when there is none.
  _Node at(String key) =>
      (keys ??= LinkedHashMap(hashCode: newSecretHash()))[key] ??= _Node();

  bool _folded = false;

  bool get hasBelow => keys != null || any != null;

  /// Makes each of [keys] what it and the wildcard beside it name together.
  void fold() {
    if (_folded) {
      return;
    }
    _folded = true;
    final any = this.any;
    if (any != null) {
      keys?.updateAll((_, node) => _merged(node, any));
    }
  }

  static _Node _merged(_Node a, _Node b) {
    final node = _Node()
      ..order = a.order < b.order ? a.order : b.order
      ..firstBelow = a.firstBelow < b.firstBelow ? a.firstBelow : b.firstBelow
      ..parent = a.parent || b.parent
      ..leftOut = a.leftOut || b.leftOut
      ..gapsBelow = a.gapsBelow || b.gapsBelow
      ..partsBelow = a.partsBelow || b.partsBelow
      ..namesBelow = a.namesBelow || b.namesBelow;
    if (a.keys != null || b.keys != null) {
      final keys = node.keys = LinkedHashMap(hashCode: newSecretHash())
        ..addAll(a.keys ?? const {});
      b.keys?.forEach((key, next) {
        final own = keys[key];
        keys[key] = own == null ? next : _merged(own, next);
      });
    }
    final any = a.any;
    final other = b.any;
    node.any = any == null
        ? other
        : other == null
        ? any
        : _merged(any, other);
    return node;
  }
}
