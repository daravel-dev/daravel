import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:dartisan_cli/dartisan_cli.dart';

import 'media.dart';
import 'media_library.dart';

/// The `media:*` commands, for `bootstrap/commands.dart`.
const List<CommandFactory> mediaLibraryCommands = [
  MediaRegenerateCommand.new,
  MediaCleanCommand.new,
];

/// How many rows of `media` a command reads at once.
const int _chunk = 500;

/// `media:regenerate [modelType] [--ids=1,2] [--only=thumb] [--only-missing]`
/// (Spatie's): generates the conversions again, here and now, after their
/// definitions changed.
final class MediaRegenerateCommand extends DaravelCommand {
  /// The `dartisan media:regenerate` command.
  MediaRegenerateCommand(super.createApp) {
    argParser
      ..addOption('ids', help: 'Only these media ids, comma separated.')
      ..addOption('only', help: 'Only these conversions, comma separated.')
      ..addFlag(
        'only-missing',
        negatable: false,
        help: 'Skip conversions that were generated and still exist.',
      );
  }

  @override
  String get name => 'media:regenerate';

  @override
  String get description => 'Regenerate the derived images of media.';

  @override
  Future<int> run() => withApp((app) async {
    final results = argResults!;
    List<String>? list(String option) => (results[option] as String?)
        ?.split(',')
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toList();
    var query = Media.query();
    final type = results.rest.firstOrNull;
    if (type != null) {
      query = query.where('model_type', type);
    }
    final ids = list('ids');
    if (ids != null) {
      query = query.whereIn('id', ids.map(int.parse).toList());
    }
    var done = 0;
    var failed = 0;
    await query.chunkById(_chunk, (page) async {
      for (final media in page) {
        try {
          await MediaLibrary.performConversions(
            media,
            only: list('only'),
            onlyMissing: results['only-missing'] as bool,
            now: true,
            urgent: false,
          );
          done++;
        } on Object catch (error) {
          failed++;
          stderr.writeln('Media ${media.id} (${media.fileName}): $error');
        }
      }
      return true;
    });
    stdout.writeln(
      'Regenerated $done media${failed > 0 ? ', $failed failed' : ''}.',
    );
    return failed > 0 ? 1 : 0;
  });
}

/// `media:clean [--dry-run] [--disk=public] [--force]` (Spatie's): deletes
/// conversion files no conversion defines any more, and media directories
/// whose row is gone.
final class MediaCleanCommand extends DaravelCommand {
  /// The `dartisan media:clean` command.
  MediaCleanCommand(super.createApp) {
    argParser
      ..addOption('disk', help: 'The disk to clean; MEDIA_DISK by default.')
      ..addFlag(
        'dry-run',
        negatable: false,
        help: 'List what would be deleted.',
      )
      ..addFlag(
        'force',
        negatable: false,
        help: 'Required when APP_ENV=production.',
      );
  }

  @override
  String get name => 'media:clean';

  @override
  String get description =>
      'Delete obsolete conversions and files without a media row.';

  @override
  Future<int> run() => withApp((app) async {
    final results = argResults!;
    final dryRun = results['dry-run'] as bool;
    if (!dryRun &&
        app.config.section<AppConfig>().isProduction &&
        !(results['force'] as bool)) {
      stderr.writeln(
        'media:clean deletes files; pass --force to run it in production.',
      );
      return 1;
    }
    final diskName = results['disk'] as String? ?? MediaLibrary.config.diskName;
    final disk = Storage.disk(diskName);
    var deleted = 0;

    Future<void> remove(String path, {bool directory = false}) async {
      deleted++;
      stdout.writeln('${dryRun ? 'Would delete' : 'Deleted'} $path');
      if (!dryRun) {
        await (directory ? disk.deleteDirectory(path) : disk.delete(path));
      }
    }

    // Conversions no longer defined, of media on this disk.
    await Media.query().where('conversions_disk', diskName).chunkById(_chunk, (
      page,
    ) async {
      for (final item in page) {
        final owner = await MediaLibrary.ownerOf(item);
        if (owner == null) {
          continue;
        }
        final expected = {
          for (final conversion in MediaLibrary.conversionsOf(owner, item))
            if (conversion.shouldBePerformedOn(item.collectionName))
              item.path(conversion.name),
        };
        for (final file in await disk.files('${item.directory}/conversions')) {
          if (!expected.contains(file)) {
            await remove(file);
          }
        }
      }
      return true;
    });

    // Directories named after a media id that no row has any more.
    final directories = [
      for (final directory in await disk.directories(
        MediaLibrary.config.prefix,
      ))
        if (int.tryParse(directory.split('/').last) case final id?)
          (id, directory),
    ];
    for (var from = 0; from < directories.length; from += _chunk) {
      final part = directories.skip(from).take(_chunk).toList();
      final kept = {
        for (final row
            in await DB
                .table('media')
                .whereIn('id', [for (final (id, _) in part) id])
                .whereNested(
                  (q) => q
                      .where('disk', diskName)
                      .orWhere('conversions_disk', diskName),
                )
                .select(['id'])
                .get())
          int.parse('${row['id']}'),
      };
      for (final (id, directory) in part) {
        if (!kept.contains(id)) {
          await remove(directory, directory: true);
        }
      }
    }
    stdout.writeln('${dryRun ? 'Would delete' : 'Deleted'} $deleted path(s).');
    return 0;
  });
}
