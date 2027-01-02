import 'package:daravel/daravel.dart';

/// `config/media-library.php` (spatie/laravel-medialibrary v11), with its
/// environment variables.
final class MediaLibraryConfig implements ConfigSection {
  /// Media library settings; usually from `.env` (`MEDIA_*`).
  const MediaLibraryConfig({
    this.diskName = 'public',
    this.maxFileSize = 10 * 1024 * 1024,
    this.queueName,
    this.queueConversionsByDefault = true,
    this.prefix = '',
    this.versionUrls = false,
    this.disallowedExtensions = defaultDisallowedExtensions,
    this.maxImagePixels = defaultMaxImagePixels,
    this.maxImageFrames = defaultMaxImageFrames,
    this.maxConcurrentConversions = defaultMaxConcurrentConversions,
    this.maxQueuedConversions = defaultMaxQueuedConversions,
    this.conversionTimeout = defaultConversionTimeout,
    this.downloaderAllowsHttp = false,
    this.downloaderConnectTimeout = const Duration(seconds: 10),
    this.downloaderTimeout = const Duration(seconds: 30),
    this.temporaryUrlDefaultLifetime = const Duration(minutes: 5),
    this.checkNameMatchesContent = true,
  });

  /// The settings in `MEDIA_*`.
  ///
  /// `MEDIA_MAX_IMAGE_PIXELS`, `MEDIA_MAX_IMAGE_FRAMES`,
  /// `MEDIA_MAX_CONCURRENT_CONVERSIONS`, `MEDIA_DOWNLOADER_CONNECT_TIMEOUT`,
  /// `MEDIA_DOWNLOADER_TIMEOUT` or `MEDIA_TEMPORARY_URL_DEFAULT_LIFETIME`
  /// below 1, or `MEDIA_CONVERSION_MAX_QUEUE` or `MEDIA_CONVERSION_TIMEOUT`
  /// below 0, stops the boot with a [ConfigException].
  /// `MEDIA_CONVERSION_MAX_QUEUE=none` (or 0) sets no limit.
  factory MediaLibraryConfig.fromEnv(Env env) {
    final queue = env.maybeString('MEDIA_QUEUE');
    int atLeast(int least, String key, int fallback) {
      final value = env.integer(key, fallback);
      if (value < least) {
        throw ConfigException('$key must be at least $least, not $value.');
      }
      return value;
    }

    int atLeastOne(String key, int fallback) => atLeast(1, key, fallback);
    final timeout = atLeast(
      0,
      'MEDIA_CONVERSION_TIMEOUT',
      defaultConversionTimeout.inSeconds,
    );

    return MediaLibraryConfig(
      diskName: switch (env.maybeString('MEDIA_DISK')?.trim().toLowerCase()) {
        null || '' || 'null' || '(null)' => 'public',
        _ => env.string('MEDIA_DISK'),
      },
      maxFileSize: env.integer('MEDIA_MAX_FILE_SIZE', 10 * 1024 * 1024),
      queueName: queue == null || queue.isEmpty ? null : queue,
      queueConversionsByDefault: env.boolean(
        'QUEUE_CONVERSIONS_BY_DEFAULT',
        true,
      ),
      prefix: env.string('MEDIA_PREFIX', ''),
      versionUrls: env.boolean('MEDIA_VERSION_URLS', false),
      maxImagePixels: atLeastOne(
        'MEDIA_MAX_IMAGE_PIXELS',
        defaultMaxImagePixels,
      ),
      maxImageFrames: atLeastOne(
        'MEDIA_MAX_IMAGE_FRAMES',
        defaultMaxImageFrames,
      ),
      maxConcurrentConversions: atLeastOne(
        'MEDIA_MAX_CONCURRENT_CONVERSIONS',
        defaultMaxConcurrentConversions,
      ),
      maxQueuedConversions:
          env.maybeString('MEDIA_CONVERSION_MAX_QUEUE')?.trim().toLowerCase() ==
              'none'
          ? null
          : switch (atLeast(
              0,
              'MEDIA_CONVERSION_MAX_QUEUE',
              defaultMaxQueuedConversions,
            )) {
              0 => null,
              final int n => n,
            },
      conversionTimeout: timeout == 0 ? null : Duration(seconds: timeout),
      downloaderAllowsHttp: env.boolean('MEDIA_DOWNLOADER_ALLOW_HTTP', false),
      downloaderConnectTimeout: Duration(
        seconds: atLeastOne('MEDIA_DOWNLOADER_CONNECT_TIMEOUT', 10),
      ),
      downloaderTimeout: Duration(
        seconds: atLeastOne('MEDIA_DOWNLOADER_TIMEOUT', 30),
      ),
      temporaryUrlDefaultLifetime: Duration(
        minutes: atLeastOne('MEDIA_TEMPORARY_URL_DEFAULT_LIFETIME', 5),
      ),
      checkNameMatchesContent: env.boolean(
        'MEDIA_CHECK_NAME_MATCHES_CONTENT',
        true,
      ),
    );
  }

  /// Spatie's `FileAdder::$defaultDisallowedExtensions`: refused in any
  /// segment of a file name, so `shell.php.jpg` is refused too.
  static const List<String> defaultDisallowedExtensions = [
    'php', 'php3', 'php4', 'php5', 'php6', 'php7', 'php8', //
    'phtml', 'phtm', 'pht', 'phps', 'phar', //
    'shtml', 'shtm', 'stm', //
    'htaccess', 'htpasswd', //
    'cgi', 'pl', 'asp', 'aspx', 'jsp', 'jspx',
  ];

  /// The disk of files that choose none (`MEDIA_DISK`, `public`).
  final String diskName;

  /// The largest file accepted, in bytes (`MEDIA_MAX_FILE_SIZE`, 10 MiB as
  /// Spatie's `max_file_size`).
  final int maxFileSize;

  /// The queue of conversion jobs (`MEDIA_QUEUE`); the default queue when
  /// null.
  final String? queueName;

  /// Whether conversions run on the queue unless one says `nonQueued()`
  /// (`QUEUE_CONVERSIONS_BY_DEFAULT`, true).
  final bool queueConversionsByDefault;

  /// A directory in front of every media directory (`MEDIA_PREFIX`).
  final String prefix;

  /// Appends `?v=<updated_at>` to URLs (`MEDIA_VERSION_URLS`, Spatie's
  /// `version_urls`).
  final bool versionUrls;

  /// Extensions refused whatever the collection accepts.
  final List<String> disallowedExtensions;

  /// [maxImagePixels] by default: 40 million, a 7 680 x 5 200 photo. The
  /// photos of a 24 or 33 MP camera fit; the full-size photos of a 45 MP
  /// camera, or a phone's 48 MP mode, need it raised. The limit bounds the
  /// buffers of the decoded image; metadata has limits of its own (16 MiB
  /// counted for each frame, 65 536 directory entries). Converting one
  /// image at this limit peaked at 470 MiB at most in measurements with
  /// `package:image` 4.13.1 (a deflate-compressed TIFF; a baseline 40 MP
  /// JPEG at 130 MiB), and at 592 MiB with its metadata at those limits
  /// too.
  static const int defaultMaxImagePixels = 40000000;

  /// [maxImageFrames] by default: 40 seconds of animation at 25 frames a
  /// second.
  static const int defaultMaxImageFrames = 1000;

  /// [maxConcurrentConversions] by default: two of the framework's
  /// `Concurrency` workers (at most four by default) busy with images, the
  /// others free for the application's own tasks.
  static const int defaultMaxConcurrentConversions = 2;

  /// [maxQueuedConversions] by default. With the default two turns, a
  /// 24 MP photo's three conversions took about 2 seconds a turn in our
  /// measurements, so the last of 64 media waits about a minute; each one
  /// waiting holds its original in memory (64 files of the 10 MiB
  /// `MEDIA_MAX_FILE_SIZE` allows are 640 MiB).
  static const int defaultMaxQueuedConversions = 64;

  /// [conversionTimeout] by default: two minutes, some 30 times what the
  /// conversions of a media at [defaultMaxImagePixels] took in our
  /// measurements (2.5 to 3.7 seconds for three to five conversions of a
  /// 40 MP photo). A backstop for a file whose conversion takes long in a
  /// way the checks before decoding do not foresee: the worker converting
  /// it is stopped (its isolate is killed) instead of holding a turn for
  /// as long as the decoder runs.
  static const Duration defaultConversionTimeout = Duration(minutes: 2);

  /// The most pixels an image may declare for its conversions to run
  /// (`MEDIA_MAX_IMAGE_PIXELS`), read from the file's header before
  /// anything is decoded, and counted as 8-bit RGBA, 4 bytes each: width x
  /// height, times the frames of an animation, the pages of a TIFF added
  /// up, and a pixel that decodes to more than 4 bytes counts as its bytes
  /// over 4 (a 16-bit RGBA PNG twice, a 32-bit RGBA TIFF four times, a
  /// 64-bit float one 32 times); a pixel of fewer counts as one. The buffer
  /// a TIFF is decoded into, a strip or a tile at a time, is held to it
  /// too, and so is each image a conversion makes, resized, cut or on a
  /// canvas, before it is made. A larger image is refused with
  /// `ImageTooLargeException`. A PNG of one megabyte can declare
  /// 16 000 x 16 000 pixels, a gigabyte once decoded; one of 159 bytes and
  /// 1 x 40 000 pixels, resized to a width of 100, 100 x 4 000 000.
  final int maxImagePixels;

  /// The most frames an image may hold for its conversions to run
  /// (`MEDIA_MAX_IMAGE_FRAMES`), read from its header as well.
  final int maxImageFrames;

  /// How many media an isolate converts at once
  /// (`MEDIA_MAX_CONCURRENT_CONVERSIONS`), each decoding its image once for
  /// all of its conversions made at that time; the others wait their
  /// turn, the `nonQueued()` conversions of an upload, and its queued ones
  /// the sync queue runs while it waits, ahead of queued conversions on
  /// other queues and `media:regenerate`. A `convertImage` call takes a
  /// turn of its own. With `serve --isolates=N` each isolate has its own
  /// count.
  final int maxConcurrentConversions;

  /// How many turns may wait to convert in an isolate
  /// (`MEDIA_CONVERSION_MAX_QUEUE`, 64); past it the conversions of a media
  /// fail at once with `ConversionQueueFullException`: an upload before it
  /// is stored, a stored media before its original is read. Null sets no
  /// limit: every media waits for its turn, as in 1.28. The environment's
  /// `none` and 0 both read as null, as `HASH_QUEUE=0` does; here 0 is a
  /// limit, and lets no turn wait: a media is refused unless a turn is
  /// free.
  ///
  /// A media is one turn. A `convertImage` call waits for a turn too, and
  /// counts against the limit while it waits, since it holds its image in
  /// memory as a waiting media holds its original; but it is never
  /// refused, as it was not in 1.28: it has no setting of its own.
  final int? maxQueuedConversions;

  /// How long the conversions of one media may take once they have their
  /// turn, the wait for a worker of the framework's pool included; the
  /// wait for the turn is not, [maxQueuedConversions] bounds it
  /// (`MEDIA_CONVERSION_TIMEOUT`, in seconds, 120 by default
  /// ([defaultConversionTimeout]); 0, or null in code, for no limit, as
  /// in 1.29). Past it they fail with a `TimeoutException`, and a
  /// worker still converting is stopped and replaced. A `convertImage`
  /// call has no limit.
  final Duration? conversionTimeout;

  /// Whether `addMediaFromUrl` downloads `http://` URLs, and follows
  /// redirects from `https://` to `http://` (`MEDIA_DOWNLOADER_ALLOW_HTTP`,
  /// false: `https://` only).
  final bool downloaderAllowsHttp;

  /// How long `addMediaFromUrl` waits for each connection to open and, for
  /// `https://`, end its TLS handshake (`MEDIA_DOWNLOADER_CONNECT_TIMEOUT`,
  /// in seconds, 10 as Laravel's `connect_timeout`); looking up the host
  /// name gets as long.
  final Duration downloaderConnectTimeout;

  /// How long a download of `addMediaFromUrl` may take in all, from the
  /// call to the end of the body, redirects included
  /// (`MEDIA_DOWNLOADER_TIMEOUT`, in seconds, 30 as Laravel's `timeout`).
  final Duration downloaderTimeout;

  /// How long `Media.temporaryUrl` works when no expiration is given
  /// (`MEDIA_TEMPORARY_URL_DEFAULT_LIFETIME`, in minutes, 5 as Spatie's
  /// `temporary_url_default_lifetime`).
  final Duration temporaryUrlDefaultLifetime;

  /// Whether a file whose name and content disagree is refused when either
  /// is a page or an XML document (SVG included), or the name is a
  /// script's and the content neither text nor a script
  /// (`MEDIA_CHECK_NAME_MATCHES_CONTENT`, true). Turned off, an image named
  /// `y.html` is added, and a local public disk, which is served by name,
  /// serves it as a page that runs script in the application's origin: only
  /// for files no user can choose the name and content of. S3 stores the
  /// type of the content either way.
  final bool checkNameMatchesContent;

  @override
  String get key => 'media_library';

  @override
  Map<String, Object?> toMap() => {
    'disk_name': diskName,
    'max_file_size': maxFileSize,
    'queue_name': queueName ?? '',
    'queue_conversions_by_default': queueConversionsByDefault,
    'prefix': prefix,
    'version_urls': versionUrls,
    'disallowed_extensions': disallowedExtensions,
    'max_image_pixels': maxImagePixels,
    'max_image_frames': maxImageFrames,
    'max_concurrent_conversions': maxConcurrentConversions,
    'max_queued_conversions': maxQueuedConversions ?? 'none',
    'conversion_timeout': conversionTimeout?.inSeconds ?? 0,
    'downloader_allows_http': downloaderAllowsHttp,
    'downloader_connect_timeout': downloaderConnectTimeout.inSeconds,
    'downloader_timeout': downloaderTimeout.inSeconds,
    'temporary_url_default_lifetime': temporaryUrlDefaultLifetime.inMinutes,
    'check_name_matches_content': checkNameMatchesContent,
  };
}
