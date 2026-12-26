import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:daravel/src/database/query/sql_effect.dart';

import 'noise_on_a_server.dart';

/// Stands between a client and PostgreSQL, and hears what the server says of
/// each statement: its tag, and when it begins or saves a transaction. For that
/// it asks for `client_min_messages = debug5` in the client's name: the tag of a
/// `ROLLBACK` is the same as that of one to a savepoint.
final class PostgresTap {
  PostgresTap._(this._server);

  static Future<PostgresTap> start(String host, int port) async {
    final tap = PostgresTap._(
      await ServerSocket.bind(InternetAddress.loopbackIPv4, 0),
    );
    tap._server.listen((client) async {
      final server = await Socket.connect(host, port);
      for (final one in [client, server]) {
        one
          ..setOption(SocketOption.tcpNoDelay, true)
          ..done.ignore();
      }
      final ear = _Ear(tap);
      var isFirst = true;
      client.listen(
        (data) {
          server.add(isFirst ? _asking(data) : data);
          isFirst = false;
        },
        onError: (Object _) => server.destroy(),
        onDone: server.destroy,
      );
      server.listen(
        (data) {
          ear.hears(data);
          client.add(data);
        },
        onError: (Object _) => client.destroy(),
        onDone: client.destroy,
      );
    });
    return tap;
  }

  final ServerSocket _server;

  int get port => _server.port;

  Future<void> close() => _server.close();

  /// What was run since [begin].
  Ran get ran => Ran(_all.toList(), hasFailed: _hasFailed, writes: _writes);

  final List<EndStepKind> _all = [];
  var _hasFailed = false;
  var _writes = false;

  /// Forgets what was before.
  void begin() {
    _all.clear();
    _hasFailed = _writes = false;
  }

  /// The first message of a client, a length and a version with `name\0value\0`
  /// behind them, and a last `\0`.
  static List<int> _asking(Uint8List first) {
    final more = [
      ...first.take(first.length - 1),
      ...utf8.encode('options\u0000-c client_min_messages=debug5\u0000\u0000'),
    ];
    ByteData.sublistView(first = Uint8List.fromList(more))
        .setInt32(0, more.length);
    return first;
  }
}

/// Takes apart what one connection says.
final class _Ear {
  _Ear(this._tap);

  final PostgresTap _tap;
  var _rest = Uint8List(0);

  /// What was said since the last tag.
  var _hasBegun = false;
  var _hasBegunWithin = false;
  var _isOutside = false;

  void hears(Uint8List data) {
    final all = Uint8List.fromList([..._rest, ...data]);
    final view = ByteData.sublistView(all);
    var at = 0;
    while (at + 5 <= all.length) {
      final end = at + 1 + view.getInt32(at + 1);
      if (end > all.length) {
        break;
      }
      _message(
        String.fromCharCode(all[at]),
        Uint8List.sublistView(all, at + 5, end),
      );
      at = end;
    }
    _rest = Uint8List.sublistView(all, at);
  }

  void _message(String type, Uint8List body) {
    String text() => utf8.decode(body, allowMalformed: true);
    switch (type) {
      case 'N':
        final fields = text().split('\u0000');
        _isOutside |= fields.contains('C25P01');
        final said = fields.firstWhere((field) => field.startsWith('M'));
        _hasBegun |= said.startsWith('MStartTransaction(1)');
        _hasBegunWithin |= said.startsWith('MStartSubTransaction(');
      case 'E':
        _tap._hasFailed = true;
        _forget();
      case 'C':
        final tag = text().replaceAll('\u0000', '');
        final begins = _hasBegun && !_isOutside;
        _tap
          .._writes |= !RegExp(
            '^(?:SELECT|SHOW|BEGIN|START|COMMIT|ROLLBACK|SAVEPOINT|RELEASE)',
          ).hasMatch(tag)
          .._all.add(switch (tag) {
            'COMMIT' when begins => EndStepKind.savesAndBegins,
            'COMMIT' => EndStepKind.saves,
            'ROLLBACK' when _hasBegunWithin => EndStepKind.goesBack,
            'ROLLBACK' when begins => EndStepKind.rollsBackAndBegins,
            'ROLLBACK' => EndStepKind.rollsBack,
            'BEGIN' || 'START TRANSACTION' => EndStepKind.begins,
            _ => EndStepKind.none,
          });
        _forget();
    }
  }

  void _forget() => _hasBegun = _hasBegunWithin = _isOutside = false;
}
