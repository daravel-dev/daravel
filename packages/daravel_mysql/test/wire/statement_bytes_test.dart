// Daravel's own (not part of mysql_dart).
// @dart=3.6

import 'dart:convert';
import 'dart:typed_data';

import 'package:daravel_mysql/src/wire/mysql_protocol.dart';
import 'package:daravel_mysql/src/wire/src/mysql_protocol/result_columns.dart';
import 'package:test/test.dart';

/// Length-encoded bytes, as the protocol has them.
List<int> _lenenc(List<int> bytes) => [
      if (bytes.length < 251)
        bytes.length
      else if (bytes.length < 65536) ...[
        0xfc,
        bytes.length & 0xff,
        bytes.length >> 8
      ] else ...[
        0xfd,
        bytes.length & 0xff,
        bytes.length >> 8 & 0xff,
        bytes.length >> 16
      ],
      ...bytes,
    ];

/// A column definition as a server sends it.
Uint8List _definition(String name, {int length = 80, int type = 0xfd}) =>
    Uint8List.fromList([
      for (final text in ['def', 'db', 't', 't', name, name])
        ..._lenenc(utf8.encode(text)),
      0x0c,
      ...[45, 0],
      ...[length & 0xff, length >> 8, 0, 0],
      type,
      ...[0, 0],
      0,
      ...[0, 0],
    ]);

void main() {
  group('the values of an execute', () {
    for (final (what, value) in [
      ('nothing', ''),
      ('one letter', 'a'),
      ('the last ASCII character', '\x7f'),
      ('a NUL', 'a\x00b'),
      ('the first other character', 'a\x80'),
      ('a last letter that is not ASCII', '${'x' * 40}é'),
      ('Chinese', '\u4e2d\u6587'),
      ('an emoji', 'ok \u{1f600}'),
      ('250 bytes', 'x' * 250),
      ('251 bytes', 'x' * 251),
      ('250 letters in 251 bytes', '${'x' * 249}é'),
      ('65,535 bytes', 'x' * 65535),
      ('65,536 bytes', 'x' * 65536),
    ]) {
      test('$what is its UTF-8', () {
        final packet = MySQLPacketCommStmtExecute(
          stmtID: 1,
          params: <dynamic>[value, 7, null, value],
          paramTypeCodes: Uint8List.fromList([
            mysqlColumnTypeVarString,
            mysqlColumnTypeTiny,
            mysqlColumnTypeVarString,
            mysqlColumnTypeVarString,
          ]),
          sendTypes: false,
        ).encode();
        final text = _lenenc(utf8.encode(value));
        expect(packet.sublist(10), [
          1 << 2, // The third is NULL.
          0,
          ...text,
          7,
          ...text,
        ]);
      });
    }
  });

  group('the columns of a statement', () {
    final first = _definition('id', length: 11);
    final second = _definition('a_column_of_some_length');

    /// Reads [definitions] out of one buffer, each at an odd place.
    ResultColumns? read(List<Uint8List> definitions, [ResultColumns? known]) {
      final buffer = BytesBuilder();
      final places = <(int, int)>[];
      for (final definition in definitions) {
        buffer.add([1, 2, 3, 4, 5]);
        places.add((buffer.length, buffer.length + definition.length));
        buffer.add(definition);
      }
      final bytes = buffer.takeBytes();
      final reader = ColumnsReader(known, definitions.length);
      ResultColumns? columns;
      for (final (start, end) in places) {
        columns = reader.add(bytes, start, end);
      }
      return columns;
    }

    test('are the same object while the server describes them the same', () {
      final known = read([first, second])!;
      expect(read([first, second], known), same(known));
    });

    test('are read anew when a single byte of them is different', () {
      // Eight lengths, as they are compared eight bytes at a time.
      for (var name = 16; name < 24; name++) {
        final second = _definition('x' * name);
        final known = read([first, second])!;
        // Not the lengths in it: with those the definition cannot be read.
        for (var at = second.length - 13 - name; at < second.length; at++) {
          if (at == second.length - 13) continue;
          final changed = Uint8List.fromList(second)..[at] ^= 1;
          final columns = read([first, changed], known)!;
          final reason = 'byte $at of ${second.length}';
          expect(columns, isNot(same(known)), reason: reason);
          expect(columns.packets, hasLength(2));
          expect(columns.packets.first.name, 'id');
        }
      }
    });

    test('are compared over the chunks they come in', () {
      final known = read([first, second])!;
      final reader = ColumnsReader(known, 2);
      expect(reader.add(first, 0, first.length), isNull);
      expect(reader.add(second, 0, second.length), same(known));

      final other = ColumnsReader(known, 2);
      expect(other.add(first, 0, first.length), isNull);
      final changed = _definition('a_column_of_some_lengtX');
      expect(other.add(changed, 0, changed.length), isNot(same(known)));
    });

    /// [definitions] as packets, the first behind that of their number.
    Uint8List packets(List<Uint8List> definitions, {int first = 2}) =>
        Uint8List.fromList([
          for (final (i, definition) in definitions.indexed) ...[
            ...[definition.length, definition.length >> 8, 0, first + i],
            ...definition,
          ],
        ]);

    test('are passed over together when they are those of the last time', () {
      // Eight lengths, as they are compared eight bytes at a time; and more
      // columns than a packet's place has numbers.
      for (final definitions in [
        for (var length = 16; length < 24; length++)
          [first, _definition('x' * length)],
        [first],
        List.filled(300, second),
      ]) {
        final known = read(definitions)!;
        final all = packets(definitions);
        for (final before in [0, 5]) {
          final buffer =
              Uint8List.fromList([...Uint8List(before), ...all, 5, 0, 0, 4]);
          final reader = ColumnsReader(known, definitions.length);
          expect(reader.pass(buffer, before), before + all.length);
          expect(reader.known, same(known));
          expect(reader.pass(buffer, before), before, reason: 'only once');
        }
        // Nothing behind them.
        final reader = ColumnsReader(known, definitions.length);
        expect(reader.pass(all, 0), all.length);
      }
    });

    test('are read one by one when a byte is another or is not there yet', () {
      for (var name = 16; name < 24; name++) {
        final definitions = [first, _definition('x' * name)];
        final known = read(definitions)!;
        final all = packets(definitions);
        for (var at = 0; at < all.length; at++) {
          final reason = 'byte $at of ${all.length}';
          final changed = Uint8List.fromList(all)..[at] ^= 1;
          expect(ColumnsReader(known, 2).pass(changed, 0), 0, reason: reason);
          final cut = Uint8List.sublistView(all, 0, at);
          expect(ColumnsReader(known, 2).pass(cut, 0), 0, reason: reason);
        }
        // What was not passed over is read as it would have been.
        final other = _definition('y' * name);
        final changed = packets([first, other]);
        final reader = ColumnsReader(known, 2);
        expect(reader.pass(changed, 0), 0);
        expect(reader.add(changed, 4, 4 + first.length), isNull);
        final columns =
            reader.add(changed, changed.length - other.length, changed.length)!;
        expect([for (final column in columns.packets) column.name],
            ['id', 'y' * name]);
      }
    });

    test('are not passed over when there are others, or some were read', () {
      final known = read([first, second])!;
      final all = packets([first, second]);
      expect(ColumnsReader(null, 2).pass(all, 0), 0);
      expect(ColumnsReader(known, 1).pass(all, 0), 0);
      expect(ColumnsReader(known, 3).pass(all, 0), 0);
      final reader = ColumnsReader(known, 2)..add(all, 4, 4 + first.length);
      expect(reader.pass(all, 0), 0);
      // The places of a later result go on from the one before.
      expect(
          ColumnsReader(known, 2).pass(packets([first, second], first: 7), 0),
          0);
    });
  });
}
