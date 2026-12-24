/// The first-party packages `pub:list`, `pub:search` and `pub:add` know,
/// with what installing each one takes. Kept honest by
/// `test/package_registry_test.dart`, which checks every builder call,
/// `.env` key, migration and command list against the package's source.
library;

/// One first-party package and its installation.
final class PackageManifest {
  /// A first-party package `pub:add` knows how to install.
  const PackageManifest({
    required this.package,
    required this.title,
    required this.category,
    required this.description,
    this.aliases = const [],
    this.registration = const [],
    this.migrations = const [],
    this.commands,
    this.env = const [],
    this.envSet = const [],
    this.next = const [],
    this.delegate,
    this.dev = false,
  });

  /// The pub package (`daravel_permission`).
  final String package;

  /// The name shown in the list.
  final String title;

  /// The group it is listed under.
  final String category;

  /// What it does.
  final String description;

  /// Other names `pub:add` accepts, matched exactly (`rbac`, `roles`).
  final List<String> aliases;

  /// Calls added to the application builder in `bootstrap/app.dart`.
  final List<String> registration;

  /// Migration classes added to `bootstrap/migrations.dart`.
  final List<String> migrations;

  /// The command list added to `bootstrap/commands.dart`, from the
  /// package's `commands.dart` library (`permissionCommands`).
  final String? commands;

  /// `.env` lines documented in `.env.example`; secrets stay empty.
  final List<String> env;

  /// `.env` lines written into `.env.example` as settings, not comments,
  /// above [env]: values an application should state rather than leave
  /// to the package's default (`PERMISSION_GUARD=web`).
  final List<String> envSet;

  /// What to do after installing.
  final List<String> next;

  /// The dartisan command that installs this package instead
  /// (`['db:install', 'pgsql']`).
  final List<String>? delegate;

  /// A `dev_dependencies` package.
  final bool dev;

  /// The short name (`permission` for `daravel_permission`).
  String get id => package.startsWith('daravel_')
      ? package.substring('daravel_'.length)
      : package;

  /// The import line of the package.
  String get import => "import 'package:$package/$package.dart';";

  /// Every name `pub:add` matches exactly, lower case.
  Iterable<String> get names => {id, package, ...aliases};
}

/// The first-party packages, in the order `pub:list` shows them.
const List<PackageManifest> officialPackages = [
  PackageManifest(
    package: 'daravel_sqlite',
    title: 'SQLite',
    category: 'Database',
    description: 'SQLite driver, bundled with the native build',
    aliases: ['sqlite'],
    delegate: ['db:install', 'sqlite'],
  ),
  PackageManifest(
    package: 'daravel_postgres',
    title: 'PostgreSQL',
    category: 'Database',
    description: 'PostgreSQL driver, pooled connections',
    aliases: ['postgres', 'postgresql', 'pgsql', 'pg'],
    delegate: ['db:install', 'pgsql'],
  ),
  PackageManifest(
    package: 'daravel_mysql',
    title: 'MySQL / MariaDB',
    category: 'Database',
    description: 'MySQL and MariaDB driver',
    aliases: ['mysql', 'mariadb'],
    delegate: ['db:install', 'mysql'],
  ),
  PackageManifest(
    package: 'daravel_redis',
    title: 'Redis / Valkey',
    category: 'Infrastructure',
    description:
        'Cache, locks, rate limits, queues and broadcasting across servers',
    aliases: ['redis', 'valkey', 'cluster'],
    delegate: ['redis:install'],
  ),
  PackageManifest(
    package: 'daravel_s3',
    title: 'S3 storage',
    category: 'Storage',
    description:
        'Storage disk on AWS S3, Cloudflare R2, MinIO and compatible stores',
    aliases: ['s3', 'storage', 'r2', 'minio', 'aws', 'bucket', 'cloud'],
    registration: ['.withS3()'],
    env: [
      'FILESYSTEM_DISK=s3',
      'AWS_ACCESS_KEY_ID=',
      'AWS_SECRET_ACCESS_KEY=',
      'AWS_DEFAULT_REGION=us-east-1',
      'AWS_BUCKET=',
      'AWS_ENDPOINT=',
      'AWS_USE_PATH_STYLE_ENDPOINT=false',
    ],
    next: [
      "Set the AWS_* keys in .env; AWS_ENDPOINT for R2 or MinIO.",
      "Storage.disk('s3').put('reports/a.pdf', bytes)",
    ],
  ),
  PackageManifest(
    package: 'daravel_session',
    title: 'Sessions, encrypted cookies and CSRF',
    category: 'Security',
    description:
        "Laravel's sessions (file or database), EncryptCookies and CSRF",
    aliases: ['session', 'sessions', 'csrf', 'cookies'],
    registration: ['.withSession(authenticateSessions: true)'],
    migrations: ['CreateSessionsTable'],
    env: [
      'SESSION_DRIVER=database',
      'SESSION_LIFETIME=120',
      'SESSION_SAME_SITE=lax',
    ],
    next: [
      'dartisan migrate   # creates the sessions table (SESSION_DRIVER=database)',
      'withRouting(web:) without webMiddleware runs the web group '
          '(session, CSRF) on its routes, unless a web route runs a '
          'middleware of the group itself (see the upgrade guide); '
          'webMiddleware names what they run instead',
      "request.session.put('key', value); request.session.token",
    ],
  ),
  PackageManifest(
    package: 'daravel_permission',
    title: 'Roles and permissions',
    category: 'Security',
    description: "Roles and permissions on spatie/laravel-permission's tables",
    aliases: ['permission', 'permissions', 'roles', 'rbac', 'spatie'],
    registration: ['.withPermissions()'],
    migrations: ['CreatePermissionTables'],
    commands: 'permissionCommands',
    envSet: ['PERMISSION_GUARD=web'],
    env: [
      'PERMISSION_CACHE_TTL=5m',
      'PERMISSION_WILDCARD=false',
      'PERMISSION_SUPER_ADMIN_ROLE=',
    ],
    next: [
      'dartisan migrate',
      'Add `with AuthenticatableModel, HasRoles` to your User model.',
      "router.get('/admin', handler).middleware(['auth', 'role:admin'])",
    ],
  ),
  PackageManifest(
    package: 'daravel_activitylog',
    title: 'Activity log',
    category: 'Audit',
    description: "Model change history on spatie/laravel-activitylog's table",
    aliases: ['activitylog', 'activity', 'audit', 'history'],
    registration: ['.withActivityLog()'],
    migrations: ['CreateActivityLogTable'],
    commands: 'activitylogCommands',
    env: [
      'ACTIVITY_LOGGER_ENABLED=true',
      'ACTIVITY_LOGGER_DELETE_RECORDS_OLDER_THAN_DAYS=365',
    ],
    next: [
      'dartisan migrate',
      'Add `with LogsActivity` and `observers: [ActivityLogObserver<Post>()]` to a model.',
    ],
  ),
  PackageManifest(
    package: 'daravel_excel',
    title: 'Excel and CSV',
    category: 'Data',
    description:
        "XLSX and CSV exports and imports with Laravel Excel's concerns",
    aliases: ['excel', 'xlsx', 'csv', 'spreadsheet'],
    commands: 'excelCommands',
    next: [
      'dartisan make:export StudentsExport --model=Student',
      'dartisan make:import StudentsImport --model=Student',
    ],
  ),
  PackageManifest(
    package: 'daravel_log_viewer',
    title: 'Log viewer',
    category: 'Development',
    description: 'A page that reads, filters and follows the log files',
    aliases: ['log-viewer', 'logviewer', 'logs'],
    registration: ['.withLogViewer()'],
    env: [
      'LOG_VIEWER_ENABLED=true',
      'LOG_VIEWER_PATH=/log-viewer',
      'LOG_VIEWER_ALLOW_DELETE=false',
    ],
    next: [
      'Log to a file (LOG_STACK=console,daily), then open /log-viewer.',
      'The log viewer is open in APP_ENV=local only. Outside it, with '
          'sessions (withSession()), sign in and define who may open it '
          "in bootstrap/policies.dart: gate.define('viewLogViewer', "
          '(user, _) => ...).',
      'Without sessions, decide per request in bootstrap/app.dart, for '
          'example on a secret header your proxy adds: '
          'LogViewer.auth((request) => constantTimeEquals('
          "request.header('x-logs-key') ?? '', logsKey)).",
    ],
  ),
  PackageManifest(
    package: 'daravel_pulse',
    title: 'Pulse',
    category: 'Development',
    description: 'A dashboard of requests, slow queries, exceptions and queues',
    aliases: ['pulse', 'monitoring', 'dashboard'],
    registration: ['.withPulse()'],
    env: [
      'PULSE_ENABLED=true',
      'PULSE_PATH=/pulse',
      'PULSE_SLOW_REQUESTS_THRESHOLD=1000',
      'PULSE_SLOW_QUERIES_THRESHOLD=1000',
    ],
    next: [
      'Open /pulse.',
      'The dashboard is open in APP_ENV=local only. Outside it, with '
          'sessions (withSession()), sign in and define who may open it '
          "in bootstrap/policies.dart: gate.define('viewPulse', "
          '(user, _) => ...).',
      'Without sessions, decide per request in bootstrap/app.dart, for '
          'example on a secret header your proxy adds: '
          'Pulse.auth((request) => constantTimeEquals('
          "request.header('x-pulse-key') ?? '', pulseKey)).",
    ],
  ),
  PackageManifest(
    package: 'daravel_horizon',
    title: 'Horizon',
    category: 'Development',
    description:
        'Queue supervisors on worker isolates, auto-scaling and a dashboard',
    aliases: ['horizon', 'supervisor'],
    registration: ['.withHorizon(createApp: createApp)'],
    commands: 'horizonCommands',
    env: [
      'HORIZON_ENABLED=true',
      'HORIZON_PATH=/horizon',
      'HORIZON_HEARTBEAT_MS=1000',
      'HORIZON_KILL_GRACE=10',
      'HORIZON_SHUTDOWN_TIMEOUT=30',
      'HORIZON_IDLE_TX_TIMEOUT=',
    ],
    next: [
      'The dashboard is open in APP_ENV=local only. Outside it, with '
          'sessions (withSession()), sign in and define who may open it '
          "in bootstrap/policies.dart: gate.define('viewHorizon', "
          '(user, _) => ...).',
      'Without sessions, decide per request in bootstrap/app.dart, for '
          'example on a secret header your proxy adds: '
          'HorizonDashboard.auth((request) => constantTimeEquals('
          "request.header('x-horizon-key') ?? '', horizonKey)).",
      'Schedule the metric snapshots in routes/console.dart: '
          "schedule.command('horizon:snapshot').everyFiveMinutes();",
      'Run the workers with dartisan horizon, or beside the server with '
          'dartisan serve --embed-worker=horizon; open /horizon.',
    ],
  ),
  PackageManifest(
    package: 'daravel_reverb',
    title: 'Reverb',
    category: 'Infrastructure',
    description:
        'A Pusher WebSocket server of its own, for several apps, with stats',
    aliases: ['reverb', 'websocket', 'websockets', 'pusher'],
    registration: ['.withReverb()'],
    commands: 'reverbCommands',
    env: [
      'REVERB_SERVER_HOST=0.0.0.0',
      'REVERB_SERVER_PORT=8080',
      'REVERB_SERVER_AUTH=app',
      'REVERB_APPS_PROVIDER=config',
      'REVERB_METRICS_URL=',
    ],
    next: [
      'withReverb() needs .withBroadcasting(...) and REVERB_APP_ID/_KEY/_SECRET.',
      'The /reverb dashboard is open in APP_ENV=local only. Outside it, with '
          'sessions (withSession()), sign in and define who may open it '
          "in bootstrap/policies.dart: gate.define('viewReverb', "
          '(user, _) => ...).',
      'Without sessions, decide per request in bootstrap/app.dart, for '
          'example on a secret header your proxy adds: '
          'ReverbDashboard.auth((request) => constantTimeEquals('
          "request.header('x-reverb-key') ?? '', reverbKey)).",
      'dartisan reverb:start   # beside dartisan serve; Echo connects to REVERB_HOST:REVERB_SERVER_PORT',
      'With reverb:start apart, REVERB_METRICS_URL=http://127.0.0.1:8080/metrics feeds /reverb (METRICS_ENABLED=true).',
      'dartisan reverb:restart after a deploy (or from /reverb); reverb:stats from the command line',
    ],
  ),
  PackageManifest(
    package: 'daravel_payments',
    title: 'Payments',
    category: 'Payments',
    description:
        'Midtrans, Xendit and Stripe, with verified webhooks applied once',
    aliases: ['payments', 'payment', 'midtrans', 'xendit', 'stripe'],
    registration: ['.withPayments()'],
    env: [
      'PAYMENT_GATEWAY=midtrans',
      'MIDTRANS_SERVER_KEY=',
      'MIDTRANS_IS_PRODUCTION=false',
      'XENDIT_SECRET_KEY=',
      'XENDIT_WEBHOOK_TOKEN=',
      'STRIPE_SECRET=',
      'STRIPE_WEBHOOK_SECRET=',
    ],
    next: [
      'Add CreatePaymentTables() to bootstrap/migrations.dart, then migrate.',
      'Point the gateway\'s notification URL at /payments/webhook/<gateway>.',
      'Listen for PaymentPaid to fulfil orders.',
    ],
  ),
  PackageManifest(
    package: 'daravel_medialibrary',
    title: 'Media library',
    category: 'Storage',
    description: "Files and images attached to models, on spatie/laravel-medialibrary's media table",
    aliases: ['medialibrary', 'media-library', 'media', 'uploads'],
    registration: ['.withMediaLibrary()'],
    migrations: ['CreateMediaTable'],
    commands: 'mediaLibraryCommands',
    env: [
      'MEDIA_DISK=public',
      'MEDIA_QUEUE=',
      'QUEUE_CONVERSIONS_BY_DEFAULT=true',
    ],
    next: [
      'dartisan migrate',
      'dartisan storage:link',
      'Add `with InteractsWithMedia` and `observers: [MediaObserver<Post>()]` to a model, and the model to withModels(...).',
    ],
  ),
  PackageManifest(
    package: 'daravel_scout',
    title: 'Scout search',
    category: 'Database',
    description:
        'Laravel Scout on the database: LIKE, full text, and semantic and '
        'hybrid search on pgvector or MariaDB',
    aliases: [
      'scout',
      'search',
      'full-text',
      'semantic-search',
      'vector-search',
    ],
    next: [
      'Mix Searchable into a model and override toSearchableArray',
      "Scout.search(Post.definition, 'laravel').get()",
    ],
  ),
  PackageManifest(
    package: 'daravel_teorion',
    title: 'Query filters',
    category: 'API',
    description: 'Listings filtered, sorted and paged from the query string',
    aliases: ['teorion', 'filters', 'query-filters', 'filter'],
    next: [
      'dartisan make:query-filter Post',
      'Register the filters: .withQueryFilters({Post: PostQueryFilter.new})',
    ],
  ),
  PackageManifest(
    package: 'daravel_mcp',
    title: 'MCP servers',
    category: 'API',
    description:
        "Model Context Protocol servers (laravel/mcp): tools validated by "
        'rules, resources and prompts over Streamable HTTP and stdio',
    aliases: ['mcp', 'laravel-mcp', 'model-context-protocol', 'ai-tools'],
    registration: ['.withMcp()'],
    commands: 'mcpAppCommands',
    env: [
      'MCP_ALLOWED_ORIGINS=',
      'MCP_SESSION_STORE=process',
      'MCP_SESSION_TTL=2h',
    ],
    next: [
      'final shop = McpServerDefinition(name: \'shop\', tools: [...]); '
          'list it in .withMcp(servers: [shop])',
      "router.mcp('/mcp', server: shop).middleware(['auth:token'])",
      'dartisan mcp:app shop   # the same server over stdio',
    ],
  ),
  PackageManifest(
    package: 'daravel_livekit',
    title: 'LiveKit',
    category: 'Media',
    description: 'LiveKit server SDK: access tokens, rooms, verified webhooks',
    aliases: ['livekit', 'webrtc', 'video', 'meeting', 'conference'],
    registration: ['.withLivekit()'],
    env: [
      'LIVEKIT_URL=http://127.0.0.1:7880',
      'LIVEKIT_API_KEY=',
      'LIVEKIT_API_SECRET=',
    ],
    next: [
      'Set LIVEKIT_API_KEY and LIVEKIT_API_SECRET in .env.',
      "Livekit.token(identity: user.uuid, video: VideoGrant(roomJoin: true, room: 'class-7a'))",
    ],
  ),
  PackageManifest(
    package: 'daravel_google',
    title: 'Google',
    category: 'Cloud',
    description:
        'Google Calendar with OAuth refresh and service accounts, Meet links',
    aliases: ['google', 'calendar', 'meet', 'workspace', 'cloud'],
    registration: ['.withGoogle()'],
    env: [
      'GOOGLE_CLIENT_ID=',
      'GOOGLE_CLIENT_SECRET=',
      'GOOGLE_REDIRECT_URI=',
      'GOOGLE_APPLICATION_CREDENTIALS=',
      'GOOGLE_CALENDAR_ID=',
    ],
    next: ['Set the GOOGLE_* keys in .env (OAuth, or a service account file).'],
  ),
  PackageManifest(
    package: 'daravel_teobiefy',
    title: 'Teobiefy',
    category: 'Security',
    description: 'Encrypted API payloads: X25519 handshake, ChaCha20-Poly1305',
    aliases: ['teobiefy', 'encryption', 'handshake', 'payload'],
    registration: ['.withTeobiefy()'],
    env: [
      'LIBSODIUM_SESSION_TTL=1800',
      'LIBSODIUM_PAYLOAD_V2_ENABLED=false',
      'LIBSODIUM_STRICT_PAYLOAD=false',
    ],
    next: [
      "router.post('/api/v1/session-key', Teobiefy.handshake)",
      "Protect routes with the `teobiefy` middleware.",
    ],
  ),
  PackageManifest(
    package: 'daravel_native',
    title: 'Native engine',
    category: 'Server',
    description: 'Experimental native HTTP engine, for use behind a proxy',
    aliases: ['native', 'engine'],
    registration: ['.withNativeEngine()'],
    env: ['DARAVEL_ENGINE=native'],
    next: [
      'DARAVEL_ENGINE=native in .env selects it; io, or nothing, is dart:io.',
      'The first lines of the server say which native library it took.',
      'Build with `dart build cli`: `dart compile exe` cannot run build hooks.',
    ],
  ),
  PackageManifest(
    package: 'daravel_test',
    title: 'Testing toolkit',
    category: 'Development',
    description: 'TestClient, assertions, refreshDatabase, time travel',
    aliases: ['test', 'testing'],
    dev: true,
  ),
  PackageManifest(
    package: 'daravel_lints',
    title: 'Lints',
    category: 'Development',
    description: 'AST lint rules and registry checks (dartisan lint)',
    aliases: ['lints', 'lint'],
    dev: true,
  ),
];

/// The packages [query] names exactly: an id, a package name or an alias,
/// ignoring case. More than one when an alias is shared (`cloud`).
List<PackageManifest> resolvePackages(String query) {
  final wanted = query.trim().toLowerCase();
  return [
    for (final manifest in officialPackages)
      if (manifest.names.any((name) => name.toLowerCase() == wanted)) manifest,
  ];
}

/// The packages matching [query] best first: exact names, then names,
/// titles, categories and descriptions that contain it, then names one or
/// two edits away (a typo). For search and suggestions, never to install.
List<PackageManifest> searchPackages(String query) {
  final wanted = query.trim().toLowerCase();
  if (wanted.isEmpty) {
    return officialPackages;
  }
  final scored = <(PackageManifest, int)>[];
  for (final manifest in officialPackages) {
    final names = manifest.names.map((n) => n.toLowerCase()).toList();
    final text = [
      manifest.title,
      manifest.category,
      manifest.description,
    ].join(' ').toLowerCase();
    final int? score;
    if (names.contains(wanted)) {
      score = 0;
    } else if (names.any((n) => n.contains(wanted))) {
      score = 1;
    } else if (text.contains(wanted)) {
      score = 2;
    } else if (wanted.length >= 4 &&
        names.any(
          (n) => levenshtein(n, wanted) <= (wanted.length >= 7 ? 2 : 1),
        )) {
      score = 3;
    } else {
      score = null;
    }
    if (score != null) {
      scored.add((manifest, score));
    }
  }
  scored.sort((a, b) => a.$2.compareTo(b.$2));
  return [for (final (manifest, _) in scored) manifest];
}

/// The number of single-character edits between [a] and [b].
int levenshtein(String a, String b) {
  var previous = List<int>.generate(b.length + 1, (i) => i);
  for (var i = 1; i <= a.length; i++) {
    final current = List<int>.filled(b.length + 1, 0)..[0] = i;
    for (var j = 1; j <= b.length; j++) {
      final cost = a[i - 1] == b[j - 1] ? 0 : 1;
      current[j] = [
        previous[j] + 1,
        current[j - 1] + 1,
        previous[j - 1] + cost,
      ].reduce((x, y) => x < y ? x : y);
    }
    previous = current;
  }
  return previous[b.length];
}
