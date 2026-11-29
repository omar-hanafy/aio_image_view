import 'package:aio_image_view/src/caching/cache_config.dart';
import 'package:aio_image_view/src/caching/cache_user.dart';
import 'package:aio_image_view/src/caching/image_cache_registry.dart';
import 'package:aio_image_view/src/caching/managed_web_image_provider.dart';
import 'package:aio_image_view/src/caching/web_image_loader.dart';
import 'package:aio_image_view/src/file_image_stub.dart'
    if (dart.library.io) 'package:aio_image_view/src/file_image_io.dart';
import 'package:aio_image_view/src/svg_loading.dart';
import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/foundation.dart' show SynchronousFuture, kIsWeb;
// SDK Material apps retain a distinct theme on Flutter 3.50.
// ignore: deprecated_member_use
import 'package:flutter/material.dart'
    as sdk
    show CircularProgressIndicator, ProgressIndicatorTheme, Theme;
import 'package:flutter/services.dart' show ByteData, Uint8List;
import 'package:flutter_cache_manager/flutter_cache_manager.dart';
import 'package:flutter_shimmer_effects/flutter_shimmer_effects.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:http/http.dart' as http;
import 'package:material_ui/material_ui.dart';
import 'package:octo_image/octo_image.dart';

export 'package:cached_network_image/cached_network_image.dart'
    show ProgressIndicatorBuilder;
export 'package:flutter_cache_manager/flutter_cache_manager.dart'
    show CacheManager;
export 'package:flutter_shimmer_effects/flutter_shimmer_effects.dart'
    show ShimmerDirection;
export 'package:flutter_svg/flutter_svg.dart' show SvgTheme;

/// Configuration for the loading shimmer effect.
///
/// Defines the visual properties of the animated skeleton loader that appears
/// while an image is being fetched.
///
/// Use this to match the shimmer style with the rest of your application's design system.
class ShimmerConfig {
  /// Creates a configuration for the shimmer effect.
  const ShimmerConfig({
    this.baseColor = const Color(0xFFEBEBF4),
    this.highlightColor = const Color(0xFFF4F4F4),
    this.period = const Duration(milliseconds: 1500),
    this.direction = ShimmerDirection.ltr,
    this.loop = 0,
  });

  /// The background color of the shimmer container.
  ///
  /// This is the "darker" color in the animation.
  /// Defaults to a light grey `Color(0xFFEBEBF4)`.
  final Color baseColor;

  /// The highlight color that moves across the component.
  ///
  /// This is the "lighter" color in the animation.
  /// Defaults to a very light grey `Color(0xFFF4F4F4)`.
  final Color highlightColor;

  /// The duration of one complete shimmer cycle.
  ///
  /// Changing the period updates a visible placeholder's animation speed.
  /// Defaults to 1500 milliseconds.
  final Duration period;

  /// The direction the shimmer highlight moves.
  ///
  /// Defaults to [ShimmerDirection.ltr] (Left to Right).
  final ShimmerDirection direction;

  /// The number of times the animation should loop.
  ///
  /// Set to `0` for infinite looping (default).
  final int loop;
}

/// Factory for creating standard placeholder and error widgets.
///
/// Provides a consistent set of UI states (loading, error, empty)
/// used by [ImageView] when the target image is unavailable.
class ImagePlaceholders {
  /// Creates an asset-based placeholder.
  ///
  /// Renders a local asset image, typically used for static placeholders like
  /// a user silhouette or a generic product icon.
  static Widget assetPlaceholder(
    String asset, {
    double? height,
    double? width,
    double? dimension,
    double opacity = 0,
    BoxFit? fit,
    String? package,
  }) => Image.asset(
    asset,
    fit: fit,
    width: width ?? dimension,
    height: height ?? dimension,
    colorBlendMode: opacity > 0 ? BlendMode.modulate : null,
    color: opacity > 0 ? Colors.white.withValues(alpha: opacity) : null,
    package: package,
  );

  /// Creates a shimmer loading placeholder.
  ///
  /// Renders an animated gradient that indicates active loading state.
  /// Uses [ShimmerConfig] to determine colors and animation speed.
  static Widget shimmerPlaceholder({
    double? height,
    double? width,
    double? dimension,
    ShimmerConfig? shimmerConfig,
  }) {
    final config =
        shimmerConfig ??
        ShimmerConfig(
          baseColor: Colors.grey[300]!,
          highlightColor: Colors.grey[100]!,
        );

    return Shimmer.fromColors(
      baseColor: config.baseColor,
      highlightColor: config.highlightColor,
      period: config.period,
      direction: config.direction,
      loop: config.loop,
      child: Container(
        width: width ?? dimension,
        height: height ?? dimension,
        color: Colors.white,
      ),
    );
  }

  /// Creates a default circular loading indicator.
  ///
  /// Renders a [CircularProgressIndicator] centered in the container.
  /// Used when [ImageView.useShimmerEffect] is false.
  static Widget loadingIndicator({
    double? height,
    double? width,
    double? dimension,
    Color? color,
    double size = 24,
    double strokeWidth = 2,
  }) {
    return Container(
      width: width ?? dimension,
      height: height ?? dimension,
      alignment: Alignment.center,
      child: SizedBox(
        width: size,
        height: size,
        child: Builder(
          builder: (context) => _loadingIndicator(context, strokeWidth, color),
        ),
      ),
    );
  }

  static Widget _loadingIndicator(
    BuildContext context,
    double strokeWidth,
    Color? color,
  ) {
    var useSdkTheme = false;
    context.visitAncestorElements((element) {
      final widget = element.widget;
      if (widget is ProgressIndicatorTheme || widget is Theme) return false;
      if (widget is sdk.ProgressIndicatorTheme || widget is sdk.Theme) {
        useSdkTheme = true;
        return false;
      }
      return true;
    });
    if (useSdkTheme) {
      return sdk.CircularProgressIndicator(
        strokeWidth: strokeWidth,
        color: color,
      );
    }
    return CircularProgressIndicator(strokeWidth: strokeWidth, color: color);
  }

  /// Creates an error placeholder with an icon and optional message.
  ///
  /// Displayed when image fetching fails and no [ImageView.errorAsset] or
  /// [ImageView.errorWidget] is provided.
  static Widget errorPlaceholder({
    double? height,
    double? width,
    double? dimension,
    Color? iconColor,
    String? message,
    IconData icon = Icons.image_not_supported,
    double iconSize = 32,
  }) {
    return Container(
      height: height ?? dimension,
      width: width ?? dimension,
      alignment: Alignment.center,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            icon,
            size: iconSize,
            color: iconColor ?? Colors.red.withValues(alpha: 0.8),
          ),
          if (message != null)
            Padding(
              padding: const EdgeInsetsDirectional.only(top: 8),
              child: Text(
                message,
                textAlign: TextAlign.center,
                style: const TextStyle(fontSize: 12),
              ),
            ),
        ],
      ),
    );
  }

  /// Creates an empty/no content placeholder.
  ///
  /// Useful for states where no image is expected or assigned.
  static Widget emptyPlaceholder({
    double? height,
    double? width,
    double? dimension,
    IconData icon = Icons.image_not_supported_outlined,
    String? message,
    Color? backgroundColor,
    Color? borderColor,
    Color? iconColor,
    Color? textColor,
    BorderRadiusGeometry? borderRadius,
  }) {
    return Container(
      height: height ?? dimension,
      width: width ?? dimension,
      decoration: BoxDecoration(
        color: backgroundColor ?? Colors.grey.shade50,
        borderRadius: borderRadius ?? BorderRadiusDirectional.circular(8),
        border: borderColor != null
            ? Border.all(color: borderColor)
            : Border.all(color: Colors.grey.shade300),
      ),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Icon(
            icon,
            color: iconColor ?? Colors.grey,
            size: (height ?? dimension ?? 60) * 0.3,
          ),
          if (message != null)
            Padding(
              padding: const EdgeInsetsDirectional.only(top: 8),
              child: Text(
                message,
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 12,
                  color: textColor ?? Colors.grey.shade600,
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// An image from a network URL, bundled asset, or native file.
///
/// The widget recognizes raster and SVG sources and displays the configured
/// loading or error placeholder. Network rasters use [ImageCacheRegistry]
/// for cache management. SVGs cache compiled vector data.
///
/// ## Usage
///
/// ### 1. Network Image (Most Common)
/// ```dart
/// ImageView(
///   url: 'https://example.com/photo.jpg',
///   height: 200,
///   width: 200,
///   radius: 12,
///   // Uses 'content' bucket by default
/// )
/// ```
///
/// ### 2. User Profile (Private & Cached)
/// ```dart
/// ImageView(
///   url: user.avatarUrl,
///   cacheBucket: ImageCacheBucket.avatar,
///   circular: true,
///   // Automatically scopes cache key to current userId
/// )
/// ```
///
/// ### 3. Local Asset with Shimmer
/// ```dart
/// ImageView(
///   asset: 'assets/logo.png',
///   width: 64,
///   useShimmerEffect: true,
/// )
/// ```
class ImageView extends StatelessWidget {
  /// Creates an [ImageView].
  ///
  /// Provide at least one source. A [path] takes precedence over an [asset],
  /// which takes precedence over a [url].
  const ImageView({
    super.key,
    this.url,
    this.path,
    this.asset,
    this.placeholderAsset,
    this.errorAsset,
    this.placeholderWidget,
    this.errorWidget,
    this.package,
    this.radius,
    this.borderRadius,
    this.fit,
    double? height,
    double? width = double.infinity,
    double? dimension,
    this.circular = false,
    this.isThumbnail = false,
    this.isSVG = false,
    this.isGreyedOut = false,
    this.placeHolderEnabled = true,
    this.errorEnabled = true,
    this.useShimmerEffect = false,
    this.opacity = 0,
    this.alignment = Alignment.center,
    this.semanticLabel,
    this.svgTheme,
    this.svgColor,
    this.fadeInDuration = const Duration(milliseconds: 300),
    this.cacheKey,
    this.cacheManager,
    this.memCacheWidth,
    this.memCacheHeight,
    this.onTap,
    this.enableZoom = false,
    this.maxScale = 3.0,
    this.heroTag,
    this.errorText,
    this.backgroundColor,
    this.boxFit,
    this.progressIndicatorBuilder,
    this.fadeOutDuration = const Duration(milliseconds: 300),
    this.fadeInCurve = Curves.easeIn,
    this.fadeOutCurve = Curves.easeOut,
    this.maxWidthDiskCache,
    this.maxHeightDiskCache,
    this.onError,
    this.minScale = 1.0,
    this.headers,
    this.gaplessPlayback = false,
    this.centerSlice,
    this.repeat = ImageRepeat.noRepeat,
    this.matchTextDirection = false,
    this.invertColors = false,
    this.isAntiAlias = false,
    this.useOldImageOnUrlChange = false,
    this.frameBuilder,
    this.scale = 1.0,
    this.blendMode,
    this.shimmerConfig,
    this.filterQuality = FilterQuality.low,
    this.cacheBucket = ImageCacheBucket.content,
    bool? isPrivateImage,
  }) : height = dimension ?? height,
       width = dimension ?? width,
       isPrivateImage =
           isPrivateImage ?? (cacheBucket == ImageCacheBucket.avatar),
       assert(
         url != null || path != null || asset != null,
         'At least one of url, path, or asset must be provided',
       );

  /// The remote URL of the image to display.
  ///
  /// If provided, [ImageView] will attempt to fetch, cache, and display the image.
  ///
  /// **Priority:** [path] > [asset] > [url].
  final String? url;

  /// The local file system path of the image.
  ///
  /// Takes precedence over [url] and [asset] if provided.
  /// Used for images picked from a gallery or saved locally. Browsers display
  /// the configured error state for native file paths.
  final String? path;

  /// The application asset path (e.g., 'assets/images/logo.png').
  ///
  /// Takes precedence over [url] but is secondary to [path].
  final String? asset;

  /// An asset to display while the main image is loading.
  ///
  /// Used when [placeholderWidget] is null.
  final String? placeholderAsset;

  /// An asset to display if the main image fails to load.
  ///
  /// Used when [errorWidget] is null.
  final String? errorAsset;

  /// A custom widget to display while the main image is loading.
  ///
  /// Takes precedence over [placeholderAsset] and default shimmer/loaders.
  final Widget? placeholderWidget;

  /// A custom widget to display if the main image fails to load.
  ///
  /// Takes precedence over [errorAsset].
  final Widget? errorWidget;

  /// The uniform corner radius to apply to the image.
  ///
  /// If [borderRadius] is also provided, it takes precedence.
  final double? radius;

  /// How the image should be inscribed into the space allocated during layout.
  ///
  /// Defaults to `null` (depends on source, usually defaults to [BoxFit.contain] or similar).
  /// Alias: [boxFit].
  final BoxFit? fit;

  /// The height of the image widget.
  ///
  /// If null, the widget will size itself to the image's intrinsic height
  /// (subject to constraints).
  final double? height;

  /// The width of the image widget.
  ///
  /// Defaults to [double.infinity] if not specified, which tries to fill width.
  final double? width;

  /// Whether to clip the image to a perfect circle.
  ///
  /// If true, overrides [radius] and [borderRadius].
  /// Useful for avatars.
  final bool circular;

  /// Whether the [path] points to a video instead of an image.
  ///
  /// Video paths currently display the configured error state.
  final bool isThumbnail;

  /// Whether the image source is an SVG.
  ///
  /// Set this for an SVG without a file extension. Otherwise the widget
  /// recognizes a case-insensitive `.svg` suffix on assets, files and URL paths.
  final bool isSVG;

  /// Whether to apply a semi-transparent grey overlay on top of the image.
  ///
  /// Useful for indicating disabled states or selection.
  final bool isGreyedOut;

  /// Whether to show a placeholder widget while loading.
  ///
  /// Defaults to `true`. If `false`, shows nothing until the image is ready.
  final bool placeHolderEnabled;

  /// Whether to show an error widget if loading fails.
  ///
  /// Defaults to `true`. If `false`, shows nothing on error.
  final bool errorEnabled;

  /// Whether to use the shimmer effect as the default placeholder.
  ///
  /// If true, shows a [Shimmer] that respects the reduced-motion preference.
  /// Configurable via [shimmerConfig].
  final bool useShimmerEffect;

  /// A positive opacity up to 1.0 modulates the image alpha.
  ///
  /// The default of zero displays the original image colors.
  final double opacity;

  /// How to align the image within its bounds.
  ///
  /// Defaults to [Alignment.center].
  final AlignmentGeometry alignment;

  /// Theme configuration for SVG images.
  final SvgTheme? svgTheme;

  /// Color filter to apply to SVG images.
  ///
  /// Overrides the SVG's internal colors.
  final Color? svgColor;

  /// Custom border radius.
  ///
  /// Takes precedence over [radius].
  final BorderRadiusGeometry? borderRadius;

  /// A semantic description of the image for accessibility.
  final String? semanticLabel;

  /// The package argument for [Image.asset] or [SvgPicture.asset].
  ///
  /// Used when the asset is included in a package dependency.
  final String? package;

  /// The duration of the fade-in animation when the image loads.
  ///
  /// Defaults to 300 milliseconds. Network fades are skipped when the ambient
  /// [MediaQueryData.disableAnimations] is true.
  final Duration fadeInDuration;

  /// The duration of the fade-out animation for placeholders.
  ///
  /// Defaults to 300 milliseconds. Network fades are skipped when the ambient
  /// [MediaQueryData.disableAnimations] is true.
  final Duration fadeOutDuration;

  /// The curve of the fade-in animation.
  ///
  /// Defaults to [Curves.easeIn].
  final Curve fadeInCurve;

  /// The curve of the fade-out animation.
  ///
  /// Defaults to [Curves.easeOut].
  final Curve fadeOutCurve;

  /// An explicit cache identity for a network image, shared across users.
  ///
  /// Rasters otherwise use [ImageCacheRegistry.buildCacheKey]. SVGs otherwise
  /// use the complete URL. SVG requests also distinguish headers and SVG theme.
  final String? cacheKey;

  /// A custom [CacheManager] for network rasters.
  ///
  /// Defaults to the manager for [cacheBucket]. SVGs use the SVG byte cache.
  final CacheManager? cacheManager;

  /// The width to decode the image to in memory.
  ///
  /// **Optimization:** If null, [ImageView] automatically calculates this based on
  /// the widget's [width] to save RAM.
  final int? memCacheWidth;

  /// The height to decode the image to in memory.
  final int? memCacheHeight;

  /// The maximum width to store the image on disk.
  ///
  /// Resizes the image before saving to disk to save storage space.
  final int? maxWidthDiskCache;

  /// The maximum height to store the image on disk.
  final int? maxHeightDiskCache;

  /// Callback fired when the user taps the image.
  final VoidCallback? onTap;

  /// Reports an image load failure, including when [errorEnabled] is false.
  final ValueChanged<Object>? onError;

  /// Whether to allow the user to pinch-to-zoom the image.
  ///
  /// Wraps the image in an [InteractiveViewer].
  /// Defaults to `false`.
  final bool enableZoom;

  /// The maximum scale factor for zooming.
  ///
  /// Only used if [enableZoom] is true.
  /// Defaults to `3.0`.
  final double maxScale;

  /// The minimum scale factor for zooming.
  ///
  /// Only used if [enableZoom] is true.
  /// Defaults to `1.0`.
  final double minScale;

  /// The tag for Hero animations.
  ///
  /// If provided, the image will be wrapped in a [Hero] widget.
  final String? heroTag;

  /// The text to display in the default error widget.
  ///
  /// Used when no [errorWidget] or [errorAsset] is provided.
  final String? errorText;

  /// The background color to fill the container with behind the image.
  final Color? backgroundColor;

  /// Alias for [fit].
  final BoxFit? boxFit;

  /// A builder for a custom progress indicator.
  ///
  /// Takes precedence over the static loading placeholder for network rasters.
  final ProgressIndicatorBuilder? progressIndicatorBuilder;

  /// Custom HTTP headers to send with network image requests.
  ///
  /// On the web, raster images use their cache manager for nonempty headers,
  /// a custom [cacheManager], or a generated user-scoped key. Browser CORS
  /// rules apply to those requests. Other rasters use the browser image loader.
  final Map<String, String>? headers;

  /// Whether to continue showing the old image while a new one loads.
  ///
  /// Useful when updating the [url] of an existing [ImageView] to prevent flickering.
  final bool gaplessPlayback;

  /// The center slice for a nine-patch image.
  final Rect? centerSlice;

  /// How to repeat the image if it doesn't fill the layout bounds.
  ///
  /// Defaults to [ImageRepeat.noRepeat].
  final ImageRepeat repeat;

  /// Whether to paint the image in the direction of the [TextDirection].
  final bool matchTextDirection;

  /// Whether to invert the colors of the image.
  ///
  /// Useful for dark mode adaptations of simple icons.
  final bool invertColors;

  /// Whether to paint the image with anti-aliasing.
  final bool isAntiAlias;

  /// Whether to use the old image when the URL changes.
  final bool useOldImageOnUrlChange;

  /// A custom presentation for each raster frame.
  ///
  /// Raster images supply Flutter's frame index and synchronous-load status.
  /// The frame is null while loading. A custom network frame builder controls
  /// the transition. SVGs supply a null frame while loading, then frame zero
  /// with `wasSynchronouslyLoaded` set to false.
  final ImageFrameBuilder? frameBuilder;

  /// The scale factor to apply to the image.
  ///
  /// Defaults to `1.0`.
  final double scale;

  /// The blend mode to apply to the image color.
  final BlendMode? blendMode;

  /// Configuration for the shimmer effect.
  ///
  /// Only used if [useShimmerEffect] is true.
  final ShimmerConfig? shimmerConfig;

  /// The rendering quality of the image.
  ///
  /// Defaults to [FilterQuality.low] for performance.
  final FilterQuality filterQuality;

  /// The cache bucket for network rasters and the default for [isPrivateImage].
  ///
  /// Defaults to [ImageCacheBucket.content].
  final ImageCacheBucket cacheBucket;

  /// Whether generated network cache keys are scoped to the active user.
  ///
  /// Defaults to true for [ImageCacheBucket.avatar]. An explicit [cacheKey]
  /// takes precedence. Mounted private images follow active user changes.
  final bool isPrivateImage;

  /// The supplied URL when it has a valid host, or an empty string.
  String generateUrl() {
    final value = url;
    if (value == null || Uri.tryParse(value)?.host.isNotEmpty != true) {
      return '';
    }
    return value;
  }

  /// The configured widget for a pending load or a non-null [error].
  ///
  /// With no error, [isLoading] must be true to display a placeholder.
  Widget generatePlaceholder({
    Object? error,
    StackTrace? stackTrace,
    bool isLoading = true,
  }) {
    if (error == null) {
      if (!isLoading || !placeHolderEnabled) return const SizedBox.shrink();

      // Use custom placeholder widget if provided
      if (placeholderWidget != null) return placeholderWidget!;

      // Use placeholder asset if provided
      if (placeholderAsset != null) {
        return ImagePlaceholders.assetPlaceholder(
          placeholderAsset!,
          width: width,
          height: height,
          fit: fit ?? BoxFit.contain,
          package: package,
        );
      }

      // Use shimmer effect if enabled
      if (useShimmerEffect) {
        return ImagePlaceholders.shimmerPlaceholder(
          width: width,
          height: height,
          shimmerConfig: shimmerConfig,
        );
      }

      // Default loading indicator
      return ImagePlaceholders.loadingIndicator(width: width, height: height);
    }

    if (!errorEnabled) return const SizedBox.shrink();
    if (errorWidget != null) return errorWidget!;

    // Use error asset if provided
    if (errorAsset != null) {
      return ImagePlaceholders.assetPlaceholder(
        errorAsset!,
        width: width,
        height: height,
        fit: fit ?? BoxFit.contain,
        package: package,
      );
    }

    // Default error widget
    return ImagePlaceholders.errorPlaceholder(
      width: width,
      height: height,
      message: errorText,
    );
  }

  Widget _failedImage(
    Object error, [
    StackTrace? stackTrace,
    bool Function()? isCurrent,
  ]) {
    final child = generatePlaceholder(error: error, stackTrace: stackTrace);
    final callback = onError;
    if (callback == null) return child;
    final Object source = path != null
        ? (path: path)
        : asset != null
        ? (asset: asset, package: package)
        : (url: url);
    return _ImageLoadError(
      key: ValueKey(source),
      error: error,
      onError: (error) {
        if (isCurrent == null || isCurrent()) callback(error);
      },
      child: child,
    );
  }

  Widget _rasterImage(
    ImageProvider<Object> source, {
    int? cacheWidth,
    Key? scopeKey,
    OctoProgressIndicatorBuilder? progressBuilder,
    ImageErrorWidgetBuilder? errorBuilder,
    VoidCallback? onFrame,
    bool sizedProvider = false,
  }) => _RasterImage(
    key: scopeKey,
    view: this,
    request: (source, cacheWidth, memCacheHeight),
    errorBuilder: errorBuilder,
    onFrame: onFrame,
    source: sizedProvider
        ? source
        : ResizeImage.resizeIfNeeded(cacheWidth, memCacheHeight, source),
    progressBuilder: progressBuilder,
  );

  Widget _svgPicture(
    BuildContext context,
    Object source,
    Future<Uint8List> Function() read,
  ) {
    final theme =
        svgTheme ?? DefaultSvgTheme.of(context)?.theme ?? const SvgTheme();
    final buildFrame = frameBuilder;
    Widget loading(BuildContext context) {
      final placeholder = placeHolderEnabled
          ? generatePlaceholder()
          : SizedBox(width: width, height: height);
      return buildFrame?.call(context, placeholder, null, false) ?? placeholder;
    }

    Widget labeled(Widget child) => Semantics(
      container: semanticLabel != null,
      image: true,
      label: semanticLabel,
      textDirection: Directionality.maybeOf(context) ?? TextDirection.ltr,
      child: child,
    );

    return _PreparedSvg(
      source: source,
      theme: theme,
      read: read,
      builder: (context, snapshot) {
        if (snapshot.hasError) {
          return labeled(_failedImage(snapshot.error!, snapshot.stackTrace));
        }
        final data = snapshot.data;
        if (data == null) return labeled(loading(context));
        return SvgPicture(
          _CompiledSvg(data),
          fit: fit ?? boxFit ?? BoxFit.contain,
          width: width,
          height: height,
          colorFilter: opacity > 0
              ? ColorFilter.mode(
                  Colors.white.withValues(alpha: opacity),
                  BlendMode.modulate,
                )
              : svgColor != null
              ? ColorFilter.mode(svgColor!, BlendMode.srcIn)
              : null,
          alignment: alignment,
          matchTextDirection: matchTextDirection,
          semanticsLabel: semanticLabel,
          placeholderBuilder: placeHolderEnabled || buildFrame != null
              ? loading
              : null,
          errorBuilder: (_, error, stackTrace) =>
              _failedImage(error, stackTrace),
          imageBuilder: buildFrame == null
              ? null
              : (context, child) => buildFrame(context, child, 0, false),
        );
      },
    );
  }

  bool _isSvg(String path) => isSVG || path.toLowerCase().endsWith('.svg');

  Widget _generateAssetImage(BuildContext context, String asset) {
    if (_isSvg(asset)) {
      final bundle = DefaultAssetBundle.of(context);
      final name = package == null ? asset : 'packages/$package/$asset';
      final source = SvgAssetLoader(
        asset,
        packageName: package,
        theme: svgTheme,
      ).cacheKey(context);
      return _svgPicture(
        context,
        source,
        () async => Uint8List.sublistView(await bundle.load(name)),
      );
    }
    final bundle = DefaultAssetBundle.of(context);
    final source = scale == 1
        ? AssetImage(asset, package: package, bundle: bundle)
        : ExactAssetImage(
            asset,
            package: package,
            bundle: bundle,
            scale: scale,
          );
    return _rasterImage(source, cacheWidth: memCacheWidth);
  }

  Widget _generatePathImage(BuildContext context, String path) {
    if (kIsWeb) {
      return _failedImage('Local file paths are unavailable on the web.');
    }
    if (isThumbnail) {
      return _failedImage('Failed to generate thumbnail');
    }
    if (_isSvg(path)) {
      final theme =
          svgTheme ?? DefaultSvgTheme.of(context)?.theme ?? const SvgTheme();
      return _svgPicture(context, (path, theme), () => readSvgFile(path));
    }
    return _rasterImage(
      fileImageProvider(path, scale),
      cacheWidth: memCacheWidth,
    );
  }

  Widget _generateNetworkImage(BuildContext context, String? user) {
    final imageUrl = generateUrl();
    if (imageUrl.isEmpty) return _failedImage('Invalid URL');

    final uri = Uri.parse(imageUrl);
    final userScope =
        isPrivateImage && cacheKey == null && (user?.isNotEmpty ?? false)
        ? user
        : null;
    if (_isSvg(uri.path)) {
      final requestHeaders = Map<String, String>.unmodifiable(
        headers ?? const {},
      );
      final source = networkSvgCacheKey(
        context,
        imageUrl,
        theme: svgTheme,
        headers: headers,
        cacheKey: cacheKey,
        userScope: userScope,
      );
      return _svgPicture(context, source, () async {
        final response = await http.get(uri, headers: requestHeaders);
        if (response.statusCode < 200 || response.statusCode >= 300) {
          throw http.ClientException(
            'Image request failed with status ${response.statusCode}',
            uri,
          );
        }
        return response.bodyBytes;
      });
    }

    final manager = cacheManager ?? imageCaches.getManager(cacheBucket);
    final key =
        cacheKey ??
        imageCaches.buildCacheKey(imageUrl, isPrivate: isPrivateImage);
    final cacheWidth = memCacheWidth ?? _calculateMemCacheWidth();
    final useHttp = usesHttpImageLoader(
      isPrivate: isPrivateImage,
      userId: user,
      cacheKey: cacheKey,
      headers: headers,
      hasCustomManager: cacheManager != null,
    );
    final managed = kIsWeb && useHttp
        ? ManagedWebImageProvider(
            imageUrl,
            cacheManager: manager,
            cacheKey: key,
            headers: headers,
            maxWidth: maxWidthDiskCache,
            maxHeight: maxHeightDiskCache,
            scale: scale,
            memCacheWidth: cacheWidth,
            memCacheHeight: memCacheHeight,
          )
        : null;
    final ImageProvider<Object> provider =
        managed ??
        CachedNetworkImageProvider(
          imageUrl,
          cacheManager: manager,
          cacheKey: key,
          headers: headers,
          maxWidth: maxWidthDiskCache,
          maxHeight: maxHeightDiskCache,
          scale: scale,
          imageRenderMethodForWeb: useHttp ? .HttpGet : .HtmlImage,
        );
    return _NetworkRaster(
      key: userScope == null ? null : ValueKey(userScope),
      view: this,
      provider: provider,
      cacheWidth: cacheWidth,
      sizedProvider: managed != null,
    );
  }

  /// Calculate optimal memory cache width based on widget width.
  ///
  /// This prevents loading a 1080p image into RAM when displaying
  /// a 50x50 thumbnail, which would waste memory.
  int? _calculateMemCacheWidth() {
    if (width != null && width!.isFinite) {
      // 2x for retina/high-DPI displays, clamped to reasonable bounds
      return (width! * 2).toInt().clamp(50, 2000);
    }

    // SAFETY NET: If width is infinite, default to 1080px.
    // Returning null here loads full-res images, crashing low-end Androids.
    return 1080;
  }

  @override
  Widget build(BuildContext context) {
    Widget image;

    // Determine image source
    if (path != null) {
      image = _generatePathImage(context, path!);
    } else if (asset != null) {
      image = _generateAssetImage(context, asset!);
    } else if (isPrivateImage && cacheKey == null) {
      image = ValueListenableBuilder<String?>(
        valueListenable: activeCacheUserId,
        builder: (context, user, _) => _generateNetworkImage(context, user),
      );
    } else {
      image = _generateNetworkImage(context, null);
    }

    // Apply background color if specified
    if (backgroundColor != null) {
      image = ColoredBox(color: backgroundColor!, child: image);
    }

    // Apply clipping if needed
    if (circular) {
      image = ClipOval(child: image);
    } else if (radius != null || borderRadius != null) {
      image = ClipRRect(
        borderRadius: borderRadius ?? BorderRadius.circular(radius!),
        child: image,
      );
    }

    // Apply color inversion if needed
    if (invertColors) {
      image = ColorFiltered(
        colorFilter: const ColorFilter.matrix([
          -1,
          0,
          0,
          0,
          255,
          0,
          -1,
          0,
          0,
          255,
          0,
          0,
          -1,
          0,
          255,
          0,
          0,
          0,
          1,
          0,
        ]),
        child: image,
      );
    }

    // Apply grey overlay if needed
    if (isGreyedOut) {
      image = Stack(
        children: [
          image,
          Positioned.fill(
            child: ColoredBox(color: Colors.grey.withValues(alpha: 0.7)),
          ),
        ],
      );
    }

    // Apply hero animation if tag provided
    if (heroTag != null) {
      image = Hero(tag: heroTag!, child: image);
    }

    // Apply zoom functionality if enabled
    if (enableZoom) {
      image = InteractiveViewer(
        maxScale: maxScale,
        minScale: minScale,
        child: image,
      );
    }

    // Apply tap handler if provided
    if (onTap != null) {
      image = GestureDetector(onTap: onTap, child: image);
    }

    return image;
  }
}

class _NetworkRaster extends StatefulWidget {
  const _NetworkRaster({
    super.key,
    required this.view,
    required this.provider,
    required this.cacheWidth,
    required this.sizedProvider,
  });
  final ImageView view;
  final ImageProvider<Object> provider;
  final int? cacheWidth;
  final bool sizedProvider;

  Object get memoryIdentity => (provider, cacheWidth, view.memCacheHeight);

  @override
  State<_NetworkRaster> createState() => _NetworkRasterState();
}

class _NetworkRasterState extends State<_NetworkRaster> {
  late ImageProvider<Object> _provider;
  late String _startedUrl;
  Object _request = Object();
  Key _presentation = UniqueKey();
  bool _hasPixels = false;
  bool _failed = false;
  bool _retryScheduled = false;

  @override
  void initState() {
    super.initState();
    _provider = widget.provider;
    _startedUrl = widget.view.url!;
  }

  bool get _gapless =>
      widget.view.gaplessPlayback || widget.view.useOldImageOnUrlChange;

  void _startCurrentRequest() {
    if (!_gapless || !_hasPixels || _failed) {
      _presentation = UniqueKey();
      _hasPixels = false;
    }
    _provider = widget.provider;
    _startedUrl = widget.view.url!;
    _request = Object();
    _failed = false;
    _retryScheduled = false;
  }

  @override
  void didUpdateWidget(_NetworkRaster oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.memoryIdentity != widget.memoryIdentity ||
        (_failed && _startedUrl != widget.view.url)) {
      _startCurrentRequest();
    }
  }

  Widget _error(Object request, Object error, StackTrace? stack) {
    final view = widget.view;
    if (!identical(request, _request)) return view.generatePlaceholder();
    _hasPixels = false;
    _failed = true;
    if (_startedUrl != view.url) {
      // The resource key stayed the same while its signed URL changed. Reuse a
      // successful shared stream, but retry its failure with the current URL.
      if (!_retryScheduled) {
        _retryScheduled = true;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && identical(request, _request)) {
            setState(_startCurrentRequest);
          }
        });
      }
      return view.generatePlaceholder();
    }
    return view._failedImage(
      error,
      stack,
      () =>
          mounted &&
          identical(request, _request) &&
          _startedUrl == widget.view.url,
    );
  }

  @override
  Widget build(BuildContext context) {
    final view = widget.view;
    final request = _request;
    void frameReady() {
      if (identical(request, _request)) {
        _hasPixels = true;
        _failed = false;
      }
    }

    Widget reportFailure(
      BuildContext context,
      Object error,
      StackTrace? stack,
    ) => _error(request, error, stack);
    final progressBuilder = view.progressIndicatorBuilder;
    Widget progress(BuildContext context, ImageChunkEvent? event) =>
        progressBuilder!(
          context,
          view.url!,
          DownloadProgress(
            view.url!,
            event?.expectedTotalBytes,
            event?.cumulativeBytesLoaded ?? 0,
          ),
        );

    if (view.frameBuilder != null) {
      return view._rasterImage(
        _provider,
        scopeKey: _presentation,
        cacheWidth: widget.cacheWidth,
        sizedProvider: widget.sizedProvider,
        progressBuilder: progressBuilder == null ? null : progress,
        onFrame: frameReady,
        errorBuilder: reportFailure,
      );
    }
    final reduced = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    final image = OctoImage(
      key: _presentation,
      image: _provider,
      imageBuilder: (_, child) {
        frameReady();
        return child;
      },
      fit: view.fit ?? view.boxFit,
      width: view.width,
      height: view.height,
      alignment: view.alignment,
      repeat: view.repeat,
      matchTextDirection: view.matchTextDirection,
      color: view.opacity > 0
          ? Colors.white.withValues(alpha: view.opacity)
          : null,
      colorBlendMode: view.opacity > 0 ? BlendMode.modulate : view.blendMode,
      filterQuality: view.filterQuality,
      memCacheWidth: widget.sizedProvider ? null : widget.cacheWidth,
      memCacheHeight: widget.sizedProvider ? null : view.memCacheHeight,
      // An empty placeholder still enables the configured image fade.
      placeholderBuilder: progressBuilder == null
          ? (_) => view.generatePlaceholder()
          : null,
      progressIndicatorBuilder: progressBuilder == null ? null : progress,
      errorBuilder: reportFailure,
      placeholderFadeInDuration: view.placeHolderEnabled && !reduced
          ? view.fadeInDuration
          : Duration.zero,
      fadeInDuration: reduced ? Duration.zero : view.fadeInDuration,
      fadeOutDuration: reduced ? Duration.zero : view.fadeOutDuration,
      fadeInCurve: view.fadeInCurve,
      fadeOutCurve: view.fadeOutCurve,
      gaplessPlayback: _gapless,
    );
    return view.semanticLabel == null
        ? image
        : Semantics(image: true, label: view.semanticLabel, child: image);
  }
}

class _RasterImage extends StatefulWidget {
  const _RasterImage({
    super.key,
    required this.view,
    required this.request,
    required this.source,
    required this.progressBuilder,
    required this.errorBuilder,
    required this.onFrame,
  });
  final ImageView view;
  final Object request;
  final ImageProvider<Object> source;
  final OctoProgressIndicatorBuilder? progressBuilder;
  final ImageErrorWidgetBuilder? errorBuilder;
  final VoidCallback? onFrame;

  @override
  State<_RasterImage> createState() => _RasterImageState();
}

class _RasterImageState extends State<_RasterImage> {
  bool _hasPixels = false;
  Key _streamKey = UniqueKey();

  bool get _gapless =>
      widget.view.gaplessPlayback ||
      (widget.view.path == null &&
          widget.view.asset == null &&
          widget.view.useOldImageOnUrlChange);

  @override
  void didUpdateWidget(_RasterImage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.request != widget.request && (!_gapless || !_hasPixels)) {
      // Image can retain its last exception until the new stream emits an event.
      // Only an actual decoded frame should survive a gapless replacement.
      _streamKey = UniqueKey();
    }
  }

  @override
  Widget build(BuildContext context) {
    final view = widget.view;
    final progressBuilder = widget.progressBuilder;
    final gapless = _gapless;
    int? frame;
    var synchronous = false;

    Widget present(
      BuildContext context,
      Widget child, [
      ImageChunkEvent? progress,
    ]) {
      if (frame != null) {
        _hasPixels = true;
        widget.onFrame?.call();
      } else if (!gapless || !_hasPixels) {
        _hasPixels = false;
        if (progressBuilder != null) {
          child = progressBuilder(context, progress);
        } else if (view.placeHolderEnabled) {
          child = view.generatePlaceholder();
        }
      }
      return view.frameBuilder?.call(context, child, frame, synchronous) ??
          child;
    }

    return Image(
      key: _streamKey,
      image: widget.source,
      width: view.width,
      height: view.height,
      fit: view.fit ?? view.boxFit,
      alignment: view.alignment,
      colorBlendMode: view.opacity > 0 ? BlendMode.modulate : view.blendMode,
      color: view.opacity > 0
          ? Colors.white.withValues(alpha: view.opacity)
          : null,
      // Image runs its frame builder immediately before its loading builder.
      // The latter can then present the same frame alongside its current chunk.
      frameBuilder: (context, child, index, loadedSynchronously) {
        frame = index;
        synchronous = loadedSynchronously;
        return progressBuilder == null ? present(context, child) : child;
      },
      loadingBuilder: progressBuilder == null ? null : present,
      errorBuilder: (context, error, stackTrace) {
        _hasPixels = false;
        return widget.errorBuilder?.call(context, error, stackTrace) ??
            view._failedImage(error, stackTrace);
      },
      semanticLabel: view.semanticLabel,
      gaplessPlayback: gapless,
      centerSlice: view.centerSlice,
      repeat: view.repeat,
      matchTextDirection: view.matchTextDirection,
      isAntiAlias: view.isAntiAlias,
      filterQuality: view.filterQuality,
    );
  }
}

class _ImageLoadError extends StatefulWidget {
  const _ImageLoadError({
    required super.key,
    required this.error,
    required this.onError,
    required this.child,
  });
  final Object error;
  final ValueChanged<Object> onError;
  final Widget child;

  @override
  State<_ImageLoadError> createState() => _ImageLoadErrorState();
}

class _ImageLoadErrorState extends State<_ImageLoadError> {
  @override
  void initState() {
    super.initState();
    _report();
  }

  @override
  void didUpdateWidget(_ImageLoadError oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(widget.error, oldWidget.error)) _report();
  }

  void _report() {
    final error = widget.error;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && identical(error, widget.error)) widget.onError(error);
    });
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

class _PreparedSvg extends StatefulWidget {
  const _PreparedSvg({
    required this.source,
    required this.theme,
    required this.read,
    required this.builder,
  });
  final Object source;
  final SvgTheme theme;
  final Future<Uint8List> Function() read;
  final AsyncWidgetBuilder<ByteData> builder;

  @override
  State<_PreparedSvg> createState() => _PreparedSvgState();
}

class _PreparedSvgState extends State<_PreparedSvg> {
  late Future<ByteData> _data = _load();

  Future<ByteData> _load() =>
      loadSvgBytes(widget.source, widget.theme, widget.read);

  @override
  void didUpdateWidget(_PreparedSvg oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.source != widget.source) _data = _load();
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<ByteData>(
    key: ObjectKey(_data),
    future: _data,
    builder: widget.builder,
  );
}

class _CompiledSvg extends BytesLoader {
  const _CompiledSvg(this.data);
  final ByteData data;

  @override
  bool operator ==(Object other) =>
      other is _CompiledSvg && identical(data, other.data);

  @override
  int get hashCode => identityHashCode(data);

  @override
  Object cacheKey(BuildContext? context) => data;
  @override
  Future<ByteData> loadBytes(BuildContext? context) => SynchronousFuture(data);
}
