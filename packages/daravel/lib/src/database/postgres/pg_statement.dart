import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' show sha256;
import 'package:meta/meta.dart' show visibleForTesting;
import 'package:postgres/postgres.dart' as pg;

import '../column_rows.dart';
import '../query/transaction_effect.dart';
import '../query_executor.dart' show SqlDialect;
import '../result_buffer.dart';
import '../row_buffer.dart';
import '../statement_cache.dart';
import 'pg_alarm.dart' show pgNow;
import 'pg_kept_types.dart';
import 'pg_plain_write.dart';
import 'pg_session_state.dart';
import 'pg_shared_reads.dart';

/// The columns of a result, as a RowDescription message gives them.
final class PgColumns {
  PgColumns._(this._description, this.names, this.kinds, this.oids);

  /// Reads the body `bytes[start..end)` of a RowDescription. Throws a
  /// [FormatException] when it is broken.
  factory PgColumns.read(Uint8List bytes, int start, int end) {
    final body = Uint8List.fromList(Uint8List.sublistView(bytes, start, end));
    final data = ByteData.sublistView(body);
    if (body.length < 2) {
      throw const FormatException('A row description without its length.');
    }
    final count = data.getUint16(0);
    final names = List<String>.filled(count, '');
    final kinds = Uint8List(count);
    final oids = List<int>.filled(count, 0);
    var at = 2;
    for (var i = 0; i < count; i++) {
      final nameEnd = body.indexOf(0, at);
      // After the name: table (4), attribute (2), type (4), size (2),
      // modifier (4), format (2).
      if (nameEnd < 0 || nameEnd + 19 > body.length) {
        throw const FormatException('A row description that ends too early.');
      }
      names[i] = const Utf8Decoder(allowMalformed: true)
          .convert(body, at, nameEnd);
      oids[i] = data.getUint32(nameEnd + 7);
      final binary = data.getUint16(nameEnd + 17) == 1;
      kinds[i] = binary ? _kindOf(oids[i]) : CellKind.text;
      at = nameEnd + 19;
    }
    if (at != body.length) {
      throw const FormatException('A row description that is too long.');
    }
    return PgColumns._(data, names, kinds, oids);
  }

  final ByteData _description;

  /// The columns for rows that are read by position, or null when two of them
  /// have one name.
  late final ColumnTable? table = names.toSet().length == names.length
      ? ColumnTable(names, kinds)
      : null;

  /// The names, twice where the statement gives one twice.
  final List<String> names;

  /// How each is read ([CellKind]); [CellKind.boxed] goes through the codecs
  /// of `package:postgres`.
  final Uint8List kinds;

  /// The `pg_type` of each.
  final List<int> oids;

  /// Whether the RowDescription `data[start..end)` is that of these columns.
  bool isSame(ByteData data, int start, int end) {
    final known = _description;
    final length = known.lengthInBytes;
    if (end - start != length) {
      return false;
    }
    var i = 0;
    for (; i + 8 <= length; i += 8) {
      if (known.getInt64(i, Endian.little) !=
          data.getInt64(start + i, Endian.little)) {
        return false;
      }
    }
    for (; i < length; i++) {
      if (known.getUint8(i) != data.getUint8(start + i)) {
        return false;
      }
    }
    return true;
  }

  static int _kindOf(int oid) => switch (oid) {
    20 => CellKind.int64Be,
    23 => CellKind.int32Be,
    21 => CellKind.int16Be,
    // text, varchar, bpchar, name.
    25 || 1043 || 1042 || 19 => CellKind.text,
    16 => CellKind.boolean,
    701 => CellKind.float64Be,
    700 => CellKind.float32Be,
    17 => CellKind.bytes,
    1082 => CellKind.pgDate,
    1114 => CellKind.pgTimestamp,
    1184 => CellKind.pgTimestampTz,
    _ => CellKind.boxed,
  };

  /// The bytes a value of [kind] has, 0 when that is not fixed.
  static int widthOf(int kind) => switch (kind) {
    CellKind.boolean => 1,
    CellKind.int16Be => 2,
    CellKind.int32Be || CellKind.float32Be || CellKind.pgDate => 4,
    CellKind.int64Be ||
    CellKind.float64Be ||
    CellKind.pgTimestamp ||
    CellKind.pgTimestampTz => 8,
    _ => 0,
  };
}

/// What is worked out from the text of a statement once.
final class PgStatement {
  /// For [sql].
  PgStatement(this.sql)
    : hints = scanSessionHints(sql),
      hasStar = sql.contains('*') {
    if (sql.contains('\x00')) {
      throw pg.PgException('The statement holds a NUL character.');
    }
  }

  /// For [sql] that the client itself sends in front of another statement: a
  /// fixed text that leaves nothing behind in the session, whatever it calls.
  PgStatement.ofWire(this.sql) : hints = SqlSessionHints.none, hasStar = false;

  /// The text.
  final String sql;

  /// Its name on the server, for a connection that keeps it. Made from the
  /// text, so that one name never stands for two statements, whoever else
  /// prepares on the same backend.
  late final String name = 'daravel_${sha256.convert(text)}'.substring(0, 48);

  /// [name] with a zero after it.
  late final Uint8List nameText = Uint8List(name.length + 1)
    ..setAll(0, name.codeUnits);

  /// What it may do to the session.
  final SqlSessionHints hints;

  /// Whether it may be a `SELECT *` or `RETURNING *`: one whose columns change
  /// when somebody adds one to the table, which ends what was prepared.
  final bool hasStar;

  /// [sql] in UTF-8 with a zero after it.
  late final Uint8List text = () {
    final units = utf8.encode(sql);
    return Uint8List(units.length + 1)..setAll(0, units);
  }();

  /// How often it ran.
  int uses = 0;

  /// How much its last `ResultBuffer` needed, for the next one.
  final RowBufferSize size = RowBufferSize();

  /// What it can do to a transaction, when it is sent with the simple protocol
  /// and may be a script, and when not.
  late final TransactionEffect effectAsScript = TransactionEffect.of(
    sql,
    SqlDialect.postgres,
    isScript: true,
  );
  late final TransactionEffect effect = TransactionEffect.of(
    sql,
    SqlDialect.postgres,
    isScript: false,
  );

  /// Whether it may share a connection with others, as its text says.
  late final bool isRead = isPlainRead(sql);

  /// What one plan for any values is good for; null for most statements.
  late final PgPlainWrite? plainWrite = PgPlainWrite.of(sql);

  /// What its runs were like, kept only while reads share connections.
  final PgReadHistory history = PgReadHistory();

  /// The types its parameters had when a connection prepared it by name the
  /// last time; null as long as none has. For [pgMayKeep], so that the next
  /// connection does not prepare one that will not do.
  List<int>? types;

  /// Whether it is never kept: its text holds a date such as `'today'`
  /// ([pgHasMoment]).
  late final bool hasMoment = pgHasMoment(sql);

  /// Whether it is never kept: it names a parameter twice ([pgNamesTwice]).
  late final bool namesTwice = pgNamesTwice(sql);

  /// Whether a transaction keeps nothing after it ([pgMayRename]).
  late final bool mayRename = pgMayRename(sql);

  /// The columns it gave the last time: the same object while the server
  /// describes them the same.
  PgColumns? columns;
}

/// The statements the connections of a pool have run lately.
final class PgStatements {
  /// Keeps those of the last [size] texts, and up to as many older ones.
  PgStatements([int size = 256]) : _known = StatementCache(size: size);

  /// Goes up when a table may have changed: what a connection prepared before
  /// is prepared again. A change made by another process is found out by the
  /// error of the first statement that meets it, or by nothing ([now]).
  int get generation => _generation;
  int _generation = 0;

  /// The [generation] that began because a table may have changed, not for its
  /// age.
  int _changed = 0;

  /// A table may have changed.
  void changed() => _changed = ++_generation;

  /// Whether a statement prepared in [prepared] is still good for one that
  /// takes all since [since]: the [generation] of now, or in a transaction the
  /// one in which it began to use what is kept.
  bool isGood(int prepared, int since) =>
      prepared >= since && prepared >= _changed;

  /// When [generation] went up for its age, as [pgNow] counts.
  int _since = pgNow();

  /// The [generation], and another one when this one is a minute old.
  ///
  /// Another process can change a table so that a kept statement goes on
  /// without an error, and wrongly: it creates one that hides it in the
  /// `search_path`, or makes a `timestamp` a `date`, with which the statement
  /// still compares the time of day. The server says nothing of either, and a
  /// connection can live for hours. To prepare a statement once a minute costs
  /// next to nothing.
  int now() {
    final now = pgNow();
    if (now - _since >= (debugMaxAge?.inMicroseconds ?? _maxAge)) {
      _since = now;
      _generation++;
    }
    return _generation;
  }

  static const int _maxAge = 60 * 1000000;

  /// For a test that cannot wait for a minute.
  @visibleForTesting
  static Duration? debugMaxAge;

  /// The way to the server and back.
  final PgRoundTrip roundTrip = PgRoundTrip();

  /// How many reads may be cancelled for others.
  final PgCancelBudget cancels = PgCancelBudget();

  final StatementCache<PgStatement> _known;

  /// The statement with the text [sql].
  PgStatement of(String sql) => _known[sql] ??= PgStatement(sql);
}
