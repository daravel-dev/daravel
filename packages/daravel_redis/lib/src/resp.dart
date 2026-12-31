import 'dart:convert';
import 'dart:typed_data';

import 'package:daravel/daravel.dart' show CacheUnreachableException;

import 'wire.dart';

/// An error reply (`-ERR ...`, RESP3 `!`): the command reached the server
/// and was refused.
final class RedisCommandException implements Exception {
  /// Redis answered with an error [message].
  const RedisCommandException(this.message);

  /// The server's message, starting with its code (`ERR`, `NOSCRIPT`,
  /// `WRONGTYPE`, ...).
  final String message;

  /// The first word of [message].
  String get code {
    final space = message.indexOf(' ');
    return space < 0 ? message : message.substring(0, space);
  }

  @override
  String toString() => 'RedisCommandException: $message';
}

/// An error reply that is about the server and not about the command: it
/// cannot serve it now, whatever is asked. The command did not run.
///
/// - `LOADING`: it reads its data set after a restart. Only time helps; the
///   connection is kept.
/// - `READONLY`, `MASTERDOWN` ([fromReplica]): it is a replica, which takes
///   no writes, or none that serves data while its master is away. After a
///   failover the address may lead to the new master by now, so the client
///   connects again and sends the command once more.
/// - `CLUSTERDOWN`: the cluster does not serve the key's slot, or none. The
///   client reads its slot map again for the next command.
///
/// For a cache it is the outage a lost connection is
/// ([CacheUnreachableException]): a read is a miss, `remember` computes, a
/// strict read, a write and a lock throw this.
final class RedisUnavailableException extends RedisCommandException
    implements CacheUnreachableException {
  /// The server cannot serve commands now: [message]; [code] when the
  /// message does not start with it (an error inside a script).
  const RedisUnavailableException(super.message, {this._code});

  final String? _code;

  @override
  String get code => _code ?? super.code;

  /// Whether the server says that it is a replica.
  bool get fromReplica => code == 'READONLY' || code == 'MASTERDOWN';

  @override
  String toString() => 'RedisUnavailableException: $message';

  /// The exception of the error reply [message]: this one, or a plain
  /// [RedisCommandException] when the command was refused for what it is.
  static RedisCommandException ofReply(String message) {
    final error = RedisCommandException(message);
    return switch (error.code) {
      'LOADING' ||
      'READONLY' ||
      'MASTERDOWN' ||
      'CLUSTERDOWN' => RedisUnavailableException(message),
      // Before Redis 7 a script that a replica stopped at its first write.
      'ERR'
          when message.startsWith('ERR Error running script') &&
              message.contains(" -READONLY You can't write") =>
        RedisUnavailableException(message, code: 'READONLY'),
      _ => error,
    };
  }
}

/// The connection failed, closed, or a command timed out: whether the
/// command ran is unknown.
final class RedisConnectionException implements CacheUnreachableException {
  /// The connection failed: [message].
  const RedisConnectionException(this.message);

  /// What failed.
  final String message;

  @override
  String toString() => 'RedisConnectionException: $message';
}

/// Too many commands are waiting for replies on one connection
/// (`REDIS_MAX_IN_FLIGHT`): refused at once instead of queueing without
/// bound.
final class RedisOverloadedException extends RedisConnectionException {
  /// Too many commands are waiting for the connection.
  const RedisOverloadedException(super.message);
}

/// A RESP3 push (`>`): a Pub/Sub message or an invalidation.
final class RespPush {
  /// A RESP3 push of [items].
  const RespPush(this.items);

  /// The pushed values.
  final List<Object?> items;
}

/// The server's reply to a refused command, as a value of a pipeline.
final class RespError {
  /// A RESP error [message].
  const RespError(this.message);

  /// The error text.
  final String message;
}

/// Encodes one command as a RESP array of bulk strings. [args] are strings,
/// numbers or raw bytes (`List<int>`).
Uint8List encodeCommand(List<Object?> args) =>
    (CommandBuffer()..add(RedisArgs.of(args, atOnce: true))).take();

/// A streaming RESP2 and RESP3 decoder: [add] chunks as they arrive, and
/// each complete value goes to [onValue] (an error reply as [RespError],
/// a push as [RespPush]). Bulk strings decode as UTF-8.
///
/// Every byte is read once: a value that is not complete keeps what was
/// decoded of it, and goes on with the next chunk. A chunk that ends with a
/// value is read where it lies and not copied.
///
/// It refuses what no well-behaved server sends: bulk strings and lines over
/// [maxBulkBytes], aggregates over [maxElements] or nested deeper than
/// [maxDepth], so a broken or hostile server cannot exhaust memory.
final class RespDecoder {
  /// A decoder calling [onValue] for each reply, within the given limits.
  RespDecoder(
    this.onValue, {
    this.maxBulkBytes = 512 * 1024 * 1024,
    this.maxElements = 10000000,
    this.maxDepth = 32,
  });

  /// Receives each decoded reply.
  final void Function(Object? value) onValue;

  /// The largest bulk string accepted.
  final int maxBulkBytes;

  /// The most elements of an aggregate.
  final int maxElements;

  /// The deepest nesting accepted.
  final int maxDepth;

  /// What is read: a chunk itself, or the start of a value and what came
  /// after it.
  Uint8List _buffer = Uint8List(0);
  int _offset = 0;
  int _length = 0;

  /// Whether [_buffer] is this decoder's own, and can take more bytes.
  bool _own = false;

  /// How many bytes from [_offset] the next item needs at least.
  int _needed = 1;

  /// How far from [_offset] the line there was searched for its end.
  int _searched = 0;

  /// The innermost aggregate that waits for more items.
  _Aggregate? _open;
  int _depth = 0;

  /// Reads [chunk] and emits every value it completes. Throws
  /// [FormatException] on a malformed stream (the connection must close).
  void add(List<int> chunk) {
    if (_offset == _length) {
      _buffer = chunk is Uint8List ? chunk : Uint8List.fromList(chunk);
      _own = false;
      _offset = 0;
      _length = _buffer.length;
    } else {
      _append(chunk);
    }
    while (_length - _offset >= _needed) {
      final item = _item();
      if (identical(item, _incomplete)) {
        break;
      }
      _needed = 1;
      _searched = 0;
      if (!identical(item, _opened)) {
        _give(item);
      }
    }
    if (_offset == _length) {
      // Neither the caller's chunk nor a large buffer is kept.
      _buffer = _empty;
      _own = false;
      _offset = _length = 0;
    } else if (!_own) {
      _move(_length - _offset);
    }
  }

  static final Uint8List _empty = Uint8List(0);

  /// Ends the aggregates that [item] completes, and emits the value when it
  /// is no part of one.
  void _give(Object? item) {
    var value = item;
    while (true) {
      final open = _open;
      if (open == null) {
        onValue(value);
        return;
      }
      open.add(value);
      if (--open.left > 0) {
        return;
      }
      _open = open.outer;
      _depth--;
      if (open.type == 0x7C) {
        return; // An attribute: the value it is about comes next.
      }
      value = open.value;
    }
  }

  void _append(List<int> chunk) {
    final length = _length - _offset + chunk.length;
    if (!_own || _length + chunk.length > _buffer.length) {
      _move(length);
    }
    _buffer.setRange(_length, _length + chunk.length, chunk);
    _length += chunk.length;
  }

  /// Moves what is not read yet to a buffer of this decoder's own with room
  /// for [length] bytes, and for all of a bulk string that is on its way
  /// once a part of it has shown that it comes.
  void _move(int length) {
    var room = length < 2048 ? 4096 : length * 2;
    if (_needed > length && _needed < room) {
      room = _needed;
    }
    final own = room <= _buffer.length && _own ? _buffer : Uint8List(room);
    own.setRange(0, _length - _offset, _buffer, _offset);
    _buffer = own;
    _own = true;
    _length -= _offset;
    _offset = 0;
  }

  static const Object _incomplete = _Mark('incomplete');
  static const Object _opened = _Mark('opened');

  /// Where the line that starts at [_offset] ends (its CR), or -1 when that
  /// has not come yet.
  int _lineEnd() {
    final buffer = _buffer;
    final last = _length - 1;
    for (var i = _offset + (_searched > 1 ? _searched : 1); i < last; i++) {
      if (buffer[i] == 13 && buffer[i + 1] == 10) {
        return i;
      }
    }
    _searched = last - _offset;
    if (_searched > maxBulkBytes) {
      throw FormatException('RESP line of $_searched bytes refused.');
    }
    _needed = _length - _offset + 1;
    return -1;
  }

  /// The number of the line at [_offset], whose end is at [end].
  int _number(int end) {
    final buffer = _buffer;
    var i = _offset + 1;
    final negative = i < end && buffer[i] == 0x2D;
    if (negative) {
      i++;
    }
    final digits = end - i;
    if (digits > 0 && digits <= 18) {
      var number = 0;
      for (; i < end; i++) {
        final digit = buffer[i] ^ 0x30;
        if (digit > 9) {
          break;
        }
        number = number * 10 + digit;
      }
      if (i == end) {
        return negative ? -number : number;
      }
    }
    final text = _text(_offset + 1, end);
    return int.tryParse(text) ??
        (throw FormatException('Invalid RESP integer [$text].'));
  }

  String _text(int start, int end) =>
      const Utf8Decoder(allowMalformed: true).convert(_buffer, start, end);

  /// The item at [_offset], which it moves behind it: a value, [_opened] for
  /// an aggregate whose items come next, or [_incomplete], and then nothing
  /// is read.
  Object? _item() {
    if (_depth > maxDepth) {
      throw const FormatException('RESP value nested too deeply.');
    }
    final buffer = _buffer;
    final start = _offset;
    final type = buffer[start];
    final end = _lineEnd();
    if (end < 0) {
      return _incomplete;
    }
    switch (type) {
      case 0x24: // $ bulk string
        return _bulk(end);
      case 0x3A: // : integer
        final number = _number(end);
        _offset = end + 2;
        return number;
      case 0x2B: // + simple string
        _offset = end + 2;
        return end == start + 3 &&
                buffer[start + 1] == 0x4F &&
                buffer[start + 2] == 0x4B
            ? 'OK'
            : _text(start + 1, end);
      case 0x2D: // - error
        _offset = end + 2;
        return RespError(_text(start + 1, end));
      case 0x2A || 0x7E || 0x3E || 0x25 || 0x7C: // * ~ > % |
        final count = _number(end);
        _offset = end + 2;
        if (count > maxElements) {
          throw FormatException('RESP aggregate of $count elements refused.');
        }
        if (count < 0 && type == 0x2A) {
          return null;
        }
        final aggregate = _Aggregate(
          type,
          type == 0x25 || type == 0x7C ? count * 2 : count,
          _open,
        );
        if (count > 0) {
          _open = aggregate;
          _depth++;
          return _opened;
        }
        return type == 0x7C ? _opened : aggregate.value;
      case 0x5F: // _ null
        _offset = end + 2;
        return null;
      case 0x2C: // , double
        _offset = end + 2;
        return double.tryParse(
              _text(start + 1, end).replaceAll('inf', 'Infinity'),
            ) ??
            double.nan;
      case 0x23: // # boolean
        _offset = end + 2;
        return end == start + 2 && buffer[start + 1] == 0x74;
      case 0x21: // ! bulk error
        final text = _bulk(end);
        return identical(text, _incomplete)
            ? text
            : RespError(text as String? ?? '');
      case 0x3D: // = verbatim string: "txt:" then the text
        final text = _bulk(end);
        return identical(text, _incomplete)
            ? text
            : switch (text as String? ?? '') {
                final text when text.length >= 4 => text.substring(4),
                final text => text,
              };
      case 0x28: // ( big number
        _offset = end + 2;
        final text = _text(start + 1, end);
        return BigInt.tryParse(text) ?? text;
    }
    throw FormatException('Unknown RESP type [${String.fromCharCode(type)}].');
  }

  /// The text whose size is in the line that ends at [end].
  Object? _bulk(int end) {
    final size = _number(end);
    if (size < 0) {
      _offset = end + 2;
      return null;
    }
    if (size > maxBulkBytes) {
      throw FormatException('RESP bulk string of $size bytes refused.');
    }
    final from = end + 2;
    final to = from + size;
    if (_length < to + 2) {
      _needed = to + 2 - _offset;
      // The line is read again then, and not searched past its end.
      _searched = 0;
      return _incomplete;
    }
    if (_buffer[to] != 13 || _buffer[to + 1] != 10) {
      // Out of step: what comes next would be read as other replies.
      throw const FormatException('RESP bulk string without its end.');
    }
    _offset = to + 2;
    return _text(from, to);
  }
}

/// An aggregate whose items are on their way.
final class _Aggregate {
  _Aggregate(this.type, this.left, this.outer);

  /// Its first byte: `*`, `~`, `>`, `%` or `|`.
  final int type;

  /// How many items are missing (two for each entry of a map).
  int left;

  /// The one it is an item of.
  final _Aggregate? outer;

  final List<Object?> _items = [];

  void add(Object? item) {
    if (type != 0x7C) {
      _items.add(item);
    }
  }

  Object get value => switch (type) {
    0x25 => <Object?, Object?>{
      for (var i = 0; i + 1 < _items.length; i += 2) _items[i]: _items[i + 1],
    },
    0x3E => RespPush(_items),
    _ => _items,
  };
}

/// What [RespDecoder._item] returns when it has no value. Constants of the
/// same content are one object, hence the names.
final class _Mark {
  const _Mark(this.name);

  final String name;
}
