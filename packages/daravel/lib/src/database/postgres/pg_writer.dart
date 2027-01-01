import 'dart:convert';
import 'dart:typed_data';

import 'package:postgres/postgres.dart' as pg;

import '../postgres_infinity.dart';
import 'pg_client.dart';

/// Writes the messages of a client into one buffer, which all connections of
/// the isolate share: a batch is written and sent without a pause between.
final class PgWriter {
  Uint8List _bytes = Uint8List(_usual);
  int _at = 0;

  static const int _usual = 64 * 1024;

  /// The most parameters a Bind message can count.
  static const int maxParameters = 65535;

  /// The most bytes PostgreSQL takes in one message.
  static const int _maxLength = 0x3fffffff;

  static const Utf8Encoder _utf8 = Utf8Encoder();

  static final pg.CodecContext _context = pg.CodecContext.withDefaults(
    typeRegistry: postgresTypes,
  );

  /// Forgets what was written, and a buffer that one big batch made big.
  void clear() {
    _at = 0;
    if (_bytes.length > 1024 * 1024) {
      _bytes = Uint8List(_usual);
    }
  }

  /// How much is written, for [goBack].
  int get length => _at;

  /// Forgets what was written after [length].
  void goBack(int length) => _at = length;

  /// What was written, in a list of its own: `dart:io` copies a view of a
  /// larger one before it sends it, and sends this as it is.
  Uint8List get written => _bytes.sublist(0, _at);

  void _room(int length) {
    if (_at + length <= _bytes.length) {
      return;
    }
    var size = _bytes.length * 2;
    while (size < _at + length) {
      size *= 2;
    }
    _bytes = Uint8List(size)..setRange(0, _at, _bytes);
  }

  void _int16(int value) {
    final bytes = _bytes;
    final at = _at;
    bytes[at] = value >> 8;
    bytes[at + 1] = value;
    _at = at + 2;
  }

  void _int32(int value) {
    _putInt32(_at, value);
    _at += 4;
  }

  void _putInt32(int at, int value) {
    final bytes = _bytes;
    bytes[at] = value >> 24;
    bytes[at + 1] = value >> 16;
    bytes[at + 2] = value >> 8;
    bytes[at + 3] = value;
  }

  void _raw(Uint8List bytes) {
    _room(bytes.length);
    _bytes.setRange(_at, _at + bytes.length, bytes);
    _at += bytes.length;
  }

  void _zero() {
    _room(1);
    _bytes[_at++] = 0;
  }

  /// [text] in UTF-8.
  void _text(String text) {
    final length = text.length;
    _room(length);
    final bytes = _bytes;
    final start = _at;
    for (var i = 0; i < length; i++) {
      final unit = text.codeUnitAt(i);
      if (unit > 0x7f) {
        _raw(_utf8.convert(text));
        return;
      }
      bytes[start + i] = unit;
    }
    _at = start + length;
  }

  /// Starts a message of [type]; [_end] with what this gives writes its
  /// length.
  int _begin(int type) {
    _room(16);
    _bytes[_at++] = type;
    _at += 4;
    return _at - 4;
  }

  void _end(int lengthAt) {
    if (_at - lengthAt > _maxLength) {
      throw pg.PgException(
        'The statement with its values is larger than the 1 GB that '
        'PostgreSQL takes.',
      );
    }
    _putInt32(lengthAt, _at - lengthAt);
  }

  /// The message that opens a session.
  void startup(Map<String, String> settings) {
    _room(8);
    final start = _at;
    _at += 4;
    _int32(3 << 16);
    for (final MapEntry(:key, :value) in settings.entries) {
      if (value.contains('\x00')) {
        throw pg.PgException('The $key of the connection holds a NUL.');
      }
      _text(key);
      _zero();
      _text(value);
      _zero();
    }
    _zero();
    _putInt32(start, _at - start);
  }

  /// PasswordMessage, or a step of SASL, with [body].
  void password(Uint8List body) {
    final at = _begin(0x70);
    _raw(body);
    _end(at);
  }

  /// Query: the simple protocol, for [text] with its zero.
  void query(Uint8List text) {
    final at = _begin(0x51);
    _raw(text);
    _end(at);
  }

  /// Close, for the prepared statement [name].
  void closeStatement(String name) {
    final at = _begin(0x43);
    _bytes[_at++] = 0x53;
    _text(name);
    _zero();
    _end(at);
  }

  /// Parse, for [text] with its zero, prepared as [name].
  void parse(String name, Uint8List text, List<Object?> parameters) {
    final at = _begin(0x50);
    _text(name);
    _zero();
    _raw(text);
    _room(2 + 4 * parameters.length);
    // The types only when one is not left to the server.
    var typed = false;
    for (var i = 0; i < parameters.length && !typed; i++) {
      typed = isTyped(parameters[i]);
    }
    _int16(typed ? parameters.length : 0);
    if (typed) {
      for (final value in parameters) {
        _int32(switch (value) {
          pg.TypedValue() => value.type.oid ?? 0,
          _Encoded(:final type?) => type,
          _ => 0,
        });
      }
    }
    _end(at);
  }

  /// Bind, for the statement with the name [name] and its zero, with every
  /// result column in binary.
  void bind(Uint8List name, List<Object?> parameters) {
    final at = _begin(0x42);
    _bytes[_at++] = 0; // The unnamed portal.
    _raw(name);
    final count = parameters.length;
    _room(4 + 2 * count);
    // A format for each, all text until one is not.
    final formats = _at + 2;
    _int16(count);
    final bytes = _bytes;
    for (var at = formats; at < formats + 2 * count; at++) {
      bytes[at] = 0;
    }
    _at = formats + 2 * count;
    _room(2);
    _int16(count);
    for (var i = 0; i < count; i++) {
      _room(4);
      final lengthAt = _at;
      _at += 4;
      final value = parameters[i];
      if (value == null) {
        _putInt32(lengthAt, -1);
        continue;
      }
      if (value is String) {
        _text(value);
      } else if (value is int) {
        _text(value.toString());
      } else {
        final encoded = value is _Encoded ? value : _Encoded.of(value);
        final bytes = encoded.bytes;
        if (bytes == null) {
          _putInt32(lengthAt, -1);
          continue;
        }
        if (encoded.isBinary) {
          _bytes[formats + 2 * i + 1] = 1;
        }
        _raw(bytes);
      }
      if (_at - lengthAt > _maxLength) {
        throw pg.PgException('A value is larger than PostgreSQL takes.');
      }
      _putInt32(lengthAt, _at - lengthAt - 4);
    }
    _room(4);
    _int16(1);
    _int16(1);
    _end(at);
  }

  /// Describe, for the prepared statement with the name [name] and its zero:
  /// the types of its parameters, then its columns, always as if in text.
  void describeStatement(Uint8List name) {
    final at = _begin(0x44);
    _bytes[_at++] = 0x53;
    _raw(name);
    _end(at);
  }

  /// Execute, every row, then Close of the portal: inside a transaction it
  /// would keep its snapshot and memory until the next statement.
  void execute() => _raw(_execute);
  static final Uint8List _execute = Uint8List.sublistView(
    _executeAndSync,
    0,
    _executeAndSync.length - 5,
  );

  /// Describe, for the portal that was bound, then [executeAndSync].
  void describeExecuteAndSync() => _raw(_describeExecuteAndSync);
  static final Uint8List _describeExecuteAndSync = Uint8List.fromList([
    ...const [0x44, 0, 0, 0, 6, 0x50, 0],
    ..._executeAndSync,
  ]);

  /// [execute], then Sync.
  void executeAndSync() => _raw(_executeAndSync);
  static final Uint8List _executeAndSync = Uint8List.fromList(const [
    ...[0x45, 0, 0, 0, 9, 0, 0, 0, 0, 0],
    ...[0x43, 0, 0, 0, 6, 0x50, 0],
    ...[0x53, 0, 0, 0, 4],
  ]);

  /// Closes the portal without a name, which need not be there: the server
  /// says so, and does nothing.
  void closePortal() => _raw(_closePortal);
  static final Uint8List _closePortal = Uint8List.fromList(
    const [0x43, 0, 0, 0, 6, 0x50, 0], //
  );

  /// Terminate.
  void terminate() => _raw(Uint8List.fromList(const [0x58, 0, 0, 0, 4]));

  /// The bindings of a statement as [parse] and [bind] take them; the list
  /// itself when nothing has to change.
  static List<Object?> parametersOf(List<Object?> bindings) {
    if (bindings.length > maxParameters) {
      throw pg.PgException(
        'The statement has ${bindings.length} bindings; PostgreSQL takes '
        '$maxParameters at most.',
      );
    }
    for (var i = 0; i < bindings.length; i++) {
      final value = bindings[i];
      if (value != null && value is! String && value is! int) {
        return pgParameters(bindings);
      }
    }
    return bindings;
  }

  /// [parametersOf] a statement that is not written at once, or perhaps once
  /// more: what it is given now stays, whatever its caller does with the list
  /// or with what a value holds. Code that belongs to a value (`toJson`) runs
  /// here, in the call, and so does the error of one that cannot be sent.
  /// [parameters] are what [parametersOf] gave, if it was asked already.
  static List<Object?> frozen(
    List<Object?> bindings, [
    List<Object?>? parameters,
  ]) {
    final count = bindings.length;
    if (count == 0) {
      return const <Object?>[];
    }
    if (parameters == null || identical(parameters, bindings)) {
      // Mostly texts and integers: in one pass, for each query that waits comes
      // this way.
      final own = List<Object?>.filled(count, null);
      var i = 0;
      for (; i < count; i++) {
        final value = bindings[i];
        if (value != null && value is! String && value is! int) {
          break;
        }
        own[i] = value;
      }
      if (i == count && count <= maxParameters) {
        return own;
      }
      parameters = parametersOf(bindings);
    }
    for (var i = 0; i < parameters.length; i++) {
      final value = parameters[i];
      if (value != null &&
          value is! String &&
          value is! num &&
          value is! bool &&
          value is! _Encoded) {
        parameters[i] = _Encoded.of(value, mayWait: true);
      }
    }
    return parameters;
  }

  /// Whether [value], one of [parametersOf], says which type it has.
  static bool isTyped(Object? value) =>
      value is pg.TypedValue || value is _Encoded && value.type != null;
}

/// A value as it is sent.
final class _Encoded {
  _Encoded._(this.bytes, this.type, {required this.isBinary});

  /// [value], not null; with [mayWait] its bytes are nobody else's.
  factory _Encoded.of(Object value, {bool mayWait = false}) {
    final pg.TypedValue<Object> typed = value is pg.TypedValue<Object>
        ? value
        : pg.TypedValue(pg.Type.unspecified, value);
    final encoded = typed.isSqlNull
        ? null
        : postgresTypes.encode(typed, PgWriter._context);
    if (encoded is Future) {
      throw UnsupportedError('A codec that needs to wait.');
    }
    final bytes = encoded?.bytes;
    return _Encoded._(
      // The bytes of a bytea are those of its caller.
      mayWait && bytes != null && identical(bytes, typed.value)
          ? Uint8List.fromList(bytes)
          : bytes,
      identical(value, typed) ? typed.type.oid ?? 0 : null,
      isBinary: encoded?.isBinary ?? false,
    );
  }

  /// Null for NULL.
  final Uint8List? bytes;

  /// The `pg_type` it was given, 0 for one without a number; null when its
  /// type is left to the server.
  final int? type;
  final bool isBinary;
}
