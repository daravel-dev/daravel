import 'dart:async';
import 'dart:io';

import 'package:test/test.dart';

import 'fake_postgres.dart';
import 'store_server.dart';
import '../../support/no_delay.dart';

/// When a [CuttingProxy] ends the connection of a message.
enum Cut {
  /// The server never gets it.
  before,

  /// The server gets it, and nobody hears its answer.
  unanswered,

  /// The first of its answer has arrived.
  answered,

  /// As [before], in the words of a PgBouncer that has no server for it.
  refusedByPooler('query_wait_timeout'),

  /// As [unanswered], in the words of a PgBouncer that lost its server.
  lostByPooler('server conn crashed?'),

  /// As [answered], with those words behind the answer.
  answeredByPooler('server conn crashed?');

  const Cut([this.words]);

  /// What the client reads before the end.
  final String? words;

  /// Those without a PgBouncer.
  static const List<Cut> plain = [before, unanswered, answered];
}

/// A TCP proxy that counts what its clients send, message by message on all of
/// their connections, and ends the connection of one of them there.
final class CuttingProxy {
  CuttingProxy._(this._server);

  static Future<CuttingProxy> start(String host, int port) async {
    final proxy = CuttingProxy._(
      await ServerSocket.bind(InternetAddress.loopbackIPv4, 0),
    );
    addTearDown(() async {
      await proxy._server.close();
      proxy.cutAll();
    });
    proxy._server.listen((client) async {
      // Data waits in [client] until it is listened to.
      // Closed by [_Pair.end].
      // ignore: close_sinks
      final upstream = await Socket.connect(host, port);
      for (final socket in [client, upstream]) {
        noDelay(socket);
        // A write that fails says so on `done`; the pair ends anyhow.
        socket.done.ignore();
      }
      proxy._pairs.add(_Pair(proxy, client, upstream)..start());
    });
    return proxy;
  }

  final ServerSocket _server;
  final Set<_Pair> _pairs = {};

  int get port => _server.port;

  /// How many messages were sent since [arm].
  int sent = 0;
  int? _at;
  Cut _how = Cut.before;

  /// See [ServerProxy.hidesTransaction].
  bool hidesTransaction = false;

  /// Whether the cut has happened.
  bool isDone = false;

  /// Counts from now on, and cuts at the message number [at], from 0; at none
  /// without it.
  void arm(int? at, Cut how) {
    sent = 0;
    _at = at;
    _how = how;
    isDone = false;
  }

  void cutAll() {
    for (final pair in _pairs.toList()) {
      pair.end();
    }
  }
}

final class _Pair {
  _Pair(this.proxy, this.client, this.upstream);

  final CuttingProxy proxy;
  final Socket client;
  final Socket upstream;

  /// Whether the next answer is the one to be cut at.
  Cut? _waits;

  /// The last command of the client, on MySQL.
  int _command = 0;

  /// Whether the last that the client gets is on its way.
  bool _ends = false;

  void start() {
    client.listen(
      (bytes) {
        if (_waits != null) {
          // The last one has no answer: MySQL gives none when a prepared
          // statement is closed.
          end();
          return;
        }
        if (bytes.length > 4 && bytes[3] == 0) {
          _command = bytes[4];
        }
        if (proxy.sent++ == proxy._at) {
          proxy.isDone = true;
          _waits = proxy._how;
          if (_waits == Cut.before || _waits == Cut.refusedByPooler) {
            _endWith(const []);
            return;
          }
        }
        upstream.add(bytes);
      },
      onError: (_) {},
      onDone: end,
    );
    upstream.listen(
      (bytes) {
        if (proxy.hidesTransaction) {
          ServerProxy.hideTransaction(bytes, _command);
        }
        if (_waits == Cut.answered || _waits == Cut.answeredByPooler) {
          _endWith(bytes);
        } else if (_waits != null) {
          _endWith(const []);
        } else {
          client.add(bytes);
        }
      },
      onError: (_) {},
      onDone: end,
    );
  }

  /// Ends both once the client was sent [bytes] and what a PgBouncer says.
  void _endWith(List<int> bytes) {
    if (_ends) {
      return; // More of the answer, behind the place it is cut at.
    }
    _ends = true;
    final words = _waits?.words;
    if (bytes.isEmpty && words == null) {
      end();
      return;
    }
    client.add([...bytes, if (words != null) ...Reply.pooler(words)]);
    unawaited(client.flush().then((_) => end(), onError: (_) => end()));
  }

  void end() {
    proxy._pairs.remove(this);
    client.destroy();
    upstream.destroy();
  }
}
