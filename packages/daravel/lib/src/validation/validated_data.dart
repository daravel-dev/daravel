import '../http/uploaded_file.dart';
import 'input_path.dart';
import 'php_compare.dart';
import 'rules.dart';
import 'typed_rules.dart';

/// Validated input with typed accessors (ADR-011). Only attributes that had
/// rules are included (Laravel `$request->validated()` parity).
extension type const ValidatedData(Map<String, Object?> _data)
    implements Object {
  /// Raw value at dot [path]. A dot behind a backslash is part of the key, as
  /// in a rule key: `r'a\.b'` is the key `a.b`.
  Object? get(String path) => _at(path).value;

  /// Whether [path] exists.
  bool has(String path) => _at(path).found;

  PathLookup _at(String path) =>
      (path.contains(r'\.')
              ? PathPattern.parse(path).own
              : InputPath.parse(path))
          .lookup(_data);

  /// The value at [path] as a string (`true` is `'1'` and `false` is `''`, as
  /// PHP writes them); throws when it is missing.
  String string(String path) => _require<String>(path, _asText);

  /// The uploaded file at [path] (validate it with `file`, `image` or
  /// `mimes`).
  UploadedFile file(String path) => _require<UploadedFile>(
    path,
    (v) => v is UploadedFile ? v : null,
    expected: 'file',
  );

  /// The value at [path] as a string, or null when missing or null.
  String? maybeString(String path) {
    final value = get(path);
    return value == null ? null : _asText(value);
  }

  /// The value at [path] as an int (`'42'` included, and a boolean as 1 or
  /// 0); throws when missing or not an integer.
  int integer(String path) => _require<int>(path, _asInt, expected: 'integer');

  /// The value at [path] as an int, or null.
  int? maybeInteger(String path) => _asInt(get(path));

  /// The value at [path] as a number (a boolean as 1 or 0); throws when
  /// missing or not numeric.
  num number(String path) => _require<num>(path, _asNum, expected: 'number');

  /// The value at [path] as a double; throws when missing or not numeric.
  double decimal(String path) => number(path).toDouble();

  /// The value at [path] as a bool (`1`, `'0'`, `'true'`... included);
  /// throws when missing or not a boolean.
  bool boolean(String path) =>
      _require<bool>(path, BooleanRule.asBool, expected: 'boolean');

  /// The value at [path] as a bool, or null.
  bool? maybeBoolean(String path) => BooleanRule.asBool(get(path));

  /// The value at [path] as a [DateTime]; throws when missing or not a
  /// date.
  DateTime dateTime(String path) =>
      _require<DateTime>(path, parseDate, expected: 'date');

  /// The value at [path] as a [DateTime], or null.
  DateTime? maybeDateTime(String path) => parseDate(get(path));

  /// The list at [path]; throws when missing. Its items are read as [T] as
  /// [field] reads a value: `list<int>('ids')` of `ids[]=1&ids[]=2` is
  /// `[1, 2]`, and one that [T] cannot hold is a [StateError] that names it,
  /// also where [T] is nullable. An empty text, which only `required` and its
  /// like refuse, is null there, unless [T] holds texts.
  ///
  /// `validated()` keeps each level as it was sent: a JSON object stays a
  /// map even when its keys are numbers. Under an `array` rule (which takes
  /// both) a map whose keys are exactly `"0"`, `"1"`, ... in order (PHP's
  /// `array_is_list`, which Laravel's `list` rule applies) reads as that
  /// list; any other map throws, as anything else that is not a list does.
  /// A `list` rule takes only a list: an object is a `422`.
  List<T> list<T>(String path) {
    final value = get(path);
    if (value is List<Object?>) {
      return _items<T>(path, value);
    }
    if (value is Map<Object?, Object?>) {
      var index = 0;
      if (value.keys.every((key) => key == '${index++}')) {
        return _items<T>(path, value.values);
      }
    }
    throw StateError('Validated attribute [$path] is not a list.');
  }

  static List<T> _items<T>(String path, Iterable<Object?> values) {
    final kind = _base<T>();
    final items = <T>[];
    for (final raw in values) {
      final item = raw == null ? null : _convert(kind, raw);
      if (item is T && item != null) {
        items.add(item);
      } else if (null is T && _isEmpty(raw)) {
        items.add(null as T);
      } else {
        throw StateError(
          'Validated attribute [$path.${items.length}] is read as $T but '
          '${raw == null ? 'is null' : 'holds ${_described(raw)}'}; add the '
          'rule that guarantees $T, or read the list as another type.',
        );
      }
    }
    return items;
  }

  /// Whether rules take [value] for none, as the texts of a form cannot say
  /// null.
  static bool _isEmpty(Object? value) =>
      value == null || (value is String && value.trim().isEmpty);

  /// The map at [path]; throws when missing.
  Map<String, Object?> map(String path) {
    final value = get(path);
    if (value is Map<String, Object?>) {
      return value;
    }
    if (value is Map<Object?, Object?>) {
      return value.map((k, v) => MapEntry('$k', v));
    }
    throw StateError('Validated attribute [$path] is not an object.');
  }

  /// A nested object as [ValidatedData].
  ValidatedData nested(String path) => ValidatedData(map(path));

  /// Subset with only [keys] (top level).
  Map<String, Object?> only(List<String> keys) => {
    for (final key in keys.map(_keyOf))
      if (_data.containsKey(key)) key: _data[key],
  };

  /// Everything except [keys] (top level).
  Map<String, Object?> except(List<String> keys) {
    final left = {for (final key in keys) _keyOf(key)};
    return {
      for (final entry in _data.entries)
        if (!left.contains(entry.key)) entry.key: entry.value,
    };
  }

  // The key that [written] is as the key of a rule.
  static String _keyOf(String written) => PathPattern.parse(written).dotted;

  /// Mutable copy of the data.
  Map<String, Object?> toMap() => Map<String, Object?>.of(_data);

  /// The data as JSON, for `Response.json(request.validated())`.
  Map<String, Object?> toJson() => toMap();

  /// The value of [field] as its declared type [T], converted as the typed
  /// accessors do (`int` from `'42'`, `bool` from `'1'`, `DateTime` from a
  /// date string, ...). Null only when [T] is nullable, and the value is
  /// missing, null, an empty text, or one that such a type cannot hold. Where
  /// [T] is any other type, `UploadedFile?` or `List<Object?>?`, a value that
  /// is none is a [StateError] too.
  ///
  /// Where a value of any type is asked for, as in a map literal, Dart takes
  /// `Object?` for [T] and the value comes as it was sent. Name the type
  /// there: `{'age': data.field<int>(age)}`.
  ///
  /// Where [T] is not nullable, a value the rules let through but it cannot
  /// hold (a `Field<int>` whose rules do not include `integer`) is a
  /// [StateError] naming the field, the declared type and the value, so the
  /// mismatch between the field's type and its rules shows in development,
  /// not as a cast error.
  T field<T>(Field<T> field) {
    final raw = get(field);
    final nullable = null is T;
    if (raw == null) {
      if (nullable) {
        return null as T;
      }
      throw StateError(
        'Validated attribute [$field] (Field<$T>) is missing or null; '
        'declare it Field<$T?> or make it required.',
      );
    }
    final converted = _convert(_base<T>(), raw);
    if (converted is T) {
      return converted;
    }
    if (nullable && _isEmpty(raw)) {
      return null as T;
    }
    throw StateError(
      'Validated attribute [$field] is declared Field<$T> but holds '
      '${_described(raw)}; add the rule that guarantees $T, or change the '
      'field type.',
    );
  }

  static Object? _convert(_Kind kind, Object raw) => switch (kind) {
    _Kind.string => phpTextOfInput(raw),
    _Kind.integer => _asInt(raw),
    _Kind.float => _asNum(raw)?.toDouble(),
    _Kind.number => _asNum(raw),
    _Kind.boolean => BooleanRule.asBool(raw),
    _Kind.dateTime => parseDate(raw),
    _Kind.data => switch (raw) {
      Map<String, Object?>() => ValidatedData(raw),
      Map<Object?, Object?>() => ValidatedData(
        raw.map((k, v) => MapEntry('$k', v)),
      ),
      _ => null,
    },
    _Kind.other => raw,
  };

  // Never the value itself: it is user input (a password or a token on a
  // misdeclared field) and the error reaches the log. Its runtime type, and a
  // string's length, are enough to see the mismatch.
  static String _described(Object raw) =>
      'a ${raw.runtimeType}'
      '${raw is String ? ' of length ${raw.length}' : ''}';

  static _Kind _base<T>() {
    bool isType<B>() => T == B || _typeOf<T>() == _typeOf<B?>();
    if (isType<String>()) return _Kind.string;
    if (isType<int>()) return _Kind.integer;
    if (isType<double>()) return _Kind.float;
    if (isType<num>()) return _Kind.number;
    if (isType<bool>()) return _Kind.boolean;
    if (isType<DateTime>()) return _Kind.dateTime;
    if (isType<ValidatedData>()) return _Kind.data;
    return _Kind.other;
  }

  // What a rule let through by the text that PHP writes for it (`in:0,1`
  // takes `true` and `1.0`) reads as PHP's cast of it.

  static int? _asInt(Object? value) =>
      value is bool ? (value ? 1 : 0) : IntegerRule.asInt(value);

  static num? _asNum(Object? value) =>
      value is bool ? (value ? 1 : 0) : NumericRule.asNum(value);

  static String _asText(Object? value) => phpTextOfInput(value) ?? '$value';

  T _require<T>(
    String path,
    T? Function(Object? value) convert, {
    String expected = 'string',
  }) {
    final raw = get(path);
    if (raw == null) {
      throw StateError('Validated attribute [$path] is missing.');
    }
    final converted = convert(raw);
    if (converted == null) {
      throw StateError('Validated attribute [$path] is not a valid $expected.');
    }
    return converted;
  }
}

/// The conversions of [ValidatedData.field].
enum _Kind { string, integer, float, number, boolean, dateTime, data, other }

Type _typeOf<T>() => T;
