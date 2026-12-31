import 'dart:io';

/// What dart:io says of a socket whose reading was ended while something
/// waited in it and nobody read.
Future<void> main() async {
  final server = await RawServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  final socket = await RawSocket.connect(server.address, server.port);
  final peer = await server.first;
  final said = <String>[];
  var reads = 0;
  final watch = Stopwatch()..start();
  socket.listen(
    (event) {
      if (event == RawSocketEvent.read) {
        final available = socket.available();
        final bytes = socket.read();
        if (++reads <= 3 || reads == 100000) {
          print('read $reads after ${watch.elapsedMilliseconds} ms: '
              'available before $available, read $bytes, '
              'available after ${socket.available()}');
        }
        if (reads == 100000) {
          print('${Platform.operatingSystem} ${Platform.version}: IT SPINS');
          exit(3);
        }
      } else {
        said.add('$event'.split('.').last);
      }
    },
    onDone: () => said.add('done'),
  );
  await Future<void>.delayed(const Duration(milliseconds: 100));
  socket.readEventsEnabled = false;
  peer.write([1, 2, 3]);
  await Future<void>.delayed(const Duration(milliseconds: 100));
  socket
    ..shutdown(SocketDirection.receive)
    ..shutdown(SocketDirection.send);
  await Future<void>.delayed(const Duration(milliseconds: 100));
  socket.readEventsEnabled = true;
  await Future<void>.delayed(const Duration(milliseconds: 500));
  print('${Platform.operatingSystem} ${Platform.version}: $reads reads, '
      'said $said');
  exit(0);
}
