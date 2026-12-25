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
        from.forEach(
          (data) => Timer(trip ~/ 2, () => to.then((to) => to.add(data))),
        );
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
