import 'dart:async';
import 'dart:io';

import 'package:test/test.dart';

/// What makes the server on [port] a round trip of [trip] away; gives its port.
/// [onSent] is called for each part of what the client sends.
Future<int> farAway(int port, Duration trip, {void Function()? onSent}) async {
  final relay = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  final sockets = <Socket>[];
  addTearDown(() async {
    await relay.close();
    for (final socket in sockets) {
      socket.destroy();
    }
  });
  relay.listen((client) async {
    sockets.add(client..done.ignore());
    final server = Socket.connect(InternetAddress.loopbackIPv4, port);
    Future<void> pass(Stream<List<int>> from, Future<Socket> to) =>
        _pass(from, to, trip ~/ 2);
    pass(
      onSent == null
          ? client
          : client.map((data) {
              onSent();
              return data;
            }),
      server,
    ).ignore();
    sockets.add((await server)..done.ignore());
    pass(await server, Future.value(client)).ignore();
  });
  return relay.port;
}

/// Passes on what [from] says after [delay], in its order.
Future<void> _pass(Stream<List<int>> from, Future<Socket> to, Duration delay) {
  var before = Future<void>.value();
  return from.forEach((data) {
    final arrives = _exactly(delay);
    before = before
        .then((_) => arrives)
        .then((_) async => (await to).add(data));
  });
}

/// [delay] and hardly more. A timer alone may be 15 ms late on Windows, and a
/// way that takes 10 ms longer at times is, for who measures it, a server that
/// does.
Future<void> _exactly(Duration delay) async {
  const early = Duration(milliseconds: 20);
  final watch = Stopwatch()..start();
  if (delay > early) {
    await Future<void>.delayed(delay - early);
  }
  while (watch.elapsed < delay) {
    await Future<void>.delayed(Duration.zero);
  }
}
