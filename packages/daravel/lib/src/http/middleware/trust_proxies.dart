import 'dart:io';

import 'package:meta/meta.dart';

import '../../foundation/env.dart';
import '../../foundation/exceptions.dart';
import '../host_header.dart';
import '../middleware.dart';
import '../middleware_chain.dart';
import '../request.dart';
import '../response.dart';

/// Forwarded headers that a trusted proxy may supply.
enum ForwardedHeader {
  /// `X-Forwarded-For`: the client's address.
  forwardedFor,

  /// `X-Forwarded-Proto`: `http` or `https`.
  forwardedProto,

  /// `X-Forwarded-Host`: the host the client asked for.
  forwardedHost,

  /// `X-Forwarded-Port`: the port the client used.
  forwardedPort,
}

/// An IPv4/IPv6 network in CIDR notation (`10.0.0.0/8`, `::1/128`) or a
/// single address.
///
/// An IPv4-mapped IPv6 address (`::ffff:10.0.0.1`, how a dual-stack socket
/// shows an IPv4 peer) is its IPv4 address, in a range and in [contains]:
/// `10.0.0.0/8` holds `::ffff:10.0.0.1`, and `::ffff:10.0.0.0/104` is
/// `10.0.0.0/8`. Other IPv6 ranges, `::/0` too, hold no IPv4 address:
/// nor does a mapped range shorter than /96.
final class Cidr {
  Cidr._(this._address, this.prefixLength)
    : _bytes = _isMapped(_address.rawAddress) && prefixLength >= 96
          ? _address.rawAddress.sublist(12)
          : _address.rawAddress,
      _bits = _isMapped(_address.rawAddress) && prefixLength >= 96
          ? prefixLength - 96
          : prefixLength;

  /// Parses `address[/prefix]`; throws [FormatException] on bad input.
  factory Cidr.parse(String value) {
    final slash = value.indexOf('/');
    final host = slash == -1 ? value : value.substring(0, slash);
    final address = InternetAddress.tryParse(host.trim());
    if (address == null) {
      throw FormatException('Invalid IP address or CIDR: "$value"');
    }
    final bits = address.rawAddress.length * 8;
    // Decimal digits only: int.tryParse would take `-0`, `+8` and `0x0`,
    // and `/-0` would trust every address.
    final text = slash == -1 ? null : value.substring(slash + 1).trim();
    final prefix = text == null
        ? bits
        : _digits.hasMatch(text)
        ? int.parse(text)
        : null;
    if (prefix == null || prefix < 0 || prefix > bits) {
      throw FormatException('Invalid CIDR prefix length: "$value"');
    }
    return Cidr._(address, prefix);
  }

  final InternetAddress _address;

  /// The network's bytes, 4 for an IPv4-mapped one (and its prefix, [_bits],
  /// counted in them), when its prefix covers the `::ffff:0:0/96` part.
  final List<int> _bytes;
  final int _bits;

  /// Number of leading bits that must match.
  final int prefixLength;

  static final RegExp _digits = RegExp(r'^[0-9]{1,3}$');

  static bool _isMapped(List<int> raw) {
    if (raw.length != 16) return false;
    for (var i = 0; i < 10; i++) {
      if (raw[i] != 0) return false;
    }
    return raw[10] == 0xff && raw[11] == 0xff;
  }

  static List<int> _unmapped(List<int> raw) =>
      _isMapped(raw) ? raw.sublist(12) : raw;

  /// Whether [ip] (textual) falls inside this network.
  bool contains(String ip) {
    final other = InternetAddress.tryParse(ip.trim());
    return other != null && _holds(_unmapped(other.rawAddress));
  }

  // Whether the address of the bytes [b] is inside: a mapped address meets
  // ranges as its IPv4 address ([_unmapped]).
  bool _holds(List<int> b) {
    final a = _bytes;
    if (a.length != b.length) {
      return false;
    }
    var remaining = _bits;
    for (var i = 0; i < a.length && remaining > 0; i++) {
      final take = remaining >= 8 ? 8 : remaining;
      final mask = (0xff << (8 - take)) & 0xff;
      if ((a[i] & mask) != (b[i] & mask)) {
        return false;
      }
      remaining -= take;
    }
    return true;
  }

  @override
  String toString() => '${_address.address}/$prefixLength';
}

/// Applies `X-Forwarded-*` headers only when the TCP peer is a trusted
/// proxy (BLUEPRINT_V2 §2.3, §9.1). Without this middleware, or when the
/// peer is not trusted, forwarded headers are ignored and `request.ip` is
/// the socket address, which makes IP-based rate limiting unspoofable.
///
/// `X-Forwarded-For` is walked from the right: every trusted proxy is
/// skipped and the first untrusted address is the client; when every hop
/// is trusted, the leftmost. The walk ends at the client: what is on the
/// left of it are the client's own words, read only for [Request.ips]. With
/// `trustAll` (`*`) only the peer itself counts as a trusted hop, as in
/// Laravel, which trusts the socket address for `*`.
///
/// The request id of `REQUEST_ID_TRUST_HEADER` is taken from any trusted
/// peer, whatever [headers] holds.
///
/// With `REQUEST_ID_TRUST_HEADER` set (`X-Request-Id`, say), a trusted
/// peer's request id in that header becomes [Request.id]
/// ([Request.applyForwardedId]): the `x-request-id` of
/// `RequestIdMiddleware`, the `request_id` of the log context and of the
/// access log. A value that is not 8 to 128 of `A-Za-z0-9._-`, or the
/// header sent more than once, leaves the server's id.
final class TrustProxiesMiddleware implements MiddlewareStep {
  /// Trusts the proxies at the given addresses or CIDR ranges, or every
  /// peer with [trustAll], for the forwarded [headers].
  TrustProxiesMiddleware({
    List<String> proxies = const <String>[],
    this.trustAll = false,
    this.headers = const <ForwardedHeader>{
      ForwardedHeader.forwardedFor,
      ForwardedHeader.forwardedProto,
      ForwardedHeader.forwardedHost,
      ForwardedHeader.forwardedPort,
    },
  }) : _networks = proxies.map(Cidr.parse).toList(growable: false),
       _global = null;

  /// The one the application mounts from `TRUSTED_PROXIES` or
  /// `middleware.trustProxies()`, as [config]: it steps aside while
  /// [global] holds another [TrustProxiesMiddleware], such as one a service
  /// provider mounted when it booted or one mounted after a first request.
  /// That one alone then decides which headers a peer is trusted for.
  @internal
  TrustProxiesMiddleware.automatic(
    TrustProxiesMiddleware config,
    List<Middleware> Function() global,
  ) : trustAll = config.trustAll,
      headers = config.headers,
      _networks = config._networks,
      _global = global;

  /// The ordered global middleware, for [TrustProxiesMiddleware.automatic]:
  /// the registry keeps one list until it changes, and builds a new one
  /// then.
  final List<Middleware> Function()? _global;

  List<Middleware>? _seen;
  bool _seenOther = false;

  /// Whether another one is in the global stack, read again whenever the
  /// stack changed (a new list).
  bool get _yields {
    final global = _global?.call();
    if (global == null) {
      return false;
    }
    if (!identical(global, _seen)) {
      _seen = global;
      _seenOther = global.any(
        (m) => m is TrustProxiesMiddleware && !identical(m, this),
      );
    }
    return _seenOther;
  }

  /// Every forwarded header Daravel reads: the default.
  static const Set<ForwardedHeader> allHeaders = {
    ForwardedHeader.forwardedFor,
    ForwardedHeader.forwardedProto,
    ForwardedHeader.forwardedHost,
    ForwardedHeader.forwardedPort,
  };

  /// What an AWS load balancer sends (Symfony's
  /// `HEADER_X_FORWARDED_AWS_ELB`): for, proto and port, no host. For
  /// `X-Forwarded-For`, an Application Load Balancer must keep its
  /// processing mode `append`, the default: in `preserve` it passes the
  /// client's header on unchanged.
  static const Set<ForwardedHeader> awsElbHeaders = {
    ForwardedHeader.forwardedFor,
    ForwardedHeader.forwardedProto,
    ForwardedHeader.forwardedPort,
  };

  /// The middleware the application mounts first (after metrics) when it
  /// trusts a proxy, as Laravel's `trustProxies(at:, headers:)`: the
  /// proxies of [at] (from `MiddlewareRegistry.trustProxies`), else of
  /// `TRUSTED_PROXIES` (a comma-separated list of addresses and CIDR
  /// ranges, or `*` for every peer), and the headers of [headers], else of
  /// `TRUSTED_HEADERS` (`for`, `proto`, `host`, `port`, or `aws-elb`),
  /// else all. Null when no proxy is trusted. A value that is not an
  /// address, a range or a header name is a [ConfigException].
  static TrustProxiesMiddleware? fromConfig(
    Env env, {
    List<String>? at,
    Set<ForwardedHeader>? headers,
  }) {
    final proxies = at ?? _proxiesFromEnv(env);
    if (proxies.isEmpty) {
      return null;
    }
    final all = proxies.length == 1 && proxies.single == '*';
    return TrustProxiesMiddleware(
      proxies: all ? const [] : proxies,
      trustAll: all,
      headers: headers ?? _headersFromEnv(env) ?? allHeaders,
    );
  }

  /// [at] as a list of proxies: `*`, a comma-separated string, or a list.
  /// A bad address or range is a [FormatException]; `*` with others, or
  /// another type, an [ArgumentError].
  static List<String> parseProxies(Object at) {
    final list = switch (at) {
      final String text => text.split(','),
      // Any iterable of strings, an untyped `[]` included.
      final Iterable<Object?> items => [
        for (final item in items)
          item is String
              ? item
              : throw ArgumentError.value(
                  at,
                  'at',
                  'A String or a list of Strings',
                ),
      ],
      _ => throw ArgumentError.value(at, 'at', 'A String or List<String>'),
    };
    final proxies = [
      for (final item in list)
        if (item.trim().isNotEmpty) item.trim(),
    ];
    if (proxies.contains('*')) {
      if (proxies.length > 1) {
        throw ArgumentError.value(at, 'at', '* trusts every peer on its own');
      }
      return proxies;
    }
    proxies.forEach(Cidr.parse);
    return proxies;
  }

  static List<String> _proxiesFromEnv(Env env) {
    final value = env.maybeString('TRUSTED_PROXIES') ?? '';
    try {
      return parseProxies(value);
    } on FormatException catch (error) {
      throw ConfigException('TRUSTED_PROXIES: ${error.message}');
    } on ArgumentError catch (error) {
      throw ConfigException('TRUSTED_PROXIES: ${error.message} ("$value")');
    }
  }

  static Set<ForwardedHeader>? _headersFromEnv(Env env) {
    final value = env.maybeString('TRUSTED_HEADERS');
    if (value == null || value.trim().isEmpty) {
      return null;
    }
    final headers = <ForwardedHeader>{};
    for (final raw in value.split(',')) {
      final name = raw.trim().toLowerCase();
      if (name.isEmpty) {
        continue;
      }
      headers.addAll(switch (name) {
        'for' || 'x-forwarded-for' => [ForwardedHeader.forwardedFor],
        'proto' || 'x-forwarded-proto' => [ForwardedHeader.forwardedProto],
        'host' || 'x-forwarded-host' => [ForwardedHeader.forwardedHost],
        'port' || 'x-forwarded-port' => [ForwardedHeader.forwardedPort],
        'aws-elb' || 'aws_elb' => awsElbHeaders,
        _ => throw ConfigException(
          'TRUSTED_HEADERS: "$name" is not one of for, proto, host, port '
          'or aws-elb.',
        ),
      });
    }
    if (headers.isEmpty) {
      throw ConfigException('TRUSTED_HEADERS: no header in "$value".');
    }
    return headers;
  }

  /// Trust every peer (only behind a proxy that strips client headers).
  final bool trustAll;

  /// Which forwarded headers to honour.
  final Set<ForwardedHeader> headers;

  final List<Cidr> _networks;

  /// Whether [ip] is a trusted proxy: with [trustAll], every peer.
  bool isTrusted(String ip) {
    if (trustAll) {
      return true;
    }
    final address = InternetAddress.tryParse(ip.trim());
    return address != null && _isIn(_networks, address);
  }

  static bool _isIn(List<Cidr> networks, InternetAddress address) {
    final bytes = Cidr._unmapped(address.rawAddress);
    return networks.any((network) => network._holds(bytes));
  }

  /// The ranges of the `X-Forwarded-For` hops that are trusted proxies. With
  /// [trustAll] only the [peer] itself is one, as Laravel puts the socket
  /// address in place of `*`: the client is the rightmost hop that is not
  /// the peer, whatever addresses it wrote further left. None is, when the
  /// peer is not an address.
  List<Cidr> _trustedHops(String peer) {
    if (!trustAll) {
      return _networks;
    }
    try {
      return [Cidr.parse(peer)];
    } on FormatException {
      return const [];
    }
  }

  @override
  Future<Response> handle(Request request, Next next) =>
      runStep(this, request, next);

  @internal
  @override
  Response? before(Request request) {
    if (!_yields && isTrusted(request.remoteAddress)) {
      _apply(request);
      request.applyForwardedId();
    }
    return null;
  }

  @internal
  @override
  Response after(Request request, Response response) => response;

  /// The client of [forwarded], the values of `X-Forwarded-For`, as Symfony's
  /// normalizeAndFilterClientIps (7.4) finds it: the [peer] ends the chain,
  /// each hop loses its port, a hop that is not an address is dropped, and
  /// the client is the rightmost hop left that is not a trusted proxy. A hop
  /// like `unknown` hides the client: the hops on its left are not believed,
  /// and without an untrusted hop on its right the client is the first
  /// trusted hop after it. Null when nothing is left (a peer that is not an
  /// address hiding the chain): the request keeps its own.
  ///
  /// So the walk goes from the right, and ends at the first hop that is not
  /// trusted or not an address.
  String? _client(List<String> forwarded, String peer) {
    final trusted = _trustedHops(peer);
    String? client;
    // Whether the walk goes on to the left of [hop].
    bool passes(String hop) {
      final ip = _withoutPort(hop);
      if (ip.isEmpty) {
        return true;
      }
      final address = _address(ip);
      if (address == null) {
        return false;
      }
      client = ip;
      return _isIn(trusted, address);
    }

    if (!passes(peer)) {
      return client;
    }
    for (final value in forwarded.reversed) {
      for (var end = value.length; end >= 0;) {
        final comma = end == 0 ? -1 : value.lastIndexOf(',', end - 1);
        if (!passes(_phpTrim(value.substring(comma + 1, end)))) {
          return client;
        }
        end = comma;
      }
    }
    return client;
  }

  /// Every hop of [forwarded] that is an address, without its port, and the
  /// [peer] behind them.
  static List<String> _hops(List<String> forwarded, String peer) => [
    for (final value in forwarded)
      for (final hop in value.split(','))
        if (_withoutPort(_phpTrim(hop)) case final ip when _address(ip) != null)
          ip,
    if (_withoutPort(peer) case final ip when _address(ip) != null) ip,
  ];

  /// [ip] as an address, or null. A zone (`fe80::1%eth0`) is not one to PHP's
  /// FILTER_VALIDATE_IP, whereas dart:io takes it when this host has that
  /// interface: refused whatever the host has.
  static InternetAddress? _address(String ip) =>
      ip.contains('%') ? null : InternetAddress.tryParse(ip);

  void _apply(Request request) {
    String? clientIp;
    if (headers.contains(ForwardedHeader.forwardedFor)) {
      final forwarded = request.headers.all('x-forwarded-for');
      // A header of commas and spaces alone names nobody.
      bool isBetween(int unit) => unit == 0x2C || _phpSpace(unit);
      if (forwarded.any((value) => !value.codeUnits.every(isBetween))) {
        final peer = request.remoteAddress;
        clientIp = _client(forwarded, peer);
        request.applyForwardedIps(() => _hops(forwarded, peer));
      }
    }
    String? scheme;
    if (headers.contains(ForwardedHeader.forwardedProto)) {
      final proto = request.headers
          .first('x-forwarded-proto')
          ?.split(',')
          .first
          .trim()
          .toLowerCase();
      if (proto == 'http' || proto == 'https') {
        scheme = proto;
      }
    }
    String? host;
    int? port;
    if (headers.contains(ForwardedHeader.forwardedHost)) {
      final value = request.headers
          .first('x-forwarded-host')
          ?.split(',')
          .first
          .trim();
      // Even from a trusted proxy, only `uri-host [":" port]`: a value that
      // could change the path or host the application sees is ignored.
      final authority = value == null || value.isEmpty
          ? null
          : parseHostAuthority(value);
      if (authority != null && authority.host.isNotEmpty) {
        host = authority.host;
        port = authority.port;
      }
    }
    // As Symfony's getPort(): X-Forwarded-Port first, then the port of
    // X-Forwarded-Host. Only digits up to 65535; anything else is ignored.
    // Port 0 is no port there (`'0'` is falsy in PHP): the scheme's default
    // is taken, not the port of a host.
    if (headers.contains(ForwardedHeader.forwardedPort)) {
      final value = request.headers
          .first('x-forwarded-port')
          ?.split(',')
          .first
          .trim();
      final forwarded = value == null ? null : _port(value);
      if (forwarded == 0) {
        port = (scheme ?? request.scheme) == 'https' ? 443 : 80;
      } else if (forwarded != null) {
        port = forwarded;
      }
    }
    request.applyForwarded(
      ip: clientIp,
      scheme: scheme,
      host: host,
      port: port,
    );
  }
}

/// [value] without what PHP's `trim()` takes off both ends: space, tab,
/// line feed, carriage return, NUL and vertical tab. Dart's `trim()` also
/// takes off other white space (`\f`, U+00A0, U+2003), which Symfony
/// leaves on a hop, so the hop is then not an address.
String _phpTrim(String value) {
  var start = 0;
  var end = value.length;
  while (start < end && _phpSpace(value.codeUnitAt(start))) {
    start++;
  }
  while (end > start && _phpSpace(value.codeUnitAt(end - 1))) {
    end--;
  }
  return value.substring(start, end);
}

bool _phpSpace(int c) =>
    c == 0x20 || c == 0x09 || c == 0x0A || c == 0x0D || c == 0x00 || c == 0x0B;

/// [hop] without its port, as Symfony takes it off: `[address]:port` and
/// `[address]` are the address (up to the first `]`, or without the last
/// character when there is none), and `a.b.c.d:port` is `a.b.c.d` when the
/// hop has one colon only and a dot after its first character. Anything
/// else is left as it is.
String _withoutPort(String hop) {
  if (hop.startsWith('[')) {
    final close = hop.indexOf(']', 1);
    return close == -1
        ? (hop.length > 1 ? hop.substring(1, hop.length - 1) : '')
        : hop.substring(1, close);
  }
  final colon = hop.indexOf(':');
  if (hop.indexOf('.') > 0 &&
      colon != -1 &&
      hop.indexOf(':', colon + 1) == -1) {
    return hop.substring(0, colon);
  }
  return hop;
}

/// [value] as a port: one to five digits, at most 65535; null otherwise.
int? _port(String value) {
  if (value.isEmpty || value.length > 5) {
    return null;
  }
  var port = 0;
  for (var i = 0; i < value.length; i++) {
    final c = value.codeUnitAt(i);
    if (c < 0x30 || c > 0x39) {
      return null;
    }
    port = port * 10 + (c - 0x30);
  }
  return port > 65535 ? null : port;
}
