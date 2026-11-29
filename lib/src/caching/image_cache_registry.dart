/// @docImport 'package:aio_image_view/src/aio_image_view.dart';
library;

import 'dart:async';
import 'dart:io' show Platform;

import 'package:aio_image_view/src/caching/browser_cache_manager.dart';
import 'package:aio_image_view/src/caching/cache_config.dart';
import 'package:aio_image_view/src/caching/cache_directory_cleanup.dart';
import 'package:aio_image_view/src/caching/cache_key_strategy.dart';
import 'package:aio_image_view/src/caching/cache_metrics.dart';
import 'package:aio_image_view/src/caching/cache_user.dart';
import 'package:aio_image_view/src/caching/cache_write_barrier.dart';
import 'package:aio_image_view/src/caching/circuit_breaker.dart';
import 'package:aio_image_view/src/caching/managed_web_image_provider.dart';
import 'package:aio_image_view/src/caching/persistent_file_system.dart';
import 'package:aio_image_view/src/caching/resilient_file_service.dart';
import 'package:aio_image_view/src/caching/web_image_loader.dart';
import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/painting.dart';
import 'package:flutter_cache_manager/flutter_cache_manager.dart';

/// Cache managers and user-scoped keys for the application's image buckets.
///
/// Each [ImageCacheBucket] has its own manager and retention policy,
/// defined in [CacheBucketConfig.configs].
/// The managers share a [HostCircuitBreaker] for network retries. On native
/// platforms, avatars and icons use Application Support and other buckets use
/// temporary storage. On the web, each manager keeps its files in memory.
///
/// Initialize the registry at startup and update the user when the session
/// changes.
///
/// ```dart
/// imageCaches.initialize(userId: signedInUserId);
/// final provider = imageCaches.providerFor(url, bucket: ImageCacheBucket.avatar);
///
/// // On logout
/// await imageCaches.clearUserCaches();
/// imageCaches.setUserId(null);
/// ```
class ImageCacheRegistry {
  ImageCacheRegistry._();

  /// The registry used by [ImageView] and [imageCaches].
  static final ImageCacheRegistry instance = ImageCacheRegistry._();

  final Map<ImageCacheBucket, CacheManager> _managers = {};
  final HostCircuitBreaker _circuitBreaker = HostCircuitBreaker();

  CacheMetricsCallback? _metricsCallback;
  bool _initialized = false;

  /// Sets the current [userId] and the [metricsCallback] for new managers.
  ///
  /// On native platforms, this also starts background cleanup of older cache
  /// directories owned by these buckets.
  void initialize({CacheMetricsCallback? metricsCallback, String? userId}) {
    _metricsCallback = metricsCallback;
    _initialized = true;
    activeCacheUserId.value = userId;
    if (!kIsWeb) unawaited(pruneOldCacheDirectories(Platform.operatingSystem));
  }

  /// Sets the current user context.
  ///
  /// Call this immediately after a successful login.
  /// Future calls to [buildCacheKey] with `isPrivate: true` will use this ID.
  // Existing callers can pass this public method as a session callback.
  // ignore: use_setters_to_change_properties
  void setUserId(String? userId) {
    activeCacheUserId.value = userId;
  }

  /// The currently active user ID.
  ///
  /// Returns `null` if no user is logged in.
  String? get currentUserId => activeCacheUserId.value;

  /// Whether [initialize] has been called.
  bool get isInitialized => _initialized;

  /// Retrieves (or creates) the cache manager for a specific bucket.
  ///
  /// Uses a lazy initialization strategy to avoid opening database connections
  /// for unused buckets.
  CacheManager getManager(ImageCacheBucket bucket) {
    return _managers.putIfAbsent(bucket, () => _createManager(bucket));
  }

  /// The avatar manager, backed by Application Support on native platforms.
  CacheManager get avatar => getManager(ImageCacheBucket.avatar);

  /// The manager for list and grid thumbnails, with up to six concurrent downloads.
  CacheManager get thumbnail => getManager(ImageCacheBucket.thumbnail);

  /// The manager for feed and other general-purpose images.
  CacheManager get content => getManager(ImageCacheBucket.content);

  /// The icon manager, backed by Application Support on native platforms.
  CacheManager get icon => getManager(ImageCacheBucket.icon);

  /// The manager for large hero images and banners, with up to two concurrent downloads.
  CacheManager get banner => getManager(ImageCacheBucket.banner);

  /// The cache key for [url] when using a manager directly.
  ///
  /// [explicitKey] takes precedence. Otherwise, volatile query parameters are
  /// removed and a nonempty [currentUserId] prefixes private keys.
  String buildCacheKey(
    String url, {
    String? explicitKey,
    bool isPrivate = false,
  }) {
    return CacheKeyBuilder.build(
      url,
      explicitKey: explicitKey,
      userId: currentUserId,
      isPrivate: isPrivate,
    );
  }

  /// A network image provider using the same [bucket] and key as [ImageView].
  ///
  /// [cacheKey] overrides the generated key. Otherwise, [buildCacheKey]
  /// normalizes the URL. The generated key includes the current user ID when
  /// [isPrivate] is true. By default, only the avatar bucket uses user-scoped
  /// keys, matching [ImageView.isPrivateImage].
  ///
  /// [maxWidth] and [maxHeight] bound disk-cached variants on native platforms.
  /// On the web, generated user-scoped keys use the bucket's HTTP loader.
  /// Cross-origin requests on that path require the image origin to allow
  /// CORS. Other URLs use the browser's image loader.
  ///
  /// ```dart
  /// await precacheImage(
  ///   imageCaches.providerFor(url, bucket: ImageCacheBucket.avatar),
  ///   context,
  /// );
  /// ```
  ImageProvider<Object> providerFor(
    String url, {
    ImageCacheBucket bucket = ImageCacheBucket.content,
    String? cacheKey,
    covariant bool? isPrivate,
    int? maxWidth,
    int? maxHeight,
  }) {
    final isPrivateImage = isPrivate ?? (bucket == ImageCacheBucket.avatar);
    final useHttp = usesHttpImageLoader(
      isPrivate: isPrivateImage,
      userId: currentUserId,
      cacheKey: cacheKey,
    );
    final manager = getManager(bucket);
    final key = buildCacheKey(
      url,
      explicitKey: cacheKey,
      isPrivate: isPrivateImage,
    );
    if (kIsWeb && useHttp) {
      return ManagedWebImageProvider(
        url,
        cacheManager: manager,
        cacheKey: key,
        maxWidth: maxWidth,
        maxHeight: maxHeight,
      );
    }
    return CachedNetworkImageProvider(
      url,
      cacheManager: manager,
      cacheKey: key,
      imageRenderMethodForWeb: useHttp ? .HttpGet : .HtmlImage,
      maxWidth: maxWidth,
      maxHeight: maxHeight,
    );
  }

  /// Clears files from every bucket and resets all circuit breakers.
  ///
  /// Use [clear] or [clearUserCaches] to select which buckets to clear.
  Future<void> clearAll() async {
    await Future.wait(ImageCacheBucket.values.map(clear));
    _circuitBreaker.resetAll();
  }

  /// Clears the files managed by [bucket].
  Future<void> clear(ImageCacheBucket bucket) async {
    await getManager(bucket).emptyCache();
  }

  /// Clears the avatar and content buckets, for example on logout.
  ///
  /// This includes shared files in those buckets. Call [setUserId] to switch
  /// or end the current session.
  Future<void> clearUserCaches() async {
    await Future.wait([
      clear(ImageCacheBucket.avatar),
      clear(ImageCacheBucket.content),
    ]);
  }

  /// Resets the network failure counters for all hosts.
  ///
  /// **Use Case:** Call this when the device regains connectivity (e.g., switches
  /// from offline to WiFi) to immediately retry hosts that were previously blocked
  /// by the circuit breaker.
  void resetCircuitBreakers() {
    _circuitBreaker.resetAll();
  }

  /// Returns a snapshot of the circuit breaker's internal state.
  ///
  /// Useful for debugging network resilience logic.
  Map<
    String,
    ({int failures, bool isOpen, bool isHalfOpen, bool probeInFlight})
  >
  get circuitBreakerState => _circuitBreaker.debugState;

  CacheManager _createManager(ImageCacheBucket bucket) {
    final config = CacheBucketConfig.configs[bucket]!;
    final service = ResilientFileService(
      config: config,
      circuitBreaker: _circuitBreaker,
      metricsCallback: _metricsCallback,
    );
    if (kIsWeb) return CacheWriteBarrier(BrowserCacheManager(config, service));
    final files = switch (bucket) {
      ImageCacheBucket.avatar ||
      ImageCacheBucket.icon => PersistentIOFileSystem(config.key),
      _ => IOFileSystem(config.key),
    };
    return CacheWriteBarrier(
      _BucketCacheManager(
        config: config,
        fileService: service,
        fileSystem: files,
      ),
    );
  }
}

/// Per-bucket cache manager with [ImageCacheManager] mixin.
///
/// The [ImageCacheManager] mixin enables disk-cached resized variants,
/// which is required for `maxWidthDiskCache`/`maxHeightDiskCache` to work
/// in [CachedNetworkImage].
class _BucketCacheManager extends CacheManager
    with ImageCacheManager, TrackedCacheStreams {
  _BucketCacheManager({
    required CacheBucketConfig config,
    required FileService fileService,
    required FileSystem fileSystem,
  }) : super(
         trackCacheWrites(
           Config(
             config.key,
             stalePeriod: config.stalePeriod,
             maxNrOfCacheObjects: config.maxObjects,
             fileService: fileService,
             fileSystem: fileSystem,
           ),
         ),
       );
}

/// Shorthand accessor for the global image cache registry.
///
/// Usage:
/// ```dart
/// imageCaches.avatar  // Get avatar cache manager
/// imageCaches.buildCacheKey(url)  // Normalize a URL for caching
/// ```
ImageCacheRegistry get imageCaches => ImageCacheRegistry.instance;
