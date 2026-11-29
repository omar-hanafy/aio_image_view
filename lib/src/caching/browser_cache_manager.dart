import 'package:aio_image_view/src/caching/cache_config.dart';
import 'package:aio_image_view/src/caching/cache_write_barrier.dart';
import 'package:file/memory.dart';
import 'package:flutter_cache_manager/flutter_cache_manager.dart';

/// A session-local cache manager with separate image files and metadata.
class BrowserCacheManager extends CacheManager
    with ImageCacheManager, TrackedCacheStreams {
  /// Applies [bucket]'s age and capacity limits to an in-memory file system.
  factory BrowserCacheManager(CacheBucketConfig bucket, FileService service) {
    final files = MemoryCacheSystem();
    return BrowserCacheManager._(
      trackCacheWrites(
        Config(
          bucket.key,
          stalePeriod: bucket.stalePeriod,
          maxNrOfCacheObjects: bucket.maxObjects,
          fileSystem: files,
          repo: _BrowserCacheInfoRepository(files),
          fileService: service,
        ),
      ),
    );
  }

  BrowserCacheManager._(super.config);

  @override
  Future<FileInfo?> getFileFromCache(
    String key, {
    bool ignoreMemCache = false,
  }) {
    // A metadata lookup records the last access used for age and LRU eviction.
    // Both the metadata and the file contents live in this bucket's memory.
    return super.getFileFromCache(key, ignoreMemCache: true);
  }

  @override
  Future<FileInfo?> getFileFromMemory(String key) async {
    final hit = await super.getFileFromMemory(key);
    if (hit == null || !hit.file.existsSync()) return null;
    await touchCommittedMemoryFile(config, key, hit);
    return hit;
  }
}

class _BrowserCacheInfoRepository extends JsonCacheInfoRepository {
  _BrowserCacheInfoRepository(this.files)
    : super.withFile(MemoryFileSystem().file('/cache.json'));

  final MemoryCacheSystem files;

  @override
  Future<Object?> updateOrInsert(CacheObject entry) async {
    // Manual puts can omit the length, or retain the previous length on overwrite.
    final file = await files.createFile(entry.relativePath);
    if (!file.existsSync()) return null;
    return super.updateOrInsert(entry.copyWith(length: file.lengthSync()));
  }
}
