import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:daravel/src/auth/rs256.dart';
import 'package:test/test.dart';

/// RS256 against signatures Daravel did not make: Project Wycheproof's, and
/// tokens signed by OpenSSL 3.0.13 (`openssl genrsa`, then `openssl dgst
/// -sha256 -sign key.pem` over `header.payload`). RFC 7515 A.2 is in
/// jwks_test.dart.
void main() {
  test('the Wycheproof vectors of RSASSA-PKCS1-v1_5, 2048 bits, SHA-256', () {
    final document = jsonDecode(
      File('test/auth/wycheproof/rsa_signature_2048_sha256_test.json')
          .readAsStringSync(),
    ) as Map<String, Object?>;
    final counts = <String, int>{};
    final wrong = <String>[];
    for (final group in document['testGroups']! as List<Object?>) {
      final entry = group! as Map<String, Object?>;
      final key = entry['publicKey']! as Map<String, Object?>;
      final tests = entry['tests']! as List<Object?>;
      final modulus = BigInt.parse(key['modulus']! as String, radix: 16);
      final exponent = BigInt.parse(
        key['publicExponent']! as String,
        radix: 16,
      );
      for (final test in tests.cast<Map<String, Object?>>()) {
        final result = test['result']! as String;
        counts[result] = (counts[result] ?? 0) + 1;
        final verified = rs256Verify(
          modulus,
          exponent,
          _hex(test['msg']! as String),
          _hex(test['sig']! as String),
        );
        // "acceptable" is a DigestInfo without its NULL, which some
        // verifiers take. This one compares the whole encoding: refused.
        if (verified != (result == 'valid')) {
          wrong.add('${test['tcId']} ($result): ${test['comment']}');
        }
      }
    }
    expect(wrong, isEmpty);
    // Every vector was read: a file cut short proves nothing.
    expect(counts, {'valid': 9, 'invalid': 249, 'acceptable': 1});
  });

  for (final vector in _openssl) {
    test('a token signed by openssl with ${vector.kid}', () async {
      final codec = JwtCodec(
        keys: JsonWebKeySet.fromJson({
          'keys': [
            for (final other in _openssl)
              {'kty': 'RSA', 'kid': other.kid, 'n': other.n, 'e': 'AQAB'},
          ],
        }).keys,
        audience: 'my-app',
        issuer: 'https://issuer.example',
        clock: () => DateTime.utc(2026, 12, 22),
      );
      expect((await codec.verify(vector.token)).subject, 'openssl');
      // One bit of the signature changed.
      final dot = vector.token.lastIndexOf('.') + 1;
      final signature = base64Url.decode(
        base64Url.normalize(vector.token.substring(dot)),
      )..[100] ^= 1;
      await expectLater(
        codec.verify(
          vector.token.substring(0, dot) + base64Url.encode(signature),
        ),
        throwsA(isA<JwtException>()),
      );
    });
  }

  test('other signatures of the same key under an RS256 header', () async {
    // The key of rsa2048 signed the same input with RSASSA-PSS (PS256) and
    // with PKCS1-v1_5 and SHA-512 (RS512).
    final codec = JwtCodec(
      keys: [
        RsaJwtKey.fromJwk({
          'kty': 'RSA',
          'kid': 'rsa2048',
          'n': _openssl.first.n,
          'e': 'AQAB',
        }),
      ],
    );
    for (final token in [_pss, _sha512]) {
      await expectLater(
        codec.verify(token),
        throwsA(
          isA<JwtException>().having(
            (e) => e.message,
            'message',
            'Invalid signature.',
          ),
        ),
      );
    }
  });
}

Uint8List _hex(String text) => Uint8List.fromList([
  for (var i = 0; i < text.length; i += 2)
    int.parse(text.substring(i, i + 2), radix: 16),
]);

/// Public keys and tokens; the private keys were thrown away.
const List<({String kid, String n, String token})> _openssl = [
  (
    kid: 'rsa2048',
    n:
        'm9o8IFeE9UX5hHnv7s8gjehXz5cTuZtG5gIMe00dhIFfJJMse9t34HksJG6w0NPTxg'
        'XWjn5x8bUpKJmrxGsnpRn1whlON_9VAVStUsCr0G3yi1eNViboPYiNrodnYxwNXtx-'
        'xBcJt4_J3BcVvJR_WFTkVWe7zlZ0gAy_WrwEh1l4DcbPAp8pycJ9AEw72DVBlwM2mu'
        'gpzbOqeC0eKdvKNbf9CoU-d9wbqUyBTcZsrHaV5PdBZXPT2n0xqncOJifyx5HbEUGQ'
        'AP8Guinj2lgt-up-IuQvdbQn3r25_mWXkhAVjVtHYDeupbTtlMirN8clJI_-3vgN-X'
        'viUVMM_HCT0Q',
    token:
        'eyJhbGciOiJSUzI1NiIsInR5cCI6IkpXVCIsImtpZCI6InJzYTIwNDgifQ.eyJpc3M'
        'iOiJodHRwczovL2lzc3Vlci5leGFtcGxlIiwiYXVkIjoibXktYXBwIiwic3ViIjoib'
        '3BlbnNzbCIsImlhdCI6MTc5NjAwMDAwMCwiZXhwIjo0MTAyNDQ0ODAwfQ.E5c9h40M'
        'A80Y9Z1ZPzhet38jAor8WFj0IxUfaEzlFcBbGak2hfiLAmFoxqQ7AjrfZj_LJjQU9Y'
        'sHeI-ZTQOL4cdF6nr1qrz72Ypomh8kLImNoejJzgk0LJRIbAMA2U40jYVv4ueyy8Sn'
        'fRCVdlG_VoCHK9a0i9hmwnmzn42xasncril6plovckwcxssEOeJfj1zII8h2AzwCcj'
        'WhYdzxrgdVGBhsDkkFqMCGjNkdyRF1NlZjU77LuFUJebT8SN4DtECLbJpq3Ot-6BcC'
        'D-8mLAzCw05-hty8i_9FvIBAFcTMlmAfnWpgP3_3jikj5s95kaNoL92vQGtPEUc4xx'
        'uqxA',
  ),
  (
    kid: 'rsa3072',
    n:
        'qYqwlGZFr4uutqV92LBYemH7rYAKkyw2CbRG1Fm4mHV5-_0UUZsTFtz4EaOw2N5yfD'
        'WDU0k0yh4Ni59urMjl9FU8EpqvJs8Xif7riWs1nbzAWKoMhzRKmkt7PJ6Vop4lMqGH'
        'Rg4BJNYzxGio2l7tyysuk4MwXeHK0eDxr5S0WIJI-I-czwxlfnq5vuxf45XdOF3Yfy'
        'HNjYwMnZGF7Wnra_DwJjRJ9yBf_Yu-WKJLrlnr64M8tNW-Y6c-zJYHYiIyfGM-O_mJ'
        'y-DdXhh7EsOQJT0VqQnLfeLVrQ3l2DrCiBIpX2-0WtG-SPvmBT-pYTNrqKsLjW7vDI'
        'BcCbCqu5iZO77F0to4vAcS35H8v84QvY0YT3aNiFHs8XldmC78EwVShtysr8pIr3wf'
        '1pOMK-JicpxRanLQZcxntaMfTFNwgz23yQUDVI9RMfqVPG_9oYfTz1vflpDiXXNG0L'
        'y6sYF2jyXN-3dG5w7nqESnqnkb3PrcIYRd7uf7QxmP5METKLh7',
    token:
        'eyJhbGciOiJSUzI1NiIsInR5cCI6IkpXVCIsImtpZCI6InJzYTMwNzIifQ.eyJpc3M'
        'iOiJodHRwczovL2lzc3Vlci5leGFtcGxlIiwiYXVkIjoibXktYXBwIiwic3ViIjoib'
        '3BlbnNzbCIsImlhdCI6MTc5NjAwMDAwMCwiZXhwIjo0MTAyNDQ0ODAwfQ.h3N2J_75'
        'Dy6KLzxtFt_Xqr0WwFI2j2nln4fr8pw7YwwWoWCDu5luyDKMh1nkDLyQNQ_UlitBYO'
        'pdMea7N9khi_TfG4ULv27T77OF7TqbYmIW7bjo31F9Ixl-_MHuHgkGdZr8Cqw8yghM'
        'DZmfgiyXjttoKmx6N6ktTExQ4zG4K0frLaNrrrZl4OWwYzQIAyZzVTMtMO8ofiNqw7'
        'gy5wBJbQZCaXQBY8QfWAcdx4av1g4487Aw0xb3Mx_KDUJ_F485a7Qy4_GDpFoS90Xy'
        'to8s6K8-_vwpX53p9prKZ1Ci7dT62Ts6LbQn9lXgCFKvgRlAjJRb3N3ixiMRscT8kt'
        'sda8QsAe28OdQ8gtIMf3hIlWmUx0VjO0Ue9uMKcwoog7mjtIIpRMrYJckv9ExRn_3L'
        '0XVI_ZrKgsNEr1lKsxTa3C8rXxz4LVB5j_w6iKZE8O8uMXHwTU89Go8EvGhOyNL-V-'
        'quaiVl_M_V3wavwsMXqgWhlQjZh9ZmTBOnn7inWwih',
  ),
  (
    kid: 'rsa4096',
    n:
        '29DLC2J66CB4NVmejlBH5Iv65MW9rBXIoX2itQ5YHh79JiWIFp8Lv1M8ooysA66lZd'
        'PcJdiQf9ClmYU_F_MIolihZZ1wNK52Au9on1dvlfYuDg76HYOJe-NBTzS90QxOGl0y'
        'bhFSF3Wq5qo83fsuPuMMZgH1e22W2eMaBavAwbR7tyG9-Uj-YKtov_ZSylaa2YGzyM'
        'Qv-WSGDu1CVRKhmNXxTYHekIMB3OG0HR_UVORb-Gk8kGVeiNUeen2_UHIoytxkUrc2'
        '5r6CsXK7XZ_h6r8wZrfq7sYapa-2UCZFpTYuk2yw6kjP1RrZ4FaND_ylBKyVhA4vTa'
        '3-3gg8ObXTRA2a0k6uh5LbNugtEz_T7rvCr7LL4BTdC-DagZhweLflBk06ZSo3oVn_'
        'zuRhS7xV4qOtWbx7m1gQHM_nPeCLrbsQ0tanqudaIc085WThcs4KIHDNbJni8_aJRw'
        'T81tzfbkxsx1dAjTyTzOd_5-Kn0liUu-HYsSOXQgD9RXSasJX1wuJB9BYptJvwAAQ5'
        'jtxB2qxU-hDj2V5g_5-8E3DhEDeOWRNvDCXu7MQEzeVTjGfDEKuSVibAXgHx1KX0g5'
        'OWbnfEEMHEbIfkK6H0FGar8MnhhW-vLXm1K9IrxN7UD8QJB1tAEiWFiyrC4U7sqjV1'
        'fctmg4vrsVWlbEN7MT9er-M',
    token:
        'eyJhbGciOiJSUzI1NiIsInR5cCI6IkpXVCIsImtpZCI6InJzYTQwOTYifQ.eyJpc3M'
        'iOiJodHRwczovL2lzc3Vlci5leGFtcGxlIiwiYXVkIjoibXktYXBwIiwic3ViIjoib'
        '3BlbnNzbCIsImlhdCI6MTc5NjAwMDAwMCwiZXhwIjo0MTAyNDQ0ODAwfQ.rbW9kiQz'
        '6h7U10QAPFUbr8qe4EtNl43mKKaYtezrZjbGSDLikezvpB7GoRSCoSmNR-7OK6Rhqc'
        'VEcLotEL65olRQ-rMjSxMKsOiYCnnVPZcmVVuX7SUNQwlMeffXIuRDjThosWgOuAwg'
        'FTMnoYZZ02v4VEIpgN6de793s5fUEvIBu7bdawQ1dScdNRjx_aNmWBrKz-0AtPGPMv'
        '6vOAYMDDNkxw-VGcK-lmSn7azUINZMsMTPXTXYz352cP-aXjzFEfKo7bZxQ4a-ahns'
        '2diSRATu8T6l2opEds6o1pK07v3JfkXuLBWADiQ7Q2KRQj-vsnWmhKt8G_AbkDJ7XP'
        'i41aYKZO5jGmHjozucC18Wh7DbEBQthEzneaGv5aXA7OJG2LUCbkgy2AyN2zDLdhCK'
        'lONQmWp1SY9pHtmgBZs2zsDJCFd7NkylhG6S5Yy2-ka396OvGW9hhDOAUfVegW4F0s'
        's6mscyhnp6q8DwzACmY-GlTi13Dg5Ov5RJiNDASogLZ6UEKpSO33Yb4Z5VkLxog9cw'
        '_kq_Frd9jC2kYzu914Dq4cA0PlMpJjjTISsd3MbYAfkGcKLjTXfgBd7__PdQv1m4HF'
        'RU-LVWlvsPnI307tT1s_grAMltdwy_VQCpJIaRcygW7L2lhFJUT9qNcbYtDEOfLSYp'
        'wsffWpJpC-Gjpoo',
  ),
];

const String _pss =
    'eyJhbGciOiJSUzI1NiIsInR5cCI6IkpXVCIsImtpZCI6InJzYTIwNDgifQ.eyJpc3M'
    'iOiJodHRwczovL2lzc3Vlci5leGFtcGxlIiwiYXVkIjoibXktYXBwIiwic3ViIjoib'
    '3BlbnNzbCIsImlhdCI6MTc5NjAwMDAwMCwiZXhwIjo0MTAyNDQ0ODAwfQ.AE9shbQ3'
    'd0aKF2ijMeOJeFFfBlTXkqzKX7pIS5rp4JbqkRemC92urtnybQZdqEBUmpeA_TWl7c'
    '1ICLqFBeNnCtg3PUTNI1ndtFDEh0clkrAYv1v1LURwl_kjADB0pY0t0Lc6hlNFK-mA'
    'XN0T560pDfEJeB7On1z1VZoZrtn6Y1qJdE7LC_uQfpqBZ0K6yy-4QZXtSKShWayWGv'
    'cINPKwtjvu47Nio0PFRrUCwWk8LXfE9IpKJS17u50m2TgxEnsTIY_iK4h4kcn_Br3V'
    'RwG0vFm-DrcyqcOH_JoS3vdzIqaRKGZgh9I-pn2jq-J_PEEyMYDznPpp-TJpJgf_yL'
    'K3-A';

const String _sha512 =
    'eyJhbGciOiJSUzI1NiIsInR5cCI6IkpXVCIsImtpZCI6InJzYTIwNDgifQ.eyJpc3M'
    'iOiJodHRwczovL2lzc3Vlci5leGFtcGxlIiwiYXVkIjoibXktYXBwIiwic3ViIjoib'
    '3BlbnNzbCIsImlhdCI6MTc5NjAwMDAwMCwiZXhwIjo0MTAyNDQ0ODAwfQ.VVgKjPCo'
    'gRNOL5XJdC_SrQ2K2xK5-9auI3D105-MkQ1PdqyCo8CmNUHB7ET89f0dk5JaPKfLSa'
    'bSlm-c1WahlFNXUXCrh1JI9maj-Cg2K3hDd5-xmt9zc9on7XOy8Tiq7OgepTKkeGqP'
    '1o1AkJbpE4R5JZV6Uqdn8Q6nxvY7tAn-v6vQu-pxT3hrxMAH2gSM7Pk651KXqR-Nt9'
    'td57W50Q46nRcfLlrIasV7hbz_KhOGM_OAdOBbTzwRrkGc8ApUMT72Jy0O7FOztgoa'
    'JX-0k3PW8RbrkHi9I2dO_a6BDrI90xHzksynJYRiNNV4z9-XvdemwWroOqD2pWtLuL'
    'lNKg';
