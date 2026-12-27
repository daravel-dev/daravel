/// The attribute patterns `distinct` and `in_array` match input keys with,
/// each key of the input once.
library;

import 'input_path.dart';

/// A pattern of input keys with `*` (`items.*.id`), as Laravel 13 matches
/// it:
/// - for `distinct` (`getDistinctValues`), each `*` is one key or part of
///   one: `[^.]+`, never a dot;
/// - with [crossDots], for `in_array` (`Str::is`, flags `su`), each `*` is
///   any text, dots and line breaks included: `.*`.
///
/// A regular expression of that shape backtracks on a key the client
/// writes: with two `*` and a literal tail, its time grows with the square
/// of the key's length, with three with the cube. This matcher backtracks
/// only to the last `*` it passed.
///
/// A key may also be long and have many values below it, so none is read once
/// for each of them: `distinct` asks for each key of a path alone
/// ([matchesPart]), and `in_array`, whose `*` goes on over the dots, reads on
/// from the state it was in above it ([start], [readKey], [readDot]). What
/// became of the last long key at each depth is kept, for a rule may look at
/// the values below it one by one.
final class KeyPattern {
  /// [pattern], compiled once.
  KeyPattern(String pattern, {required bool crossDots})
    : this.of(PathPattern.parse(pattern), crossDots: crossDots);

  /// [pattern], a rule key or a field a rule names, compiled once.
  KeyPattern.of(PathPattern pattern, {required this.crossDots})
    : _segments = crossDots
          ? const <List<int>>[]
          : [
              for (final part in pattern.parts)
                _tokens(part ?? '*', oneOrMore: true),
            ],
      _whole = crossDots
          ? _tokens(pattern.written, oneOrMore: false)
          : const <int>[];

  /// Whether a `*` takes any text (`in_array`) or one key (`distinct`).
  final bool crossDots;

  // The parts of `distinct`, and the one text of `in_array`.
  final List<List<int>> _segments;
  final List<int> _whole;

  // For each depth the last long key there, by instance, the state it was
  // read from and the state after it.
  final List<(String key, int from, int to)?> _last = [];

  static const int _any = -1;
  static const int _star = -2;

  // The dot inside a key of `in_array`, which is no token of any pattern.
  static const int _ownDot = -3;

  // The pattern's code units; `*` is a star, or for one key at least one
  // character and then a star (`[^.]+`).
  static List<int> _tokens(String pattern, {required bool oneOrMore}) => [
    for (final unit in pattern.codeUnits)
      if (unit == 0x2A) ...[if (oneOrMore) _any, _star] else unit,
  ];

  /// Whether the whole of [key], the keys of a path joined with dots, matches.
  bool matches(String key) {
    if (crossDots) {
      var state = start;
      for (var i = 0; i < key.length && !_isSettled(state); i++) {
        state = _read(state, key.codeUnitAt(i));
      }
      return isMatch(state);
    }
    // A `*` never takes a dot, so the key's dots are the pattern's.
    var from = 0;
    for (var i = 0; i < _segments.length; i++) {
      final last = i == _segments.length - 1;
      final end = key.indexOf('.', from);
      if (last ? end >= 0 : end < 0) {
        return false;
      }
      final to = last ? key.length : end;
      if (!_match(key, from, to, _segments[i])) {
        return false;
      }
      from = to + 1;
    }
    return true;
  }

  /// Whether the whole of [key] matches the part at [index]: a key that holds
  /// a dot is one key, as Laravel's placeholders make it. Only without
  /// [crossDots].
  bool matchesPart(int index, String key) {
    final kept = _kept(index, key, 0);
    if (kept != null) {
      return kept == 1;
    }
    final matches = _match(key, 0, key.length, _segments[index]);
    _keep(index, key, 0, matches ? 1 : none);
    return matches;
  }

  /// How many keys a path has that `distinct` matches.
  int get length => _segments.length;

  // The state after [key] at [depth] from the state [from], if it is kept.
  int? _kept(int depth, String key, int from) {
    if (key.length < 64 || depth >= _last.length) {
      return null;
    }
    return switch (_last[depth]) {
      (final last, final state, final to)
          when state == from && identical(last, key) =>
        to,
      _ => null,
    };
  }

  void _keep(int depth, String key, int from, int to) {
    if (key.length < 64) {
      return;
    }
    while (_last.length <= depth) {
      _last.add(null);
    }
    _last[depth] = (key, from, to);
  }

  /// The state that nothing matches from any more.
  static const int none = -1;

  /// The state of `in_array` before the first key of a path. A state is how
  /// many tokens of the pattern are read, with the `*` after them.
  late final int start = _pastStars(0);

  /// The state after [key], the key of the path at [depth], from [state]. A
  /// dot in it is its own and never one of the pattern's: only a `*` takes it,
  /// as in Laravel, where it is a placeholder (`Validator::parseData`).
  int readKey(int state, Object? key, int depth) {
    if (_isSettled(state)) {
      return state;
    }
    final text = '$key';
    if (_kept(depth, text, state) case final kept?) {
      return kept;
    }
    var now = state;
    for (var i = 0; i < text.length && !_isSettled(now); i++) {
      final unit = text.codeUnitAt(i);
      now = _read(now, unit == 0x2E ? _ownDot : unit);
    }
    _keep(depth, text, state, now);
    return now;
  }

  /// The state after the dot between two keys of the path, from [state].
  int readDot(int state) => _isSettled(state) ? state : _read(state, 0x2E);

  /// Whether a path that ends in [state] matches.
  bool isMatch(int state) => state == _whole.length;

  // Whether [state] stays as it is whatever comes: nothing matches any more,
  // or the last token is a `*` and everything does.
  bool _isSettled(int state) =>
      state == none || state == _whole.length && _otherwise[state] == state;

  int _read(int state, int unit) {
    var now = state;
    while (now >= _whole.length || _whole[now] != unit) {
      final next = _otherwise[now];
      if (next == none || next == now) {
        return next;
      }
      now = next;
    }
    return _pastStars(now + 1);
  }

  int _pastStars(int state) {
    var now = state;
    while (now < _whole.length && _whole[now] == _star) {
      now++;
    }
    return now;
  }

  // For each state the one to go on from when what comes next is not the next
  // token. The last `*` before it takes the text up to the longest end of it
  // that the tokens after the `*` begin with (Knuth, Morris and Pratt's
  // table), so no character is read twice. Right behind the `*` it is the
  // state itself: the `*` takes what comes. [none] without a `*` before.
  late final List<int> _otherwise = _fallbacks();

  List<int> _fallbacks() {
    final table = List.filled(_whole.length + 1, none);
    var afterStar = none;
    for (var state = 1; state < table.length; state++) {
      final last = _whole[state - 1];
      if (last == _star) {
        table[state] = afterStar = state;
      } else if (afterStar != none) {
        var begun = table[state - 1];
        while (begun > afterStar && _whole[begun] != last) {
          begun = table[begun];
        }
        table[state] = begun < state - 1 && _whole[begun] == last
            ? begun + 1
            : afterStar;
      }
    }
    return table;
  }

  // Wildcard matching of key[from, to) against [tokens]: on a mismatch,
  // the last star takes one more character and matching resumes after it;
  // earlier stars never need to change.
  static bool _match(String key, int from, int to, List<int> tokens) {
    var t = from;
    var p = 0;
    var starAt = -1;
    var starText = 0;
    while (t < to) {
      if (p < tokens.length && tokens[p] == _star) {
        starAt = p++;
        starText = t;
      } else if (p < tokens.length && tokens[p] == _any) {
        // One character, as PCRE's `u` reads it: a surrogate pair is one.
        p++;
        t += _isPair(key, t, to) ? 2 : 1;
      } else if (p < tokens.length && tokens[p] == key.codeUnitAt(t)) {
        p++;
        t++;
      } else if (starAt >= 0) {
        p = starAt + 1;
        t = ++starText;
      } else {
        return false;
      }
    }
    while (p < tokens.length && tokens[p] == _star) {
      p++;
    }
    return p == tokens.length;
  }

  static bool _isPair(String key, int at, int to) {
    if (at + 1 >= to) {
      return false;
    }
    final high = key.codeUnitAt(at);
    final low = key.codeUnitAt(at + 1);
    return high >= 0xD800 && high <= 0xDBFF && low >= 0xDC00 && low <= 0xDFFF;
  }
}
