import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:aio_image_view/aio_image_view.dart';
import 'package:aio_image_view/src/caching/browser_cache_manager.dart';
import 'package:aio_image_view/src/caching/cache_user.dart';
import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/painting.dart';
import 'package:flutter_cache_manager/flutter_cache_manager.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

class _TestPaths extends PathProviderPlatform {
  int requests = 0;

  @override
  Future<String?> getApplicationSupportPath() async {
    requests++;
    return null;
  }

  @override
  Future<String?> getTemporaryPath() async {
    requests++;
    return null;
  }
}

Future<int> _decodedWidth(ImageProvider<Object> provider) async {
  final stream = provider.resolve(ImageConfiguration.empty);
  final width = Completer<int>();
  final listener = ImageStreamListener((info, _) {
    width.complete(info.image.width);
    info.dispose();
  }, onError: width.completeError);
  stream.addListener(listener);
  try {
    return await width.future;
  } finally {
    stream.removeListener(listener);
  }
}

Future<void> _setLastAccess(
  CacheManager manager,
  String key,
  DateTime touched,
) async {
  final repo = manager.config.repo;
  final entry = (await repo.get(key))!;
  final data = entry.toMap()
    ..[CacheObject.columnTouched] = touched.millisecondsSinceEpoch;
  await repo.update(CacheObject.fromMap(data), setTouchedToNow: false);
}

Future<void> _waitForCleanup(CacheManager manager, bool Function() condition) {
  return Future.doWhile(() async {
    if (condition()) return false;
    await manager.getFileFromCache('cleanup-trigger');
    await Future<void>.delayed(const Duration(milliseconds: 10));
    return true;
  }).timeout(const Duration(seconds: 5));
}

void main() {
  // Initialize Flutter binding for tests that need platform channels
  TestWidgetsFlutterBinding.ensureInitialized();

  group('browser bucket metadata', () {
    late BrowserCacheManager manager;
    setUp(() {
      const policy = CacheBucketConfig(
        key: 'browser-test',
        stalePeriod: Duration(days: 1),
        maxObjects: 2,
        minFresh: Duration(minutes: 1),
        maxFresh: Duration(days: 1),
        concurrentFetches: 1,
      );
      manager = BrowserCacheManager(policy, HttpFileService());
      manager.store.cleanupRunMinInterval = const Duration(milliseconds: 5);
      addTearDown(manager.dispose);
    });

    for (final memoryOnly in [false, true]) {
      final read = memoryOnly ? 'memory-only' : 'cache';
      test(
        'a $read hit refreshes LRU retention and preserves byte accounting',
        () async {
          final keep = await manager.putFile(
            'first',
            Uint8List.fromList([1, 2]),
          );
          final evict = await manager.putFile(
            'second',
            Uint8List.fromList([3]),
          );
          final now = DateTime.now();
          await _setLastAccess(
            manager,
            'first',
            now.subtract(const Duration(hours: 2)),
          );
          await _setLastAccess(
            manager,
            'second',
            now.subtract(const Duration(hours: 1)),
          );
          final hit = memoryOnly
              ? await manager.getFileFromMemory('first')
              : await manager.getFileFromCache('first');
          expect(await hit!.file.readAsBytes(), [1, 2]);

          final newest = await manager.putFile(
            'third',
            Uint8List.fromList([4, 5, 6]),
          );
          await _waitForCleanup(
            manager,
            () => !evict.existsSync() || !keep.existsSync(),
          );
          expect(evict.existsSync(), isFalse);
          expect(keep.existsSync(), isTrue);
          expect(await keep.readAsBytes(), [1, 2]);
          expect(await newest.readAsBytes(), [4, 5, 6]);
          expect(await manager.getFileFromCache('second'), isNull);
          expect(await manager.store.getCacheSize(), 5);

          await manager.putFile('first', Uint8List.fromList([7]));
          expect(await manager.store.getCacheSize(), 4);
        },
      );
    }

    test(
      'a memory-only miss leaves the committed row and memory index alone',
      () async {
        const key = 'metadata-only';
        final file = await manager.putFile(key, Uint8List.fromList([4]));
        await _setLastAccess(
          manager,
          key,
          DateTime.now().subtract(const Duration(hours: 2)),
        );
        final previous = (await manager.config.repo.get(key))!;
        manager.store.emptyMemoryCache();

        expect(await manager.getFileFromMemory(key), isNull);
        expect(manager.store.memoryCacheContainsKey(key), isFalse);
        final current = (await manager.config.repo.get(key))!;
        expect(current.touched, previous.touched);
        expect(await file.readAsBytes(), [4]);
      },
    );

    test('a memory entry with missing bytes counts as a miss', () async {
      const key = 'missing-bytes';
      final file = await manager.putFile(key, Uint8List.fromList([4]));
      await _setLastAccess(
        manager,
        key,
        DateTime.now().subtract(const Duration(hours: 2)),
      );
      final previous = (await manager.config.repo.get(key))!;
      await file.delete();

      expect(await manager.getFileFromMemory(key), isNull);
      expect((await manager.config.repo.get(key))!.touched, previous.touched);
      expect(file.existsSync(), isFalse);
    });

    test('evicts an unused stale file below capacity', () async {
      final stale = await manager.putFile('old', Uint8List.fromList([1]));
      await _setLastAccess(
        manager,
        'old',
        DateTime.now().subtract(const Duration(days: 2)),
      );
      await _waitForCleanup(manager, () => !stale.existsSync());
      expect(await manager.getFileFromCache('old'), isNull);
      expect(await manager.store.getCacheSize(), 0);
    });
  });

  group('ImageCacheRegistry', () {
    late ImageCacheRegistry registry;
    late _TestPaths paths;

    setUp(() {
      paths = _TestPaths();
      PathProviderPlatform.instance = paths;
      // Use the singleton instance - note this is stateful across tests
      registry = ImageCacheRegistry.instance
        // Reset user ID between tests
        ..setUserId(null);
    });

    test('imageCaches shorthand returns singleton instance', () {
      expect(imageCaches, same(ImageCacheRegistry.instance));
    });

    group('initialization', () {
      test('tracks isInitialized state after initialize()', () {
        registry.initialize();
        expect(registry.isInitialized, isTrue);
      });

      test('accepts optional userId during initialization', () {
        registry.initialize(userId: 'test-user-123');
        expect(registry.currentUserId, 'test-user-123');
        // Clean up
        registry.setUserId(null);
      });
    });

    group('user ID management', () {
      test(
        'publishes the current user through initialization and switches',
        () {
          final users = <String?>[];
          void record() => users.add(activeCacheUserId.value);
          activeCacheUserId.addListener(record);
          addTearDown(() => activeCacheUserId.removeListener(record));

          registry.initialize(userId: 'first');
          registry.setUserId('first');
          registry.setUserId('second');
          registry.setUserId(null);
          expect(users, ['first', 'second', null]);
        },
      );

      test('setUserId updates currentUserId', () {
        registry.setUserId('user-abc');
        expect(registry.currentUserId, 'user-abc');
        // Clean up
        registry.setUserId(null);
      });

      test('setUserId accepts null', () {
        registry.setUserId('user-abc');
        registry.setUserId(null);
        expect(registry.currentUserId, isNull);
      });
    });

    group('buildCacheKey', () {
      test('normalizes Firebase signed URLs', () {
        const url =
            'https://firebasestorage.googleapis.com/image.jpg?alt=media&token=abc123';
        final key = registry.buildCacheKey(url);
        expect(key, isNot(contains('token=')));
        expect(key, isNot(contains('alt=')));
      });

      test('uses explicit key when provided', () {
        const url = 'https://example.com/image.jpg?token=abc';
        final key = registry.buildCacheKey(url, explicitKey: 'my-key');
        expect(key, 'my-key');
      });

      test('scopes key for private images when userId set', () {
        registry.setUserId('user-123');
        const url = 'https://example.com/private.jpg';
        final key = registry.buildCacheKey(url, isPrivate: true);
        expect(key, startsWith('u:user-123|'));
        // Clean up
        registry.setUserId(null);
      });

      test('does not scope when isPrivate false', () {
        registry.setUserId('user-123');
        const url = 'https://example.com/public.jpg';
        final key = registry.buildCacheKey(url, isPrivate: false);
        expect(key, isNot(startsWith('u:')));
        // Clean up
        registry.setUserId(null);
      });

      test('does not scope when no userId', () {
        registry.setUserId(null);
        const url = 'https://example.com/private.jpg';
        final key = registry.buildCacheKey(url, isPrivate: true);
        expect(key, isNot(startsWith('u:')));
      });
    });

    group('circuit breaker', () {
      test('resetCircuitBreakers clears state', () {
        // Reset and verify it doesn't throw
        registry.resetCircuitBreakers();

        final state = registry.circuitBreakerState;
        expect(state, isEmpty);
      });

      test('circuitBreakerState returns valid map type', () {
        final state = registry.circuitBreakerState;
        expect(
          state,
          isA<
            Map<
              String,
              ({int failures, bool isOpen, bool isHalfOpen, bool probeInFlight})
            >
          >(),
        );
      });
    });

    group('browser storage', () {
      test('decodes the active user’s avatar bytes for the same URL', () async {
        final url = Uri.base
            .resolve('/only-in-the-avatar-cache.png')
            .toString();
        const images = [
          (
            'first',
            1,
            'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGNgaPgPAAIDAYAkYfWXAAAAAElFTkSuQmCC',
          ),
          (
            'second',
            2,
            'iVBORw0KGgoAAAANSUhEUgAAAAIAAAABCAIAAAB7QOjdAAAADUlEQVR4nGP438AARAAMfgL/LyTkkgAAAABJRU5ErkJggg==',
          ),
        ];
        for (final (userId, width, png) in images) {
          registry.setUserId(userId);
          final key = registry.buildCacheKey(url, isPrivate: true);
          await registry.avatar.putFile(
            url,
            base64Decode(png),
            key: key,
            fileExtension: 'png',
          );

          final provider = registry.providerFor(
            url,
            bucket: ImageCacheBucket.avatar,
          );
          expect(await _decodedWidth(provider), width);
        }
      });

      test(
        'keeps browser URL and private manager image identities distinct',
        () {
          const url = 'https://example.com/avatar.png';
          registry.setUserId('current');
          final managed = registry.providerFor(
            url,
            bucket: ImageCacheBucket.avatar,
          );
          final sameAccount = registry.providerFor(
            url,
            bucket: ImageCacheBucket.avatar,
          );
          final urlLoader = registry.providerFor(
            url,
            cacheKey: registry.buildCacheKey(url, isPrivate: true),
          );
          expect(managed, sameAccount);
          expect(managed == urlLoader, isFalse);
          expect(urlLoader == managed, isFalse);
          expect(
            (urlLoader as CachedNetworkImageProvider)
                .imageRenderMethodForWeb
                .name,
            'HtmlImage',
          );
        },
      );

      test('initialization skips native cache directories', () {
        registry.initialize();
        expect(paths.requests, 0);
      });

      test(
        'round-trips distinct bytes for the same URL in every bucket',
        () async {
          const url = 'https://example.com/image.png';
          for (final bucket in ImageCacheBucket.values) {
            final manager = registry.getManager(bucket);
            final bytes = Uint8List.fromList([bucket.index]);
            final file = await manager.putFile(url, bytes);
            expect(await file.readAsBytes(), bytes);
          }
          for (final bucket in ImageCacheBucket.values) {
            final manager = registry.getManager(bucket);
            final cached = await manager.getFileFromCache(url);
            expect(await cached!.file.readAsBytes(), [bucket.index]);
          }
          expect(paths.requests, 0);
        },
      );

      test('removes one browser entry and accepts replacement bytes', () async {
        final manager = registry.thumbnail;
        const url = 'https://example.com/thumbnail.png';
        final bad = await manager.putFile(
          url,
          Uint8List.fromList([0]),
          key: 'bad',
        );
        await manager.putFile(url, Uint8List.fromList([1]), key: 'good');

        await manager.removeFile('bad');
        await manager.removeFile('bad');

        expect(await manager.getFileFromMemory('bad'), isNull);
        expect(await manager.getFileFromCache('bad'), isNull);
        expect(bad.existsSync(), isFalse);
        final remaining = await manager.getFileFromCache('good');
        expect(await remaining!.file.readAsBytes(), [1]);

        await manager.putFile(url, Uint8List.fromList([2]), key: 'bad');
        final replacement = await manager.getFileFromCache('bad');
        expect(await replacement!.file.readAsBytes(), [2]);
      });

      test(
        'clearing user caches removes avatar and content bytes only',
        () async {
          const url = 'https://example.com/logout.png';
          final bytes = Uint8List.fromList([42]);
          final avatar = await registry.avatar.putFile(url, bytes);
          final content = await registry.content.putFile(url, bytes);
          final icon = await registry.icon.putFile(url, bytes);

          await registry.clearUserCaches();

          expect(await registry.avatar.getFileFromCache(url), isNull);
          expect(await registry.content.getFileFromCache(url), isNull);
          expect(avatar.existsSync(), isFalse);
          expect(content.existsSync(), isFalse);
          expect(await icon.readAsBytes(), bytes);
        },
      );
    }, skip: !kIsWeb);
  });
}
