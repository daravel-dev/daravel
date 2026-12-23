import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' show sha256;

import '../result_buffer.dart';
import 'pg_session_state.dart';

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
    return PgColumns._(body, names, kinds, oids);
  }

  final Uint8List _description;

  /// The names, twice where the statement gives one twice.
  final List<String> names;

  /// How each is read ([CellKind]); [CellKind.boxed] goes through the codecs
  /// of `package:postgres`.
  final Uint8List kinds;

  /// The `pg_type` of each.
  final List<int> oids;

  /// Whether the RowDescription `bytes[start..end)` is that of these columns.
  bool isSame(Uint8List bytes, int start, int end) {
    final known = _description;
    if (end - start != known.length) {
      return false;
    }
    for (var i = 0; i < known.length; i++) {
      if (known[i] != bytes[start + i]) {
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
      hasStar = sql.contains('*');

  /// The text.
  final String sql;

  /// Its name on the server, for a connection that keeps it. Made from the
  /// text, so that one name never stands for two statements, whoever else
  /// prepares on the same backend.
  late final String name = 'daravel_${sha256.convert(text)}'.substring(0, 48);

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

  /// The columns it gave the last time: the same object while the server
  /// describes them the same.
  PgColumns? columns;
}

/// The statements the connections of a pool have run lately.
final class PgStatements {
  /// Keeps at most [_most].
  PgStatements([this._most = 512]);

  final int _most;

  /// Goes up when a table may have changed: what a connection prepared before
  /// is prepared again. A change made by another process is found out by the
  /// error of the first statement that meets it.
  int generation = 0;

  /// The longest text kept: a longer one is a list of values written out.
  static const int _longest = 8192;

  final Map<String, PgStatement> _known = <String, PgStatement>{};

  /// The statement with the text [sql].
  PgStatement of(String sql) {
    if (_known[sql] case final known?) {
      return known;
    }
    final made = PgStatement(sql);
    if (sql.length <= _longest) {
      if (_known.length >= _most) {
        // The older half, in the order they came: one that is still in use
        // comes back.
        _known.keys.take(_most ~/ 2).toList().forEach(_known.remove);
      }
      _known[sql] = made;
    }
    return made;
  }
}
