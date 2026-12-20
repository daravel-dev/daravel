import 'dart:io';

/// A self-signed certificate for 127.0.0.1 (`cert.pem`, `key.pem`) in a new
/// directory, or null without openssl; for another name with
/// [subjectAltName] (`DNS:redis.invalid`).
String? selfSignedCertificates({String subjectAltName = 'IP:127.0.0.1'}) {
  final dir = Directory.systemTemp.createTempSync('daravel_redis_tls_');
  try {
    final result = Process.runSync('openssl', [
      'req',
      '-x509',
      '-newkey',
      'rsa:2048',
      '-nodes',
      '-days',
      '2',
      '-keyout',
      '${dir.path}/key.pem',
      '-out',
      '${dir.path}/cert.pem',
      '-subj',
      '/CN=127.0.0.1',
      '-addext',
      'subjectAltName=$subjectAltName',
      '-addext',
      'basicConstraints=critical,CA:TRUE',
      '-addext',
      'extendedKeyUsage=serverAuth',
    ]);
    if (result.exitCode == 0) {
      return dir.path;
    }
  } on ProcessException {
    // No openssl.
  }
  dir.deleteSync(recursive: true);
  return null;
}
