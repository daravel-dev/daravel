import 'package:daravel/daravel.dart';
import 'package:chirper/app/http/controllers/chirp_controller.dart';
import 'package:chirper/app/http/controllers/ping_controller.dart';
import 'package:chirper/app/models/models.dart';

/// API routes, mounted under `/api/v1` (`apiPrefix` in bootstrap/app.dart),
/// as Laravel's Chirper mounts them.
void apiRoutes(Router router) {
  final chirps = ChirpController();

  router.bindModel('chirp', Chirp.definition);
  router.get('/ping', PingController().ping).name('ping');
  router.get('/chirps', chirps.index).name('chirps.index');
  router.get('/chirps/{chirp}', chirps.show).name('chirps.show');
}
