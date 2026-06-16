import 'package:aio_image_view/src/caching/cache_config.dart';
import 'package:aio_image_view/src/caching/image_cache_registry.dart';
import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class MockPathProviderPlatform extends PathProviderPlatform {
  @override
  Future<String?> getApplicationSupportPath() async {
    return './test_fixtures/application_support';
  }

  @override
  Future<String?> getTemporaryPath() async {
    return './test_fixtures/tmp';
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    // Cache managers open a real sqflite database on construction; route it
    // through the ffi implementation so creation completes inside the test.
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  group('ImageCacheRegistry.providerFor', () {
    late ImageCacheRegistry registry;

    setUp(() {
      PathProviderPlatform.instance = MockPathProviderPlatform();
      registry = ImageCacheRegistry.instance..setUserId(null);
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

    test('defaults to the content bucket', () {
      final provider = registry.providerFor('https://cdn.example.com/a.jpg')
          as CachedNetworkImageProvider;

      expect(
        provider.cacheManager,
        same(registry.getManager(ImageCacheBucket.content)),
      );
    });

    test('uses the same normalized cache key as buildCacheKey', () {
      const url = 'https://cdn.example.com/a.jpg?token=abc&w=100';

      final provider = registry.providerFor(url) as CachedNetworkImageProvider;

      expect(provider.cacheKey, registry.buildCacheKey(url));
      expect(provider.cacheKey, isNot(contains('token=')));
    });

    test('honors an explicit cache key override', () {
      final provider = registry.providerFor(
        'https://cdn.example.com/a.jpg',
        cacheKey: 'my-key',
      ) as CachedNetworkImageProvider;

      expect(provider.cacheKey, 'my-key');
    });

    test('scopes the key to the current user when isPrivate is true', () {
      registry.setUserId('user-9');
      addTearDown(() => registry.setUserId(null));

      final provider = registry.providerFor(
        'https://cdn.example.com/a.jpg',
        isPrivate: true,
      ) as CachedNetworkImageProvider;

      expect(provider.cacheKey, startsWith('u:user-9|'));
    });

    test('passes maxWidth and maxHeight through to the provider', () {
      final provider = registry.providerFor(
        'https://cdn.example.com/a.jpg',
        maxWidth: 320,
        maxHeight: 240,
      ) as CachedNetworkImageProvider;

      expect(provider.maxWidth, 320);
      expect(provider.maxHeight, 240);
    });
  });
}
