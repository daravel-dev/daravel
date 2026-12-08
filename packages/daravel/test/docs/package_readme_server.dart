// The `bin/server.dart` of the README of package:daravel (README.md and
// README.id.md of packages/daravel include the region). The test of the
// README, package_readme_examples_test.dart, calls its routes.
// #region readme-server
import 'dart:io';

import 'package:daravel/daravel.dart';

Application createApp() => Application.configure(basePath: '.')
    .withRouting(
      api: (router) {
        router.get('/ping', (_) => {'status': 'ok', 'framework': 'Daravel'});
        router.post('/echo', (request) async {
          final data = await request.validate({
            'message': Rules.required().string(),
          });
          return data.toMap();
        });
      },
    )
    .create();

Future<void> main() async {
  exitCode = await Application.serveWith(createApp);
}

// #endregion readme-server
