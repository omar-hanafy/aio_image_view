import 'dart:io';

import 'package:aio_image_view/src/caching/cache_config.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

final _versionedBucketName = RegExp(r'^(.+)-v([0-9]+)$');
final Map<String, int> _currentVersions = {
  for (final config in CacheBucketConfig.configs.values)
    if (_versionedBucketName.firstMatch(config.key) case final match?)
      match[1]!: int.parse(match[2]!),
};

/// Deletes older numeric versions of known bucket directories in app-owned
/// roots for the native [operatingSystem].
Future<void> pruneOldCacheDirectories(String operatingSystem) async {
  final roots = [
    getApplicationSupportDirectory,
    // Linux and Windows return a system temporary directory shared by apps.
    if (operatingSystem == 'android' ||
        operatingSystem == 'ios' ||
        operatingSystem == 'macos')
      getTemporaryDirectory,
  ];
  for (final getDirectory in roots) {
    try {
      final directory = await getDirectory();
      if (operatingSystem == 'macos' &&
          p.basename(directory.parent.path) == 'Library' &&
          (p.basename(directory.path) == 'Caches' ||
              p.basename(directory.path) == 'Application Support')) {
        // Foundation can return the shared root for a process without a bundle ID.
        continue;
      }
      await for (final entry in directory.list(followLinks: false)) {
        if (entry is! Directory || !_isOlderBucket(p.basename(entry.path))) {
          continue;
        }
        try {
          await entry.delete(recursive: true);
        } on FileSystemException {
          // An inaccessible bucket can be cleaned up on a later startup.
        }
      }
    } on Object {
      // Path providers and cache directories can be unavailable at startup.
    }
  }
}

bool _isOlderBucket(String name) {
  final match = _versionedBucketName.firstMatch(name);
  if (match == null) return false;
  final active = _currentVersions[match[1]];
  final version = int.tryParse(match[2]!);
  return active != null && version != null && version < active;
}
