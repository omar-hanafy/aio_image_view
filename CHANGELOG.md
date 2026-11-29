# Changelog

## [1.2.0] - 2026-11-29

### Changed

- Supports `cached_network_image` 4.x alongside 3.4.1. The package declares its existing effective minimum of Flutter 3.38.5 and Dart 3.10.4.
- Requires `flutter_shimmer_effects` 1.0.1 or later in the 1.x line so a visible placeholder responds when its shimmer period changes.
- Requires `octo_image` 2.1.4 or later in the 2.x line for active fade changes and `flutter_cache_manager` 3.4.6 or later in the 3.x line for cache writes, resize failures, and metadata-read recovery.

### Fixed

- Custom network progress indicators take precedence during loading. Raster frame builders receive the decoded frame, and image fades respect changes to reduced-motion settings.
- Recognizes SVGs in local paths and signed URLs. A source, HTTP, or SVG parsing failure shows the configured error widget and calls the mounted view’s error callback.
- User-scoped avatars and SVGs follow account changes. Prefetching an avatar uses the same private cache key as the widget.
- Browser raster requests with headers, a custom manager, or a user-scoped key load through the selected manager and report decoding failures. Built-in browser buckets store files in memory. Ordinary public URLs keep using the browser image loader.
- Repeated query values retain their order in generated cache keys. Apps that cached these URLs can clear the affected bucket with `imageCaches.clear(bucket)` to refresh a previously ambiguous entry.
- Native cleanup preserves current and newer bucket directories. Clearing avatar and content files waits for earlier writes, including downloads still in flight at logout.
- The example waits for file clearing before completing logout and supports outbound image requests on Android and macOS. The Android runner uses AGP 9 and built-in Kotlin.

## [1.1.0] - 2026-06-12

### Added

- `ImageCacheRegistry.providerFor(url, {bucket, cacheKey, isPrivate, maxWidth, maxHeight})`:
  creates an `ImageProvider` backed by the same bucket cache manager and
  normalized cache key as `ImageView`, so `precacheImage`, `DecorationImage`,
  and other provider-based APIs share bytes with widget rendering.

## [1.0.1] - 2026-05-24

### Changed

- Updated package metadata for a patch release with no public API changes.
- Switched analyzer configuration to Flutter lint defaults.
- Updated `flutter_svg` to `^2.3.0` and `mocktail` to `^1.0.5`.
- Refreshed generated Linux and Windows example plugin metadata for the `jni` FFI plugin.

## [1.0.0] - 2026-01-16

### Initial Release

**Core Features:**
- **Battle-Hardened Networking:** Built for hostile network environments (2G/3G) with exponential backoff, circuit breakers, and captive portal detection.
- **Multi-Bucket Caching:** Specialized cache strategies for Avatars, Content, Icons, Thumbnails, and Banners to prevent cache thrashing.
- **Unified ImageView:** A single widget handling Network, Asset, File, and SVG sources with automatic type detection.
- **Smart Memory Management:** Automatic memory cache sizing based on widget render dimensions to prevent OOM errors.
- **Security & Privacy:** Built-in support for private, user-scoped cached images (preventing cross-user data leaks).

**UX & Performance:**
- **Shimmer Effects:** Integrated highly configurable shimmer placeholders.
- **SVG Support:** First-class support for SVG rendering from all sources.
- **Auto-Retry:** Intelligent retry logic with jitter and connectivity probing.
