import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:dartisan_cli/dartisan_cli.dart';

import 'interacts_with_media.dart';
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
        final files = await disk.files('${item.directory}/conversions');
        final expected = _conversionsOf(owner, item);
        if (expected.containsAll(files)) {
          continue;
        }
        // Renamed since the page was read, its files have other names now.
        // Those of one that is deleted are looked at below.
        final row = await Media.query().whereKey(item.id).first();
        if (row == null) {
          continue;
        }
        expected.addAll(_conversionsOf(owner, row));
        for (final file in files) {
          if (!expected.contains(file)) {
            await remove(file);
          }
        }
      }
      return true;
    });

    // Directories named after a media id that no row has any more, whatever
    // disk the row names: another application may call this one otherwise.
    final directories = [
      for (final directory in await disk.directories(
        MediaLibrary.config.prefix,
      ))
        if (_mediaIdOf(directory) case final id?) (id, directory),
    ];
    for (var from = 0; from < directories.length; from += _chunk) {
      final part = directories.skip(from).take(_chunk).toList();
      final kept = {
        for (final row
            in await DB
                .table('media')
                .whereIn('id', [for (final (id, _) in part) id])
                .select(['id'])
                .get())
          int.parse('${row['id']}'),
      };
      for (final (id, directory) in part) {
        if (kept.contains(id)) {
          continue;
        }
        if (await _whyLeft(disk, directory) case final reason?) {
          stdout.writeln('Left $directory: $reason.');
        } else {
          await remove(directory, directory: true);
        }
      }
    }
    stdout.writeln('${dryRun ? 'Would delete' : 'Deleted'} $deleted path(s).');
    return 0;
  });
}

/// The files of the conversions that [owner] defines for [media].
Set<String> _conversionsOf(InteractsWithMedia owner, Media media) => {
  for (final conversion in MediaLibrary.conversionsOf(owner, media))
    if (conversion.shouldBePerformedOn(media.collectionName))
      media.path(conversion.name),
};

/// How long a directory without a row is left alone after a file in it was
/// written: the row may be of a transaction that has not ended.
const Duration _unended = Duration(hours: 1);

/// The media id that [directory] is named after, written as the library
/// writes one: `7`, not `0007`.
int? _mediaIdOf(String directory) {
  final name = directory.split('/').last;
  final id = int.tryParse(name);
  return id != null && id > 0 && '$id' == name ? id : null;
}

/// Why `media:clean` leaves [directory], which no row of `media` has; null
/// when it looks as one of a media that is gone: exactly one file, and beside
/// it only the directories of the conversions and of Spatie's responsive
/// images. One of another application that looks so is not told apart.
Future<String?> _whyLeft(Disk disk, String directory) async {
  final files = await disk.files(directory, true);
  if (files.isEmpty) {
    return 'it holds no file, or one that is still written';
  }
  var originals = 0;
  for (final file in files) {
    final inside = file.substring(directory.length + 1).split('/');
    if (inside.length == 1) {
      originals++;
    } else if (inside.first != 'conversions' &&
        inside.first != 'responsive-images') {
      return 'it is not a directory of the media library';
    }
  }
  if (originals == 0) {
    return 'it holds no file beside its conversions, as that of a media does';
  }
  if (originals > 1) {
    return 'it is not a directory of the media library';
  }
  final since = Clock.now().subtract(_unended);
  for (final file in files) {
    if ((await disk.lastModified(file)).isAfter(since)) {
      return 'it was written within the last hour, and its transaction may '
          'not have ended';
    }
  }
  return null;
}
