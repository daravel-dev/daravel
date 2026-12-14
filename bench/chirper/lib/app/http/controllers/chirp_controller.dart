import 'package:daravel/daravel.dart';

import '../../models/models.dart';

/// Laravel's Chirper `ChirpController`: the feed, 50 chirps a page with
/// their authors, newest first, and one chirp with its author.
final class ChirpController {
  /// `GET /api/v1/chirps`: Laravel's length-aware paginator JSON.
  Future<LengthAwarePaginator<Chirp>> index(Request request) => Chirp.query()
      .with_([Chirp.rels.author])
      .orderByDesc(Chirp.cols.id)
      .paginate(perPage: 50);

  /// `GET /api/v1/chirps/{chirp}`, bound by route model binding.
  Future<Chirp> show(Request request) async {
    final chirp = request.binding<Chirp>('chirp');
    await chirp.loadAuthor();
    return chirp;
  }
}
