import 'dart:io';

import 'package:web_socket_channel/io.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

/// A WebSocket to [uri] that is opening, and `abort`, which ends the try
/// when it is given up: closing a WebSocket whose upgrade was never answered
/// closes no socket, so each try has an HTTP client of its own, closed by
/// force. One that is open has left that client, and is not touched by it.
({WebSocketChannel channel, void Function() abort}) openWebSocket(Uri uri) {
  final client = HttpClient();
  return (
    channel: IOWebSocketChannel.connect(uri, customClient: client),
    abort: () => client.close(force: true),
  );
}
