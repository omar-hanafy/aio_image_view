/// Whether a web raster request needs to pass through its cache manager.
bool usesHttpImageLoader({
  required bool isPrivate,
  required String? userId,
  required String? cacheKey,
  Map<String, String>? headers,
  bool hasCustomManager = false,
}) {
  final hasUserScope =
      cacheKey == null && isPrivate && (userId?.isNotEmpty ?? false);
  return hasUserScope || hasCustomManager || (headers?.isNotEmpty ?? false);
}
