import 'package:daravel/src/http/host_header.dart';
import 'package:test/test.dart';

/// Which `Host` values are one, beside the names that the socket tests send.
void main() {
  test('an IPv6 address in any case, with an IPv4 one at its end', () {
    for (final address in [
      '::1',
      '2001:DB8::A',
      'fe80::f',
      '2001:db8::9:0',
      '::ffff:10.0.0.1',
    ]) {
      final host = parseHostAuthority('[$address]:8080');
      expect(host?.host, address);
      expect(host?.port, 8080);
    }
  });

  test('no zone and no other character in it', () {
    for (final address in ['fe80::1%eth0', 'fe80::1%251', '::g', '::G', '']) {
      expect(parseHostAuthority('[$address]'), isNull, reason: address);
    }
  });

  test('a port has at most five digits and is at most 65535', () {
    expect(parseHostAuthority('a.test:65535')?.port, 65535);
    expect(parseHostAuthority('a.test:12345')?.port, 12345);
    for (final port in ['65536', '100000', '000080', '-1', '8a']) {
      expect(parseHostAuthority('a.test:$port'), isNull, reason: port);
    }
    expect(parseHostAuthority('a.test:')?.port, isNull);
  });
}
