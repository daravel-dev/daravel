import 'dart:io';

/// Headers a proxy adds; a request that has one went through one.
const Set<String> _proxyHeaders = <String>{
  'forwarded',
  'x-real-ip',
  'x-client-ip',
  'true-client-ip',
  'cf-connecting-ip',
  'fastly-client-ip',
  'x-cluster-client-ip',
  'x-original-forwarded-for',
};

/// Whether a request came straight from this machine, for this machine:
/// the socket's own [remoteAddress] is a loopback address (never the
/// client address a proxy reports), its [host] (the `Host` header) names
/// `localhost` or a loopback address, and none of [headerNames] is a
/// header a proxy adds (`Forwarded`, `X-Forwarded-*`, `X-Real-IP` and the
/// like). A missing or empty `Host` is not this machine's.
///
/// The live doctor's endpoint (#448) answers only such a request, and
/// load shedding lets only such a request through to it.
bool isDirectLocalRequest(
  String remoteAddress,
  String? host,
  Iterable<String> headerNames,
) {
  if (!_isLoopback(remoteAddress) || !_loopbackHost(host)) {
    return false;
  }
  for (final name in headerNames) {
    final lower = name.toLowerCase();
    if (_proxyHeaders.contains(lower) || lower.startsWith('x-forwarded-')) {
      return false;
    }
  }
  return true;
}

bool _isLoopback(String address) {
  var text = address;
  if (text.toLowerCase().startsWith('::ffff:')) {
    text = text.substring(7); // an IPv4 address on an IPv6 socket
  }
  return InternetAddress.tryParse(text)?.isLoopback ?? false;
}

bool _loopbackHost(String? host) {
  if (host == null || host.trim().isEmpty) {
    return false;
  }
  final name = Uri.tryParse('http://${host.trim()}')?.host.toLowerCase();
  if (name == null || name.isEmpty) {
    return false;
  }
  return name == 'localhost' ||
      _isLoopback(
        name.startsWith('[') ? name.substring(1, name.length - 1) : name,
      );
}
