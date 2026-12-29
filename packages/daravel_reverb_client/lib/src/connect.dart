import 'package:web_socket_channel/web_socket_channel.dart';

/// A WebSocket to [uri] that is opening, and `abort`, which ends the try
/// when it is given up.
///
/// In a browser there is nothing to do for it: a page cannot end the
/// connection of a WebSocket that is still opening, other than by closing
/// the WebSocket, which the caller does. `connect_io.dart` stands in for
/// this file where `dart:io` is.
({WebSocketChannel channel, void Function() abort}) openWebSocket(Uri uri) =>
    (channel: WebSocketChannel.connect(uri), abort: () {});
