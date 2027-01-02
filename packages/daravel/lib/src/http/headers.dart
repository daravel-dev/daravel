import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:meta/meta.dart';

import '../foundation/loggable.dart';

/// Case-insensitive, multi-value HTTP header collection.
final class Headers implements Loggable {
  /// Creates headers from a map whose values are `String` or `List<String>`.
  Headers([Map<String, Object>? initial])
    : _read = _Fields(),
      _sharesLists = false {
    if (initial != null) {
      _setAll(initial);
    }
  }

  void _setAll(Map<String, Object> initial) => initial.forEach((name, value) {
    if (value is List<String>) {
      for (final entry in value) {
        add(name, entry);
      }
    } else {
      set(name, '$value');
    }
  });

  /// For the headers of a request, of which a browser sends over a dozen.
  Headers._ofRequest() : _read = <String, List<String>>{}, _sharesLists = false;

  /// Copies the headers of a `dart:io` request/response.
  ///
  /// dart:io's parser has lower-cased and checked every name already, so
  /// a name that is a lower-case token is taken as it is (one pass over
  /// its code units, nothing allocated); any other is checked and
  /// lower-cased as [add] does, for headers that come from elsewhere. The
  /// values are copied a list per name and checked for CR, LF and NUL;
  /// a name with no value is left out, so [has] stays false for it.
  factory Headers.fromHttpHeaders(HttpHeaders headers) {
    final result = Headers._ofRequest();
    final values = result._values;
    headers.forEach((name, list) {
      if (list.isEmpty) {
        return; // A name without a value is absent, as in dart:io.
      }
      final key = _isLowerToken(name) ? name : _checkName(name);
      final copy = List<String>.of(list);
      for (var i = 0; i < copy.length; i++) {
        result._checkValue(key, copy[i]);
      }
      final existing = values[key];
      if (existing == null) {
        values[key] = copy;
      } else {
        existing.addAll(copy);
      }
    });
    return result;
  }

  Headers._shared(Map<String, List<String>> values)
    : _read = switch (values) {
        _Fields() => values.copy(),
        _ => Map<String, List<String>>.of(values),
      },
      _sharesLists = true;

  /// The [count] fields of a request as they came, which nobody has read
  /// yet: in [bytes] one after the other from [from] on, each as the length
  /// of its name and that of its value (32 bits, little endian), the name in
  /// any case and the value, a byte a character. Who wrote them down has
  /// checked both: the name is a token, and the value holds no control
  /// character but tabs. They are copied, so [bytes] may be written over.
  /// [data] is [bytes] once more, for who has that already.
  ///
  /// A field that is asked for by its name becomes a string then; all of
  /// them only for who goes through them or changes one. A browser sends
  /// over a dozen, and an application reads two or three.
  @internal
  Headers.unread(
    Uint8List bytes, {
    required int from,
    required int count,
    ByteData? data,
  }) : _unread = _Unread(
         bytes,
         data ?? ByteData.sublistView(bytes),
         from,
         count,
       ),
       _sharesLists = false;

  /// The fields of a request until [_values] is made of them.
  _Unread? _unread;

  /// How many bytes the fields took that [Headers.unread] was given, while
  /// nobody has read all of them.
  @internal
  int get unreadLength => _unread?.fields.length ?? 0;

  /// Whether the fields of the request are as they came and at most [count],
  /// none of them above [line] bytes, and all together at most [total] with
  /// the [requestLine]: what the server asks of every request.
  @internal
  bool isUnreadWithin({
    required int requestLine,
    required int? total,
    required int? line,
    required int? count,
  }) => switch (_unread) {
    null => false,
    final unread =>
      (count == null || unread.count <= count) &&
          (line == null || unread.largest <= line) &&
          (total == null || requestLine + unread.size <= total),
  };

  /// The values by lower-cased name; no list is empty.
  Map<String, List<String>> get _values => _read ?? _readAll();
  Map<String, List<String>>? _read;

  Map<String, List<String>> _readAll() {
    final unread = _unread!;
    _unread = null;
    final values = _read = <String, List<String>>{};
    unread.forEach(add);
    return values;
  }

  /// Whether a list of [_values] may be in another [Headers] too ([copy]):
  /// it is then replaced, never changed.
  bool _sharesLists;

  /// Whether the lists were handed out ([entries]) and may be changed by
  /// whoever holds one: a [copy] then takes its own.
  bool _handedOut = false;

  /// Whether this is a copy of one whose lists were handed out.
  bool _copiedAfterwards = false;

  /// First value of [name], or `null`.
  String? operator [](String name) => first(name);

  /// First value of [name], or `null`.
  String? first(String name) {
    final values = valuesOf(name);
    return values == null || values.isEmpty ? null : values.first;
  }

  /// The list of [name] itself, null when absent: only to be read. A name
  /// in lower case, as nearly every caller writes it, is found as it is.
  @internal
  List<String>? valuesOf(String name) {
    if (_unread case final unread?) {
      return unread.find(name);
    }
    final values = _values[name];
    if (values != null || _isLowerToken(name)) {
      return values;
    }
    return _values[name.toLowerCase()];
  }

  /// All values of [name] (empty when absent).
  List<String> all(String name) => switch (valuesOf(name)) {
    null => const <String>[],
    final values => List.unmodifiable(values),
  };

  /// Whether [name] is present.
  bool has(String name) => valuesOf(name) != null;

  /// Replaces all values of [name] with [value].
  ///
  /// Throws [ArgumentError] for header injection attempts: names that are
  /// not RFC 9110 tokens and values containing CR, LF or NUL.
  void set(String name, String value) =>
      _values[_checkName(name)] = <String>[_checkValue(name, value)];

  /// [set] without its checks, for a header of the framework's own: [name]
  /// is a constant in lower case, and [value] a constant, made of numbers, or
  /// a request id made here. Never for what a client or an application gave.
  @internal
  void setOwn(String name, String value) {
    assert(_isOwn(name, value));
    final values = _values;
    values is _Fields
        ? values.put(name, <String>[value])
        : values[name] = <String>[value];
  }

  static bool _isOwn(String name, String value) =>
      _isLowerToken(name) && !value.contains(RegExp('[\r\n\x00]'));

  /// [setOwn] where [name] is not there yet: whether it was not.
  @internal
  bool setOwnIfAbsent(String name, String value) {
    assert(_isOwn(name, value));
    final values = _values;
    if (values is _Fields ? values.has(name) : values[name] != null) {
      return false;
    }
    if (values is _Fields) {
      values._add(name, <String>[value]);
    } else {
      setOwn(name, value);
    }
    return true;
  }

  /// [set] for a constant [name] in lower case: only [value] is checked.
  @internal
  void setChecked(String name, String value) {
    assert(_isLowerToken(name));
    _values[name] = <String>[_checkValue(name, value)];
  }

  /// [valuesOf] for a [name] in lower case.
  @internal
  List<String>? valuesOfLower(String name) => _values[name];

  /// Appends [value] to [name] (validated like [set]).
  void add(String name, String value) {
    final key = _checkName(name);
    _checkValue(name, value);
    final values = _values[key];
    if (values == null) {
      _values[key] = <String>[value];
    } else if (_sharesLists) {
      _values[key] = <String>[...values, value];
    } else {
      values.add(value);
    }
  }

  // RFC 9110 tchar. Build once per isolate so every set/add can check
  // the original code units without running a regular expression.
  static final Uint8List _tokenChars = _tokenTable();

  static Uint8List _tokenTable() {
    const chars =
        r"!#$%&'*+-.^_`|~0123456789"
        'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz';
    final table = Uint8List(128);
    for (final unit in chars.codeUnits) {
      table[unit] = 1;
    }
    return table;
  }

  static bool _isToken(String name) {
    if (name.isEmpty) {
      return false;
    }
    final chars = _tokenChars;
    for (var i = 0; i < name.length; i++) {
      final unit = name.codeUnitAt(i);
      if (unit >= chars.length || chars[unit] == 0) {
        return false;
      }
    }
    return true;
  }

  /// Whether [name] is a token with no upper-case letter: a name dart:io
  /// has lower-cased.
  static bool _isLowerToken(String name) {
    if (name.isEmpty) {
      return false;
    }
    final place = name.hashCode & (_lowerTokens.length - 1);
    if (_lowerTokens[place] == name) {
      return true;
    }
    final chars = _tokenChars;
    for (var i = 0; i < name.length; i++) {
      final unit = name.codeUnitAt(i);
      if (unit >= chars.length ||
          chars[unit] == 0 ||
          (unit >= 0x41 && unit <= 0x5A)) {
        return false;
      }
    }
    if (name.length <= 64) {
      _lowerTokens[place] = name;
    }
    return true;
  }

  /// Names that [_isLowerToken] has looked at letter by letter, each at the
  /// place of its hash: every request has and is asked for the same few. Some
  /// are a client's, so neither their number nor their length is left to it.
  static final List<String> _lowerTokens = List.filled(128, '');

  /// The names kept so far, '' where there is none.
  @visibleForTesting
  static List<String> get keptNames => List.unmodifiable(_lowerTokens);

  static String _checkName(String name) {
    if (_isLowerToken(name)) {
      return name;
    }
    if (!_isToken(name)) {
      throw ArgumentError.value(name, 'name', 'Invalid HTTP header name.');
    }
    return name.toLowerCase();
  }

  String _checkValue(String name, String value) {
    for (var i = 0; i < value.length; i++) {
      final unit = value.codeUnitAt(i);
      if (unit < 0x20 || unit > 0x7e) {
        if (unit == 0x0D || unit == 0x0A || unit == 0x00) {
          throw ArgumentError.value(
            value,
            name,
            'HTTP header values must not contain CR, LF or NUL.',
          );
        }
        _isAscii = false;
      }
    }
    return value;
  }

  /// Whether every value that was checked is printable ASCII.
  bool _isAscii = true;

  /// Whether each value goes out as it is: there is nothing to ask
  /// [unsendable] and [wireValue].
  @internal
  bool get isPlain => _isAscii && isChecked;

  /// The first header no answer can carry: a value of it holds a control
  /// character other than a tab. DEL is one too, unless [allowsDelete]: the
  /// native engine refuses it, `dart:io` sends it.
  @internal
  String? unsendable({required bool allowsDelete}) {
    if (isPlain) {
      return null;
    }
    for (final MapEntry(key: name, value: values) in _values.entries) {
      for (final value in values) {
        for (var i = 0; i < value.length; i++) {
          final unit = value.codeUnitAt(i);
          if (unit < 0x20 && unit != 0x09 || unit == 0x7f && !allowsDelete) {
            return name;
          }
        }
      }
    }
    return null;
  }

  /// What a header [name] that is [unsendable] is reported as.
  @internal
  static ArgumentError unsendableError(String name) => ArgumentError(
    'A value of the header $name of the answer holds a control '
    'character, which HTTP does not allow.',
  );

  /// [value] of [name] as it goes out, a character a byte: UTF-8, as PHP
  /// sends it. A value that is the bytes of UTF-8 already, as the answer of
  /// an upstream is read, stays as it is. `Location` is a URI, and so are
  /// [_uris]: there each of those bytes past ASCII is percent-encoded, and
  /// nothing else is changed. An `HX-Location` that is JSON has it escaped
  /// as JSON does: a browser gives a script the header a character a byte.
  @internal
  static String wireValue(String name, String value) {
    var highest = 0;
    for (var i = 0; i < value.length; i++) {
      final unit = value.codeUnitAt(i);
      if (unit > highest) {
        highest = unit;
      }
    }
    if (highest < 0x80) {
      return value;
    }
    var bytes = highest > 0xff ? null : latin1.encode(value);
    if (bytes != null) {
      try {
        utf8.decode(bytes);
      } on FormatException {
        bytes = null; // Text: an accent, not the bytes of one.
      }
    }
    bytes ??= utf8.encode(value);
    if (!_uris.contains(name)) {
      return latin1.decode(bytes);
    }
    if (name == 'hx-location' && value.trimLeft().startsWith('{')) {
      return utf8
          .decode(bytes)
          .replaceAllMapped(
            _pastAscii,
            (unit) =>
                '\\u${unit[0]!.codeUnitAt(0).toRadixString(16).padLeft(4, '0')}',
          );
    }
    final uri = StringBuffer();
    for (final byte in bytes) {
      if (byte < 0x80) {
        uri.writeCharCode(byte);
      } else {
        uri.write('%${byte.toRadixString(16).toUpperCase()}');
      }
    }
    return uri.toString();
  }

  /// The headers of an answer that hold an URL.
  static const Set<String> _uris = {
    'location',
    'content-location',
    'hx-location',
    'hx-push-url',
    'hx-redirect',
    'hx-replace-url',
    'refresh',
    'x-inertia-location',
  };

  /// One code unit: JSON escapes each half of a surrogate pair.
  static final RegExp _pastAscii = RegExp(r'[^\x00-\x7f]');

  /// Removes [name].
  void remove(String name) {
    if (_values.remove(name) == null && !_isLowerToken(name)) {
      _values.remove(name.toLowerCase());
    }
  }

  /// Lower-cased header names.
  Iterable<String> get names => _values.keys;

  /// All entries (lower-cased name → values).
  Iterable<MapEntry<String, List<String>>> get entries {
    if (_sharesLists) {
      _values.updateAll((_, values) => List.of(values));
      _sharesLists = false;
    }
    _handedOut = true;
    return _values.entries;
  }

  /// Calls [each] with every lower-cased name and its values, the list
  /// itself: only to be read.
  @internal
  void forEachList(void Function(String name, List<String> values) each) =>
      _values.forEach(each);

  /// Whether every name and value in here was checked by [set] or [add], or
  /// is the framework's own ([setOwn]): no list was handed out that could
  /// have been changed since.
  @internal
  bool get isChecked => !_handedOut && !_copiedAfterwards;

  /// Whether no header is set.
  bool get isEmpty => _values.isEmpty;

  /// The `content-type` header, if any.
  String? get contentType => first('content-type');

  /// A copy: a change to either leaves the other as it is.
  Headers copy() {
    if (_handedOut) {
      final result = Headers()
        .._copiedAfterwards = true
        .._isAscii = _isAscii;
      _values.forEach((name, values) => result._values[name] = List.of(values));
      return result;
    }
    // The lists are shared until one of the two changes them.
    _sharesLists = true;
    return Headers._shared(_values)
      .._copiedAfterwards = _copiedAfterwards
      .._isAscii = _isAscii;
  }

  /// Single-value projection (multiple values joined with `, `).
  Map<String, String> toSingleValueMap() => <String, String>{
    for (final entry in _values.entries) entry.key: entry.value.join(', '),
  };

  @override
  String toString() => _values.toString();

  /// The headers as a map for the logger, which redacts `authorization`,
  /// `cookie` and the other sensitive names before writing them.
  @override
  Object? toLogValue() => <String, Object?>{
    for (final MapEntry(:key, :value) in _values.entries)
      key: value.length == 1 ? value.single : List.of(value),
  };
}

/// The values of an answer's headers by their names, in the order these came.
/// Nearly every answer has a few of them: they stand in a row that is looked
/// through, for less than a map takes to be made. More than [_few] are in a
/// map after all.
final class _Fields extends MapBase<String, List<String>> {
  static const int _few = 16;

  _Field? _first;
  _Field? _last;
  int _length = 0;

  /// All of them, once there were more than [_few].
  Map<String, List<String>>? _many;

  _Fields copy() {
    final result = _Fields();
    if (_many case final many?) {
      result._many = Map.of(many);
      return result;
    }
    for (var one = _first; one != null; one = one.next) {
      result._append(one.name, one.values);
    }
    return result;
  }

  void _append(String name, List<String> values) {
    final added = _Field(name, values);
    final last = _last;
    if (last == null) {
      _first = added;
    } else {
      last.next = added;
    }
    _last = added;
    _length++;
  }

  _Field? _find(String name) {
    final length = name.length;
    for (var one = _first; one != null; one = one.next) {
      // Few names are as long as another one.
      if (one.name.length == length && one.name == name) {
        return one;
      }
    }
    return null;
  }

  @override
  List<String>? operator [](Object? name) {
    if (_many case final many?) {
      return many[name];
    }
    return name is String ? _find(name)?.values : null;
  }

  @override
  void operator []=(String name, List<String> values) => put(name, values);

  /// `[]=` by another name: of that one, which any map has, the VM looks at
  /// the type of each list that is put in.
  void put(String name, List<String> values) {
    final known = _many == null ? _find(name) : null;
    if (known != null) {
      known.values = values;
    } else {
      _add(name, values);
    }
  }

  bool has(String name) => _many?.containsKey(name) ?? (_find(name) != null);

  /// [put] for a [name] that is not in the chain.
  void _add(String name, List<String> values) {
    if (_many case final many?) {
      many[name] = values;
    } else if (_length < _few) {
      _append(name, values);
    } else {
      final many = <String, List<String>>{};
      forEach((name, values) => many[name] = values);
      many[name] = values;
      clear();
      _many = many;
    }
  }

  @override
  List<String>? remove(Object? name) {
    if (_many case final many?) {
      return many.remove(name);
    }
    _Field? before;
    for (var one = _first; one != null; before = one, one = one.next) {
      if (one.name == name) {
        if (before == null) {
          _first = one.next;
        } else {
          before.next = one.next;
        }
        if (one.next == null) {
          _last = before;
        }
        _length--;
        return one.values;
      }
    }
    return null;
  }

  @override
  void clear() {
    _first = _last = null;
    _many = null;
    _length = 0;
  }

  @override
  void forEach(void Function(String name, List<String> values) action) {
    if (_many case final many?) {
      many.forEach(action);
      return;
    }
    for (var one = _first; one != null; one = one.next) {
      action(one.name, one.values);
    }
  }

  @override
  Iterable<String> get keys =>
      _many?.keys ??
      [for (var one = _first; one != null; one = one.next) one.name];

  @override
  int get length => _many?.length ?? _length;

  @override
  bool get isEmpty => length == 0;
}

/// A header in [_Fields].
final class _Field {
  _Field(this.name, this.values);

  final String name;
  List<String> values;
  _Field? next;
}

/// The fields of a request as [Headers.unread] describes them.
final class _Unread {
  factory _Unread(Uint8List bytes, ByteData data, int from, int count) {
    var at = from;
    var size = 0;
    var largest = 0;
    var marks = 0;
    for (var i = 0; i < count; i++) {
      // Both lengths at once.
      final lengths = data.getUint64(at, Endian.little);
      final name = lengths & 0xFFFFFFFF;
      final both = name + (lengths >>> 32);
      size += both;
      if (both > largest) {
        largest = both;
      }
      marks |= _mark(name, bytes[at + _head]);
      at += _head + both;
    }
    final fields = Uint8List(at - from)..setRange(0, at - from, bytes, from);
    return _Unread._(
      fields,
      fields.buffer.asByteData(),
      count,
      size,
      largest,
      marks,
    );
  }

  _Unread._(
    this.fields,
    this._lengths,
    this.count,
    this.size,
    this.largest,
    this._marks,
  );

  /// The two lengths in front of a field.
  static const int _head = 8;

  final Uint8List fields;

  /// [fields], to read the lengths from.
  final ByteData _lengths;

  final int count;

  /// The bytes of all names and values, and of the largest field.
  final int size;
  final int largest;

  /// The [_mark] of every name: one whose mark is not in here is not there,
  /// which is so for most names a server asks for.
  final int _marks;

  /// One bit of 64 for a name of [length] characters that starts with
  /// [first], in either case.
  static int _mark(int length, int first) =>
      1 << ((length * 7 + (first | 0x20)) & 63);

  /// What was found so far: a body's type is asked for five times on its way.
  _Found? _found;

  int _length(int at) => _lengths.getUint32(at, Endian.little);

  void forEach(void Function(String name, String value) each) {
    for (var at = 0; at < fields.length;) {
      final value = at + _head + _length(at);
      final end = value + _length(at + 4);
      each(
        String.fromCharCodes(fields, at + _head, value),
        String.fromCharCodes(fields, value, end),
      );
      at = end;
    }
  }

  /// The values of [name], null when it is not there.
  List<String>? find(String name) {
    final length = name.length;
    if (length == 0) {
      return null;
    }
    final first = name.codeUnitAt(0);
    if (first > 0x7F) {
      // Of two letters past ASCII that is a `k`, an `i`.
      name = name.toLowerCase();
      if (_marks & _mark(name.length, name.codeUnitAt(0)) == 0) {
        return null;
      }
    } else if (_marks & _mark(length, first) == 0) {
      return null;
    }
    for (var one = _found; one != null; one = one.next) {
      if (one.name == name) {
        return one.values;
      }
    }
    // A name in upper case is not found as it is, so only one that is not
    // there is looked at for that.
    final values =
        _scan(name) ??
        (Headers._isLowerToken(name) ? null : _scan(name.toLowerCase()));
    if (values != null) {
      _found = _Found(name, values, _found);
    }
    return values;
  }

  /// The values of the fields named [lower].
  List<String>? _scan(String lower) {
    final length = lower.length;
    final fields = this.fields;
    final lengths = _lengths;
    List<String>? values;
    for (var at = 0; at < fields.length;) {
      final both = lengths.getUint64(at, Endian.little);
      final from = at + _head;
      final value = from + (both & 0xFFFFFFFF);
      final end = value + (both >>> 32);
      if (value - from == length && _isNamed(fields, from, lower)) {
        final text = String.fromCharCodes(fields, value, end);
        if (values == null) {
          values = <String>[text];
        } else {
          values.add(text);
        }
      }
      at = end;
    }
    return values;
  }

  static bool _isNamed(Uint8List fields, int from, String name) {
    for (var i = 0; i < name.length; i++) {
      final unit = fields[from + i];
      final wanted = name.codeUnitAt(i);
      final isUpper = unit <= 0x5A && unit >= 0x41;
      // A [name] in upper case is nobody's: see [find].
      if (unit == wanted ? isUpper : !isUpper || unit | 0x20 != wanted) {
        return false;
      }
    }
    return true;
  }
}

/// The [values] of a field that was asked for as [name].
final class _Found {
  _Found(this.name, this.values, this.next);

  final String name;
  final List<String> values;
  final _Found? next;
}
