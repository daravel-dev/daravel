import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:meta/meta.dart';

import 'headers.dart';
import 'http_exceptions.dart' show reasonPhrases;
import 'request.dart';
import 'server_transport.dart';

/// `isWebSocketUpgrade`, for a request that is only [method], [version] and
/// [headers] yet.
@internal
bool asksForWebSocket(String method, String version, Headers headers) {
  if (method != 'GET' || version != '1.1') {
    return false;
  }
  final upgrade = headers.all('upgrade');
  return upgrade.length == 1 &&
      upgrade.single.toLowerCase() == 'websocket' &&
      headers
          .all('connection')
          .any(
            (line) => line
                .split(',')
                .any((token) => token.trim().toLowerCase() == 'upgrade'),
          );
}

/// Whether it is also a handshake as `WebSocketTransformer.isUpgradeRequest`
/// knows one: with a key and the version.
@internal
bool isWebSocketHandshake(String method, String version, Headers headers) {
  final versions = headers.all('sec-websocket-version');
  return versions.length == 1 &&
      versions.single == '13' &&
      headers.all('sec-websocket-key').length == 1 &&
      asksForWebSocket(method, version, headers);
}

/// A request for a WebSocket on a [ServerTransport], as the [HttpRequest]
/// that `WebSocketTransformer.upgrade` reads: the server upgrades it as one
/// of `dart:io`, limits and refusals included. It has what an upgrade uses
/// and throws an [UnsupportedError] for the rest. [onDetached] is called as
/// its connection leaves HTTP.
@internal
final class TransportHandshake extends Stream<Uint8List>
    implements HttpRequest {
  TransportHandshake(
    ServerTransportUpgradable exchange,
    Request request, {
    void Function()? onDetached,
  }) : uri = exchange.target,
       requestedUri = request.uri,
       method = exchange.method,
       protocolVersion = exchange.protocolVersion,
       headers = _Fields(exchange.headers),
       response = _HandshakeResponse(exchange, onDetached);

  @override
  final Uri uri;
  @override
  final Uri requestedUri;
  @override
  final String method;
  @override
  final String protocolVersion;
  @override
  final HttpHeaders headers;
  @override
  final HttpResponse response;

  @override
  StreamSubscription<Uint8List> listen(
    void Function(Uint8List event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => const Stream<Uint8List>.empty().listen(onData, onDone: onDone);

  @override
  Never noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('${invocation.memberName} in a handshake');
}

final class _HandshakeResponse implements HttpResponse {
  _HandshakeResponse(this._exchange, this._onDetached);

  final ServerTransportUpgradable _exchange;
  final void Function()? _onDetached;
  final BytesBuilder _body = BytesBuilder();

  @override
  final _Fields headers = _Fields(Headers());

  @override
  int statusCode = HttpStatus.ok;

  @override
  bool persistentConnection = true;

  @override
  void write(Object? object) => _body.add(utf8.encode('$object'));

  @override
  Future<void> close() => _exchange.respond(
    ServerTransportResponse(
      status: statusCode,
      headers: headers._of
        ..remove('content-length')
        ..remove('connection'),
      bytes: _body.takeBytes(),
      close: !persistentConnection,
    ),
  );

  @override
  Future<Socket> detachSocket({bool writeHeaders = true}) async {
    if (!writeHeaders) return _detach(const <int>[]);
    final head = StringBuffer()
      ..write('HTTP/1.1 $statusCode ${reasonPhrases[statusCode] ?? ''}\r\n');
    headers.forEach((name, values) {
      for (final value in values) {
        head.write('$name: $value\r\n');
      }
    });
    head.write('\r\n');
    return _detach(latin1.encode(head.toString()));
  }

  Socket _detach(List<int> head) {
    // Closed by who upgrades it.
    // ignore: close_sinks
    final socket = _exchange.detach(head);
    _onDetached?.call();
    return socket;
  }

  @override
  Never noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('${invocation.memberName} in a handshake');
}

/// [Headers] as `dart:io` reads them.
final class _Fields implements HttpHeaders {
  _Fields(this._of);

  final Headers _of;

  @override
  List<String>? operator [](String name) {
    final values = _of.all(name);
    if (values.isEmpty) return null;
    // Its parser makes one value of each token.
    return name.toLowerCase() != HttpHeaders.connectionHeader
        ? values
        : [
            for (final value in values)
              for (final token in value.split(',')) token.trim(),
          ];
  }

  @override
  String? value(String name) {
    final values = this[name];
    if (values == null) return null;
    if (values.length > 1) {
      throw HttpException('More than one value for header $name');
    }
    return values.single;
  }

  @override
  void add(String name, Object value, {bool preserveHeaderCase = false}) =>
      _of.add(name, '$value');

  @override
  void set(String name, Object value, {bool preserveHeaderCase = false}) =>
      _of.set(name, '$value');

  @override
  void removeAll(String name) => _of.remove(name);

  @override
  set contentLength(int length) => _of.set('content-length', '$length');

  @override
  set contentType(ContentType? type) => type == null
      ? _of.remove('content-type')
      : _of.set('content-type', '$type');

  @override
  void forEach(void Function(String name, List<String> values) action) {
    for (final MapEntry(:key, :value) in _of.entries) {
      action(key, value);
    }
  }

  @override
  Never noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('${invocation.memberName} in a handshake');
}
