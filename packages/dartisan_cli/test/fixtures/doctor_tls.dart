import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// Issue two server certificates and a self-signed one. Only this test
/// isolate trusts the temporary CA. No private key lives past the suite.
Future<void> makeDoctorCertificates(Directory dir) async {
  Future<void> openssl(List<String> args) async {
    final result = await Process.run(
      'openssl',
      args,
      workingDirectory: dir.path,
    );
    expect(result.exitCode, 0, reason: '${result.stderr}');
  }

  // Relative paths and no -subj so Git for Windows does not rewrite them.
  File(p.join(dir.path, 'test.cnf')).writeAsStringSync('''
[req]
distinguished_name = dn
prompt = no
[dn]
CN = Daravel test CA
[ca]
basicConstraints = critical, CA:TRUE
keyUsage = critical, keyCertSign, cRLSign
subjectKeyIdentifier = hash
''');
  await openssl([
    'req', '-x509', '-config', 'test.cnf', '-extensions', 'ca', //
    '-newkey', 'rsa:2048', '-nodes', '-sha256', //
    '-keyout', 'ca.key', '-out', 'ca.crt',
  ]);
  SecurityContext.defaultContext.setTrustedCertificates(
    p.join(dir.path, 'ca.crt'),
  );

  for (final (name, host) in [
    ('matching', 'localhost'),
    ('mismatch', 'other.test'),
    ('untrusted', 'localhost'),
  ]) {
    File(p.join(dir.path, 'leaf.cnf')).writeAsStringSync('''
[req]
distinguished_name = dn
prompt = no
[dn]
CN = $host
[leaf]
basicConstraints = critical, CA:FALSE
keyUsage = critical, digitalSignature, keyEncipherment
extendedKeyUsage = serverAuth
subjectAltName = DNS:$host
''');
    await openssl([
      'req', '-new', '-config', 'leaf.cnf', '-newkey', 'rsa:2048', //
      '-nodes', '-sha256', '-keyout', '$name.key', '-out', 'leaf.csr',
    ]);
    await openssl([
      'x509', '-req', '-in', 'leaf.csr', '-sha256', //
      if (name == 'untrusted') ...[
        '-signkey',
        '$name.key',
      ] else ...[
        '-CA',
        'ca.crt',
        '-CAkey',
        'ca.key',
        '-CAcreateserial',
      ],
      '-extfile', 'leaf.cnf', '-extensions', 'leaf', '-out', '$name.crt',
    ]);
  }
}
