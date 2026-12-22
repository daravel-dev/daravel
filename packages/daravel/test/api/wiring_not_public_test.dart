import 'package:analyzer/dart/analysis/analysis_context_collection.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../../../../tool/api/model.dart';

/// What the pool and cache metrics (#689) wire between the framework's own
/// parts stays out of the public API, as the API surface tool lists it
/// (tool/api/model.dart): only what an application uses is public.
void main() {
  late List<String> surface;

  setUpAll(() async {
    final dir = p.normalize(p.absolute('.'));
    final collection = AnalysisContextCollection(includedPaths: [dir]);
    surface = await packageSurface(collection, dir);
  });

  Iterable<String> naming(String what) =>
      surface.where((line) => line.contains(what));

  test('the wiring is not listed', () {
    for (final what in [
      'PoolWaitMetrics',
      'poolWaits',
      'CacheEventSink',
      'EventDispatcherCacheSink',
      'CacheManager.events',
      'CacheRepository.events',
      'CacheRepository.new(events:)',
      'CacheRepository.new(tagNames:)',
      'EventDispatcher.revision',
      'EventDispatcher.isFaking',
      'AppMetrics.watchResources',
    ]) {
      expect(naming(what), isEmpty, reason: what);
    }
  });

  test("the cache counters are read, not written, from outside", () {
    for (final counter in ['hits', 'misses', 'writes', 'forgets']) {
      expect(naming('member CacheStats.$counter '), [
        'member CacheStats.$counter getter -> int',
      ]);
    }
  });

  test('what an application or a driver uses stays', () {
    for (final line in [
      'member AppMetrics.poolWait static method -> LabelledHistogram',
      'member CacheManager.statistics getter -> Map<String, CacheStats>',
      'member CacheRepository.stats field final CacheStats',
      'member DatabaseManager.poolUsage method -> Map<String, PoolUsage>',
      'type PoolReportingDriver abstract interface class implements '
          'DatabaseDriver',
      'type CacheHit final class extends CacheEvent',
    ]) {
      expect(surface, contains(line));
    }
  });
}
