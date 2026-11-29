@TestOn('vm')
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:aio_image_view/aio_image_view.dart';
import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/painting.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _TestPaths extends PathProviderPlatform {
  _TestPaths(this.root);
  final Directory root;

  @override
  Future<String> getApplicationSupportPath() async =>
      p.join(root.path, 'support');

  @override
  Future<String> getTemporaryPath() async => p.join(root.path, 'tmp');
}

// A 1.1.0 consumer can implement the registry with a non-null privacy flag.
class _LegacyRegistry extends Fake implements ImageCacheRegistry {
  @override
  ImageProvider<Object> providerFor(
    String url, {
    ImageCacheBucket bucket = ImageCacheBucket.content,
    String? cacheKey,
    bool isPrivate = false,
    int? maxWidth,
    int? maxHeight,
  }) => CachedNetworkImageProvider(
    url,
    cacheKey: isPrivate ? 'private' : 'public',
  );
}

typedef _LegacyProviderFactory =
    ImageProvider<Object> Function(
      String url, {
      ImageCacheBucket bucket,
      String? cacheKey,
      bool isPrivate,
      int? maxWidth,
      int? maxHeight,
    });

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory storage;

  setUpAll(() async {
    storage = await Directory.systemTemp.createTemp('aio_image_registry_');
    final previous = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _TestPaths(storage);
    addTearDown(() async {
      for (final bucket in ImageCacheBucket.values) {
        final manager = imageCaches.getManager(bucket);
        // Await the native metadata repository before closing its database.
        await manager.getFileFromCache('teardown');
        await manager.dispose();
      }
      PathProviderPlatform.instance = previous;
      await storage.delete(recursive: true);
    });
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  group('ImageCacheRegistry.providerFor', () {
    late ImageCacheRegistry registry;

    setUp(() {
      registry = imageCaches..setUserId(null);
    });

    test('returns a provider wired to the bucket manager and original URL', () {
      const url = 'https://cdn.example.com/img/photo.jpg';

      final provider = registry.providerFor(
        url,
        bucket: ImageCacheBucket.avatar,
      );

      expect(provider, isA<CachedNetworkImageProvider>());
      final cnip = provider as CachedNetworkImageProvider;
      expect(cnip.url, url);
      expect(
        cnip.cacheManager,
        same(registry.getManager(ImageCacheBucket.avatar)),
      );
    });

    test('defaults to an unscoped content bucket for a signed-in user', () {
      registry.setUserId('user-9');
      final provider =
          registry.providerFor('https://cdn.example.com/a.jpg')
              as CachedNetworkImageProvider;

      expect(
        provider.cacheManager,
        same(registry.getManager(ImageCacheBucket.content)),
      );
      expect(provider.cacheKey, 'https://cdn.example.com/a.jpg');
      expect(provider.imageRenderMethodForWeb.name, 'HtmlImage');
    });

    test('uses the same normalized cache key as buildCacheKey', () {
      const url = 'https://cdn.example.com/a.jpg?token=abc&w=100';

      final provider = registry.providerFor(url) as CachedNetworkImageProvider;

      expect(provider.cacheKey, registry.buildCacheKey(url));
      expect(provider.cacheKey, isNot(contains('token=')));
    });

    test('honors an explicit cache key for a signed-in avatar', () {
      registry.setUserId('user-9');
      final provider =
          registry.providerFor(
                'https://cdn.example.com/a.jpg',
                bucket: ImageCacheBucket.avatar,
                cacheKey: 'my-key',
              )
              as CachedNetworkImageProvider;

      expect(provider.cacheKey, 'my-key');
      expect(provider.imageRenderMethodForWeb.name, 'HtmlImage');
    });

    test('scopes the key to the current user when isPrivate is true', () {
      registry.setUserId('user-9');
      addTearDown(() => registry.setUserId(null));

      final provider =
          registry.providerFor('https://cdn.example.com/a.jpg', isPrivate: true)
              as CachedNetworkImageProvider;

      expect(provider.cacheKey, startsWith('u:user-9|'));
    });

    test('separates default avatar keys when the current user changes', () {
      const url = 'https://cdn.example.com/avatar.jpg?token=secret';
      registry.setUserId('first');
      final first =
          registry.providerFor(url, bucket: ImageCacheBucket.avatar)
              as CachedNetworkImageProvider;
      registry.setUserId('second');
      final second =
          registry.providerFor(url, bucket: ImageCacheBucket.avatar)
              as CachedNetworkImageProvider;

      expect(first.cacheKey, 'u:first|https://cdn.example.com/avatar.jpg');
      expect(second.cacheKey, 'u:second|https://cdn.example.com/avatar.jpg');
      expect(first.imageRenderMethodForWeb.name, 'HttpGet');
      expect(second.imageRenderMethodForWeb.name, 'HttpGet');
    });

    test('uses the ordinary browser loader when no user ID is available', () {
      const url = 'https://cdn.example.com/avatar.jpg';
      for (final userId in [null, '']) {
        registry.setUserId(userId);
        final provider =
            registry.providerFor(url, bucket: ImageCacheBucket.avatar)
                as CachedNetworkImageProvider;
        expect(provider.cacheKey, url);
        expect(provider.imageRenderMethodForWeb.name, 'HtmlImage');
      }
    });

    test('allows an avatar to opt out of user scoping', () {
      registry.setUserId('user-9');
      const url = 'https://cdn.example.com/avatar.jpg';
      final provider =
          registry.providerFor(
                url,
                bucket: ImageCacheBucket.avatar,
                isPrivate: false,
              )
              as CachedNetworkImageProvider;

      expect(provider.cacheKey, url);
      expect(provider.imageRenderMethodForWeb.name, 'HtmlImage');
    });

    test('accepts existing provider overrides and typed tear-offs', () {
      final ImageCacheRegistry legacy = _LegacyRegistry();
      final _LegacyProviderFactory legacyFactory = legacy.providerFor;
      final _LegacyProviderFactory currentFactory = registry.providerFor;
      const url = 'https://cdn.example.com/avatar.jpg';
      registry.setUserId('user-9');

      final overridden = legacyFactory(url) as CachedNetworkImageProvider;
      final current =
          currentFactory(url, bucket: ImageCacheBucket.avatar)
              as CachedNetworkImageProvider;
      expect(overridden.cacheKey, 'public');
      expect(current.cacheKey, 'u:user-9|$url');
    });

    test('passes maxWidth and maxHeight through to the provider', () {
      final provider =
          registry.providerFor(
                'https://cdn.example.com/a.jpg',
                maxWidth: 320,
                maxHeight: 240,
              )
              as CachedNetworkImageProvider;

      expect(provider.maxWidth, 320);
      expect(provider.maxHeight, 240);
    });
  });

  test('native buckets keep their existing storage locations', () async {
    for (final bucket in ImageCacheBucket.values) {
      final manager = imageCaches.getManager(bucket);
      final file = await manager.config.fileSystem.createFile('location-check');
      final parent = switch (bucket) {
        ImageCacheBucket.avatar || ImageCacheBucket.icon => 'support',
        _ => 'tmp',
      };
      expect(
        file.parent.path,
        p.join(storage.path, parent, CacheBucketConfig.configs[bucket]!.key),
      );
    }
  });

  test(
    'clearing native user caches deletes avatar and content bytes',
    () async {
      const url = 'https://example.com/logout.png';
      final bytes = Uint8List.fromList([42]);
      final icon = await imageCaches.icon.putFile(url, bytes);
      for (final manager in [imageCaches.avatar, imageCaches.content]) {
        final file = await manager.putFile(url, bytes);
        await imageCaches.clearUserCaches();
        expect(await manager.getFileFromCache(url), isNull);
        expect(file.existsSync(), isFalse);
      }
      expect(await icon.readAsBytes(), bytes);
    },
  );
}
