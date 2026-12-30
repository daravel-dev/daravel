import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';

import 'file_adder.dart';
import 'pinned_socket.dart';

/// Downloads the file of `addMediaFromUrl`, guarded against requests to
/// the application's own network (SSRF). Not exported: tests bind one
/// with their own [lookup], [allowAddress] and [context] in the container.
///
/// - Only `https://`, and `http://` when allowed; no user name or password
///   in the URL; a numeric host only as an IP address written out; any
///   port from 1 to 65535.
/// - The host is resolved before connecting, and refused when any of its
///   addresses is not public ([isPublicAddress]): a name that mixes public
///   and private addresses is no name to trust. The connection goes to the
///   vetted addresses, in turn, without resolving the name again, so DNS
///   cannot answer otherwise between the check and the connection; TLS
///   checks the certificate for the host name and sends it as SNI, and the
///   `Host` header is the URL's ([connectPinned]). Every connection is
///   closed on every way out: a failure, a timeout, a refused answer.
/// - Redirects are followed by hand, at most [maxRedirects], each one
///   vetted as the first URL (an `https://` one to `http://` only when
///   `http://` is allowed).
/// - No proxy from the environment, no compression asked for, and a
///   response with a `Content-Encoding` other than `identity` refused.
final class UrlDownloader {
  /// A downloader resolving names with [lookup] (`InternetAddress.lookup`),
  /// connecting only to addresses [allowAddress] allows ([isPublicAddress]),
  /// with the TLS roots of [context] (the system's).
  UrlDownloader({
    Future<List<InternetAddress>> Function(String host)? lookup,
    bool Function(InternetAddress address, int port)? allowAddress,
    this.context,
  }) : lookup = lookup ?? InternetAddress.lookup,
       allowAddress = allowAddress ?? _public;

  static bool _public(InternetAddress address, int port) =>
      isPublicAddress(address);

  /// The downloader bound in the container, else one with the defaults.
  static UrlDownloader get current {
    final container = Container.current;
    return container.bound<UrlDownloader>()
        ? container.make<UrlDownloader>()
        : UrlDownloader();
  }

  /// The most redirects followed: Guzzle's default, which Spatie's
  /// `HttpFacadeDownloader` uses (its `DefaultDownloader`, PHP's `fopen`,
  /// follows 20).
  static const int maxRedirects = 5;

  /// Resolves a host name.
  final Future<List<InternetAddress>> Function(String host) lookup;

  /// Whether a connection may go to an address and port.
  final bool Function(InternetAddress address, int port) allowAddress;

  /// The TLS roots; the system's when null.
  final SecurityContext? context;

  /// Starts downloading [url]: follows its redirects, checks the answer and
  /// reads the first bytes of its body. The rest is read when
  /// [UrlDownload.open]'s stream is.
  ///
  /// [timeout] bounds the whole download, from now to the end of the body;
  /// [connectTimeout] each connection attempt. A `Content-Length` over
  /// [maxBytes] is refused with [FileCannotBeAdded] before the body is
  /// read.
  Future<UrlDownload> start(
    String url, {
    required bool allowHttp,
    required Duration connectTimeout,
    required Duration timeout,
    required int maxBytes,
  }) async {
    var uri = vetUrl(url, allowHttp: allowHttp);
    final elapsed = Stopwatch()..start();
    UnreachableUrl unreachable(String reason) => UnreachableUrl(url, reason);
    final tooLong = 'it took longer than ${_seconds(timeout)}';
    Duration left() {
      final remaining = timeout - elapsed.elapsed;
      if (remaining <= Duration.zero) {
        throw unreachable(tooLong);
      }
      return remaining;
    }

    for (var redirects = 0; ; redirects++) {
      final List<InternetAddress> addresses;
      try {
        addresses = await _resolve(uri.host)
            .timeout(connectTimeout < left() ? connectTimeout : left());
      } on TimeoutException {
        throw unreachable('the host was not found in time');
      } on SocketException {
        throw unreachable('the host was not found');
      }
      if (addresses.isEmpty) {
        throw unreachable('the host was not found');
      }
      if (!addresses.every((address) => allowAddress(address, uri.port))) {
        throw unreachable(
          redirects == 0
              ? 'the host has an address that is not public'
              : 'it redirects to a host with an address that is not public',
        );
      }
      final client = _client(addresses, connectTimeout);
      // Closed on every way out, unless the body takes it over.
      var handedOver = false;
      try {
        final HttpClientResponse response;
        try {
          final request = await client.getUrl(uri).timeout(left());
          request
            ..followRedirects = false
            ..persistentConnection = false;
          request.headers
            ..removeAll(HttpHeaders.acceptEncodingHeader)
            ..set(HttpHeaders.acceptEncodingHeader, 'identity');
          response = await request.close().timeout(left());
        } on TimeoutException {
          throw unreachable(tooLong);
        } on UnreachableUrl {
          rethrow;
        } on Object catch (error) {
          throw unreachable(_failure(error));
        }
        final locations =
            response.headers[HttpHeaders.locationHeader] ?? const <String>[];
        if (locations.length > 1) {
          throw unreachable('the response has more than one Location header');
        }
        if (response.isRedirect && locations.isNotEmpty) {
          if (redirects == maxRedirects) {
            throw unreachable('it redirects more than $maxRedirects times');
          }
          try {
            uri = vetUrl(
              uri.resolve(locations.single).toString(),
              allowHttp: allowHttp,
            );
          } on Object {
            throw unreachable('it redirects to a URL that is refused');
          }
          continue;
        }
        final status = response.statusCode;
        if (status < 200 || status > 299) {
          throw unreachable('the server answered with status $status');
        }
        if (status == HttpStatus.partialContent && !_isWhole(response)) {
          throw unreachable(
            'the server sent only part of the file (status 206)',
          );
        }
        final encodings = [
          for (final value
              in response.headers[HttpHeaders.contentEncodingHeader] ??
                  const <String>[])
            for (final item in value.split(','))
              if (item.trim().isNotEmpty) item.trim().toLowerCase(),
        ];
        if (encodings.any((e) => e != 'identity')) {
          var named = encodings.join(', ');
          if (named.length > 64) {
            named = '${named.substring(0, 64)}…';
          }
          throw unreachable('the response has the content encoding $named');
        }
        if (response.contentLength > maxBytes) {
          throw fileTooBig(response.contentLength, maxBytes);
        }
        final body = _Body(response, client, left(), unreachable(tooLong), (
          error,
        ) {
          if (error is UnreachableUrl || error is FileCannotBeAdded) {
            return error;
          }
          return unreachable(
            'the connection failed while reading the response',
          );
        });
        handedOver = true;
        try {
          final sniffed = await Sniffed.read(body.stream, max: maxBytes);
          return UrlDownload._(sniffed, body);
        } on Object {
          await body.close();
          rethrow;
        }
      } finally {
        if (!handedOver) {
          client.close(force: true);
        }
      }
    }
  }

  /// Whether a `206 Partial Content`, which was not asked for, holds the file
  /// from its first byte to its last: by its `Content-Range`, and with as many
  /// bytes by its `Content-Length`, which the client holds the server to.
  static bool _isWhole(HttpClientResponse response) {
    final ranges = response.headers[HttpHeaders.contentRangeHeader];
    final range = ranges?.length == 1
        ? RegExp(
            r'^bytes 0-(\d{1,18})/(\d{1,18})$',
            caseSensitive: false,
          ).firstMatch(ranges!.single.trim())
        : null;
    return range != null &&
        int.parse(range[1]!) + 1 == int.parse(range[2]!) &&
        int.parse(range[2]!) == response.contentLength;
  }

  Future<List<InternetAddress>> _resolve(String host) async {
    final literal = InternetAddress.tryParse(host);
    return literal == null ? await lookup(host) : [literal];
  }

  /// A client for one request, connecting to [addresses] only.
  HttpClient _client(List<InternetAddress> addresses, Duration connectTimeout) {
    final client = HttpClient(context: context)
      ..autoUncompress = false
      ..userAgent = 'Daravel MediaLibrary'
      ..findProxy = ((_) => 'DIRECT')
      ..idleTimeout = Duration.zero;
    client.connectionFactory = (uri, proxyHost, proxyPort) async =>
        connectPinned(
          addresses,
          uri,
          connectTimeout: connectTimeout,
          context: context,
        );
    return client;
  }

  static String _failure(Object error) => switch (error) {
    HandshakeException() ||
    CertificateException() => 'the TLS handshake failed',
    // The second as `dart:io` tells of a connection that is reset the moment
    // it is made.
    SocketException() || OSError() => 'the connection failed',
    _ => 'the request failed',
  };

  static String _seconds(Duration duration) =>
      duration.inMilliseconds % 1000 == 0
      ? '${duration.inSeconds} s'
      : '${duration.inMilliseconds} ms';
}

/// A download whose answer is in and whose first bytes were read.
final class UrlDownload {
  UrlDownload._(this._sniffed, this._body);

  final Sniffed _sniffed;
  final _Body _body;
  bool _opened = false;

  /// The first bytes of the body.
  Uint8List get header => _sniffed.header;

  /// The whole body, its first bytes included; it can be read once.
  Stream<List<int>> open() {
    if (_opened) {
      throw StateError('The download of addMediaFromUrl() was read.');
    }
    _opened = true;
    return _sniffed.stream;
  }

  /// Stops the download and closes its connection.
  Future<void> close() async {
    await _sniffed.cancel();
    await _body.close();
  }
}

/// A response body that fails with [_timedOut] once [left] has passed,
/// and closes the client when it ends, fails or is cancelled.
final class _Body {
  _Body(
    this._response,
    this._client,
    Duration left,
    this._timedOut,
    this._mapError,
  ) {
    _timer = Timer(left, () {
      if (!_controller.isClosed) {
        _controller.addError(_timedOut);
      }
      unawaited(close());
    });
    _controller = StreamController<List<int>>(
      onListen: () {
        _subscription = _response.listen(
          _controller.add,
          onError: (Object error, StackTrace stack) {
            _controller.addError(_mapError(error), stack);
            unawaited(close());
          },
          onDone: () => unawaited(close()),
          cancelOnError: true,
        );
      },
      onPause: () => _subscription?.pause(),
      onResume: () => _subscription?.resume(),
      onCancel: close,
    );
  }

  final HttpClientResponse _response;
  final HttpClient _client;
  final UnreachableUrl _timedOut;
  final Object Function(Object error) _mapError;
  late final Timer _timer;
  late final StreamController<List<int>> _controller;
  StreamSubscription<List<int>>? _subscription;
  bool _closed = false;

  Stream<List<int>> get stream => _controller.stream;

  Future<void> close() async {
    if (_closed) {
      return;
    }
    _closed = true;
    _timer.cancel();
    _client.close(force: true);
    final subscription = _subscription;
    _subscription = null;
    if (!_controller.isClosed) {
      unawaited(_controller.close());
    }
    try {
      await subscription?.cancel();
    } on Object {
      // The connection is gone already.
    }
  }
}

/// Parses [url] and refuses it with [InvalidUrl] unless it is `https://`
/// (or `http://` when [allowHttp]), has a host, no user name or password,
/// and a host that is a name or an IP address written out: `2130706433`,
/// `0x7f.1`, `127.1` or `0177.0.0.1`, which resolvers read as addresses,
/// are refused. Not exported.
Uri vetUrl(String url, {required bool allowHttp}) {
  final Uri uri;
  try {
    uri = Uri.parse(url.trim());
  } on FormatException {
    throw InvalidUrl(url, 'it is not a valid URL');
  }
  if (!uri.isScheme('https') && !uri.isScheme('http')) {
    throw InvalidUrl.doesNotStartWithProtocol(url);
  }
  if (uri.isScheme('http') && !allowHttp) {
    throw InvalidUrl(
      url,
      'it does not start with `https://` (MEDIA_DOWNLOADER_ALLOW_HTTP is '
      'off)',
    );
  }
  if (uri.userInfo.isNotEmpty || _authorityHasAt(url.trim())) {
    throw InvalidUrl(url, 'it holds a user name or password');
  }
  final host = uri.host;
  if (host.isEmpty) {
    throw InvalidUrl(url, 'it has no host');
  }
  // Any port is allowed, as Spatie, but only one a socket can have.
  if (uri.hasPort && (uri.port < 1 || uri.port > 65535)) {
    throw InvalidUrl(url, 'its port is not between 1 and 65535');
  }
  // Decided here, not by the platform's address parser, which reads zone
  // ids, short and octal forms differently from one system to another.
  final refused = InvalidUrl(url, 'its host is not a name or an IP address');
  if (host.contains('%')) {
    throw refused; // an IPv6 zone id, `[fe80::1%25eth0]`
  }
  if (host.contains(':')) {
    if (InternetAddress.tryParse(host)?.type != InternetAddressType.IPv6) {
      throw refused;
    }
  } else if (RegExp(r'^[0-9.]+$').hasMatch(host)) {
    // Only four decimal numbers up to 255, without leading zeros:
    // `127.1`, `2130706433` and `0177.0.0.1` are other addresses to some
    // resolvers.
    final parts = host.split('.');
    if (parts.length != 4 ||
        parts.any(
          (part) =>
              !RegExp(r'^(0|[1-9][0-9]{0,2})$').hasMatch(part) ||
              int.parse(part) > 255,
        )) {
      throw refused;
    }
  } else {
    final name = host.endsWith('.') ? host.substring(0, host.length - 1) : host;
    if (RegExp(
      r'^(0x[0-9a-f]*|[0-9]+)$',
      caseSensitive: false,
    ).hasMatch(name.split('.').last)) {
      throw refused; // `0x7f.1`, `example.0x10`
    }
  }
  return uri;
}

/// Whether the authority of [url] holds an `@` (Uri drops an empty user
/// information: `https://@host/`).
bool _authorityHasAt(String url) {
  final start = url.indexOf('//');
  if (start < 0) {
    return false;
  }
  final rest = url.substring(start + 2);
  final end = rest.indexOf(RegExp('[/?#]'));
  return (end < 0 ? rest : rest.substring(0, end)).contains('@');
}

/// Whether [address] is reachable on the public internet.
///
/// IPv4: not the unspecified, loopback, private, shared (carrier-grade
/// NAT), link-local, IETF protocol, documentation, benchmarking, 6to4
/// relay, multicast or reserved ranges, nor broadcast. IPv6: an address
/// that wraps an IPv4 one (IPv4-mapped `::ffff:a.b.c.d`, SIIT
/// `::ffff:0:a.b.c.d`, IPv4-compatible `::a.b.c.d`, NAT64 `64:ff9b::/96`,
/// 6to4 `2002::/16`) is judged by that IPv4 address; otherwise only global
/// unicast `2000::/3` is public, without `2001::/23` (IETF protocol,
/// Teredo), `2001:db8::/32` and `3fff::/20` (documentation). NAT64's
/// local-use prefix `64:ff9b:1::/48` is refused. Not exported.
bool isPublicAddress(InternetAddress address) => switch (address.type) {
  InternetAddressType.IPv4 => _publicV4(address.rawAddress),
  InternetAddressType.IPv6 => _publicV6(address.rawAddress),
  _ => false,
};

bool _publicV4(List<int> b) {
  final a = b[0];
  return !(a == 0 || // 0.0.0.0/8 "this network"
      a == 10 || // 10/8 private
      (a == 100 && b[1] >= 64 && b[1] < 128) || // 100.64/10 shared
      a == 127 || // loopback
      (a == 169 && b[1] == 254) || // link-local, cloud metadata
      (a == 172 && b[1] >= 16 && b[1] < 32) || // 172.16/12 private
      (a == 192 && b[1] == 0 && b[2] == 0) || // 192.0.0/24 IETF protocol
      (a == 192 && b[1] == 0 && b[2] == 2) || // TEST-NET-1
      (a == 192 && b[1] == 88 && b[2] == 99) || // 6to4 relay anycast
      (a == 192 && b[1] == 168) || // 192.168/16 private
      (a == 198 && (b[1] == 18 || b[1] == 19)) || // 198.18/15 benchmarking
      (a == 198 && b[1] == 51 && b[2] == 100) || // TEST-NET-2
      (a == 203 && b[1] == 0 && b[2] == 113) || // TEST-NET-3
      a >= 224); // 224/4 multicast, 240/4 reserved, broadcast
}

bool _publicV6(List<int> b) {
  bool zeros(int from, int to) {
    for (var i = from; i < to; i++) {
      if (b[i] != 0) {
        return false;
      }
    }
    return true;
  }

  if (zeros(0, 10) && b[10] == 0xff && b[11] == 0xff) {
    return _publicV4(b.sublist(12)); // ::ffff:a.b.c.d, mapped
  }
  if (zeros(0, 8) && b[8] == 0xff && b[9] == 0xff && zeros(10, 12)) {
    return _publicV4(b.sublist(12)); // ::ffff:0:a.b.c.d, SIIT
  }
  if (zeros(0, 12)) {
    return _publicV4(b.sublist(12)); // ::, ::1, ::a.b.c.d, compatible
  }
  if (b[0] == 0x00 && b[1] == 0x64 && b[2] == 0xff && b[3] == 0x9b) {
    // 64:ff9b::/96 wraps an IPv4 address; 64:ff9b:1::/48 is local use.
    return zeros(4, 12) && _publicV4(b.sublist(12));
  }
  if (b[0] == 0x20 && b[1] == 0x02) {
    return _publicV4(b.sublist(2, 6)); // 6to4
  }
  // Only global unicast, 2000::/3, is public: that leaves out fc00::/7,
  // fe80::/10, ff00::/8 and every range not allocated.
  if ((b[0] & 0xe0) != 0x20) {
    return false;
  }
  return !((b[0] == 0x20 &&
          b[1] == 0x01 &&
          (b[2] & 0xfe) == 0x00) || // 2001::/23 IETF protocol, Teredo
      (b[0] == 0x20 &&
          b[1] == 0x01 &&
          b[2] == 0x0d &&
          b[3] == 0xb8) || // 2001:db8::/32 documentation
      (b[0] == 0x3f &&
          b[1] == 0xff &&
          (b[2] & 0xf0) == 0x00)); // 3fff::/20 documentation
}

/// The name Spatie's `addMediaFromUrl()` gives the file of [uri]: the last
/// segment of its path, decoded as PHP's `urldecode` does (`+` is a
/// space), `file` when it is empty, followed by `.` and the subtype of
/// [mimeType] when it has no `.`. Not exported.
String fileNameFromUrl(Uri uri, String mimeType) {
  String path;
  try {
    path = Uri.decodeQueryComponent(uri.path);
  } on Object {
    path = uri.path;
  }
  // PHP's basename(): trailing slashes do not count.
  while (path.endsWith('/')) {
    path = path.substring(0, path.length - 1);
  }
  var name = path.substring(path.lastIndexOf('/') + 1);
  if (name.isEmpty) {
    name = 'file';
  }
  return name.contains('.') ? name : '$name.${mimeType.split('/').last}';
}

/// A connection for `HttpClient.connectionFactory` to [uri] over
/// [addresses], in turn, without resolving its host. Not exported.
///
/// Each attempt has [connectTimeout] to connect and, for `https`, to end
/// its TLS handshake, made here on a [RawSocket] so that the connection is
/// closed when the handshake fails, takes too long or is cancelled
/// (`HttpClient.close(force: true)`); the certificate is checked for the
/// URL's host, also the SNI name, with no `onBadCertificate`. A TLS
/// failure is not tried on the next address. Any error fails the
/// returned task's Future.
ConnectionTask<Socket> connectPinned(
  List<InternetAddress> addresses,
  Uri uri, {
  required Duration connectTimeout,
  SecurityContext? context,
}) {
  var cancelled = false;
  RawSocket? handshaking;
  Future<Socket> connect() async {
    Object? failure;
    for (final address in addresses) {
      if (cancelled) {
        break;
      }
      final attempt = Stopwatch()..start();
      if (!uri.isScheme('https')) {
        try {
          final socket = await Socket.connect(
            address,
            uri.port,
            timeout: connectTimeout,
          );
          if (cancelled) {
            socket.destroy();
            break;
          }
          return socket;
        } on Object catch (error) {
          failure = error;
          continue;
        }
      }
      final RawSocket raw;
      try {
        raw = await RawSocket.connect(
          address,
          uri.port,
          timeout: connectTimeout,
        );
      } on Object catch (error) {
        failure = error;
        continue;
      }
      if (cancelled) {
        _closeQuietly(raw);
        break;
      }
      handshaking = raw;
      try {
        final left = connectTimeout - attempt.elapsed;
        final secure = await RawSecureSocket.secure(
          raw,
          host: uri.host,
          context: context,
        ).timeout(left > Duration.zero ? left : Duration.zero);
        if (cancelled) {
          _closeQuietly(secure);
          break;
        }
        return PinnedSecureSocket(secure);
      } on TimeoutException {
        _closeQuietly(raw);
        throw const HandshakeException('The TLS handshake took too long.');
      } on Object {
        _closeQuietly(raw);
        rethrow;
      } finally {
        handshaking = null;
      }
    }
    throw failure ?? const SocketException('The connection was not made.');
  }

  // Closing a socket does not end a TLS handshake on it: its future stays
  // pending. The connection ends with this one, at once.
  final cancellation = Completer<Never>();
  return ConnectionTask.fromSocket(
    Future.any([connect(), cancellation.future]),
    () {
      if (cancelled) {
        return;
      }
      cancelled = true;
      final raw = handshaking;
      if (raw != null) {
        _closeQuietly(raw);
      }
      cancellation.completeError(const SocketException('Connection cancelled'));
    },
  );
}

/// Closes [socket], whatever closing it says.
void _closeQuietly(RawSocket socket) =>
    unawaited(socket.close().then((_) {}, onError: (Object _) {}));
