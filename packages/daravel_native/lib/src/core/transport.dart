// The engine implements Daravel's transport interface, experimental
// while this package is (#762).
// ignore_for_file: experimental_member_use

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:daravel/daravel.dart' as daravel;

import '../preflight.dart' show platformText;
import '../version.dart';
import 'core.dart';

/// HTTP through the native core (prototype, `DARAVEL_ENGINE=core`).
final class CoreTransport implements daravel.ServerTransport {
  @override
  Future<daravel.ServerTransportListener> bind(
    daravel.ServeOptions options,
    void Function(daravel.ServerTransportExchange exchange) onExchange,
  ) async {
    final core = NativeCore.instance;
    if (core == null) {
      throw const daravel.ServerTransportUnavailable(
        'there is no library of the native core in this build.',
      );
    }
    final address =
        InternetAddress.tryParse(options.host) ??
        (await InternetAddress.lookup(options.host)).first;
    final timeout = options.requestTimeout ?? const Duration(seconds: 30);
    final zone = Zone.current;
    final listener = _Listener(core, address);
    core
      ..onRequest = (b, d, at) {
        final exchange = _Exchange.read(core, b, d, at);
        zone.runUnary(onExchange, exchange);
      }
      ..listen(
        address,
        options.port,
        shared: options.shared,
        maxBody: options.maxBodyBytes ?? 1 << 40,
        maxConnections: 0,
        idle: options.idleTimeout,
        head: timeout,
        body: timeout,
        bound: (port) => listener.port = port,
      );
    return listener;
  }

  @override
  daravel.ServerTransportInfo get info => daravel.ServerTransportInfo(
    package: 'daravel_native',
    version: daravelNativeVersion,
    backend: 'daravel_native core (prototype)',
    backendVersion: '0.1.0',
    platform: platformText(),
  );

  @override
  Future<String?> unavailableReason() async => NativeCore.instance == null
      ? 'there is no library of the native core in this build.'
      : null;
}

final class _Listener implements daravel.ServerTransportListener {
  _Listener(this._core, this.address);

  final NativeCore _core;

  @override
  final InternetAddress address;

  @override
  int port = 0;

  @override
  Future<void> close() async {
    _core.stop();
    while (_core.openRequests > 0 || _core.connections > 0) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
  }

  @override
  Future<void> forceClose() async => _core.close();
}

final class _Exchange implements daravel.ServerTransportExchange {
  _Exchange._(
    this._core,
    this._id,
    this.method,
    this.target,
    this.headers,
    this.remoteAddress,
    this.protocolVersion,
    this.body,
  );

  /// Reads everything out of the batch, which the next turn writes over.
  factory _Exchange.read(NativeCore core, Uint8List b, ByteData d, int at) {
    final id = d.getUint64(at + 8, Endian.little);
    final count = d.getUint16(at + 18, Endian.little);
    final methodLength = d.getUint32(at + 20, Endian.little);
    final targetLength = d.getUint32(at + 24, Endian.little);
    final bodyLength = d.getUint32(at + 28, Endian.little);
    var p = at + 56;
    final method =
        methodLength == 3 && b[p] == 71 && b[p + 1] == 69 && b[p + 2] == 84
        ? 'GET'
        : String.fromCharCodes(b, p, p + methodLength);
    p += methodLength;
    final target = String.fromCharCodes(b, p, p + targetLength);
    p += targetLength;
    final headers = daravel.Headers();
    for (var i = 0; i < count; i++) {
      final name = d.getUint32(p, Endian.little);
      final value = d.getUint32(p + 4, Endian.little);
      p += 8;
      headers.add(
        String.fromCharCodes(b, p, p + name),
        String.fromCharCodes(b, p + name, p + name + value),
      );
      p += name + value;
    }
    return _Exchange._(
      core,
      id,
      method,
      _uri(target),
      headers,
      _peer(b, at),
      b[at + 16] == 0 ? '1.0' : '1.1',
      bodyLength == 0
          ? const <int>[]
          : (Uint8List(bodyLength)..setRange(0, bodyLength, b, p)),
    );
  }

  static final Uint8List _lastIp = Uint8List(17);
  static String _last = '';

  static String _peer(Uint8List b, int at) {
    var same = _last.isNotEmpty && _lastIp[16] == b[at + 17];
    for (var i = 0; same && i < 16; i++) {
      same = _lastIp[i] == b[at + 36 + i];
    }
    if (!same) {
      _lastIp
        ..setRange(0, 16, b, at + 36)
        ..[16] = b[at + 17];
      _last = InternetAddress.fromRawAddress(
        Uint8List.fromList(
          Uint8List.sublistView(b, at + 36, at + (b[at + 17] == 1 ? 52 : 40)),
        ),
      ).address;
    }
    return _last;
  }

  /// A target such as `//x` is a path here, not an authority.
  static Uri _uri(String target) => target.startsWith('//')
      ? Uri(
          path: target.split('?').first,
          query: target.contains('?')
              ? target.substring(target.indexOf('?') + 1)
              : null,
        )
      : Uri.parse(target);

  final NativeCore _core;
  final int _id;
  bool _answered = false;

  @override
  final String method;
  @override
  final Uri target;
  @override
  final daravel.Headers headers;
  @override
  final String remoteAddress;
  @override
  final String protocolVersion;
  @override
  final List<int> body;
  @override
  Stream<List<int>>? get bodyStream => null;

  @override
  Future<void> respond(daravel.ServerTransportResponse response) {
    final stream = response.stream;
    if (stream != null) return _streamed(response, stream);
    _write(response, response.bytes ?? const <int>[]);
    return _done;
  }

  static final Future<void> _done = Future<void>.value();

  void _write(daravel.ServerTransportResponse response, List<int> bytes) {
    _core.answer(
      _id,
      response.status,
      response.headers.entries,
      method == 'HEAD' || !response.hasBody ? const <int>[] : bytes,
      contentLength: response.hasBody
          ? response.contentLength ?? bytes.length
          : null,
      close: response.close,
    );
    _answered = true;
  }

  /// The prototype collects a streamed body; parts are step 4 of the plan.
  Future<void> _streamed(
    daravel.ServerTransportResponse response,
    Stream<List<int>> stream,
  ) async {
    final all = BytesBuilder(copy: false);
    await stream.forEach(all.add);
    _write(response, all.takeBytes());
  }

  @override
  void abort() {
    if (!_answered) {
      _answered = true;
      _core.openRequests--;
    }
    _core.abort(_id);
  }
}
