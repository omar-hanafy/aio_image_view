import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/foundation.dart'
    show SynchronousFuture, compute, kDebugMode, kIsWeb;
import 'package:flutter/widgets.dart' show BuildContext;
import 'package:flutter_svg/flutter_svg.dart';
import 'package:vector_graphics_compiler/vector_graphics_compiler.dart'
    as compiler;

// Older SvgNetworkLoaders compare header maps by identity. Their keys cannot
// safely be shared with callers that mutate a map between requests.
const _sampleHeaders = {'Accept': 'image/svg+xml'};
final _headersComparedByValue =
    const SvgNetworkLoader('', headers: _sampleHeaders).cacheKey(null) ==
    SvgNetworkLoader('', headers: Map.of(_sampleHeaders)).cacheKey(null);

/// The compiled SVG key for a network request, including its theme and scope.
SvgCacheKey networkSvgCacheKey(
  BuildContext context,
  String url, {
  SvgTheme? theme,
  Map<String, String>? headers,
  String? cacheKey,
  String? userScope,
}) {
  if (cacheKey == null &&
      userScope == null &&
      (headers == null || _headersComparedByValue)) {
    return SvgNetworkLoader(
      url,
      headers: headers,
      theme: theme,
    ).cacheKey(context);
  }
  return SvgCacheKey(
    keyData: (
      cacheKey ?? url,
      jsonEncode(SplayTreeMap<String, String>.from(headers ?? const {})),
      userScope,
    ),
    theme: theme ?? DefaultSvgTheme.of(context)?.theme ?? const SvgTheme(),
    colorMapper: null,
  );
}

// Cache.evict started handling pending loads in flutter_svg 2.3.4. Test an
// isolated instance so this works across the supported dependency range.
final _evictsPending = _supportsPendingEviction();

bool _supportsPendingEviction() {
  final cache = Cache();
  unawaited(cache.putIfAbsent(0, () => Future.value(ByteData(1))));
  return cache.evict(0);
}

final _legacyPending = <Object, Future<ByteData>>{};
final _legacyRecovery = Object();

class _CacheMiss implements Exception {
  const _CacheMiss();
}

Future<ByteData>? _legacyLookup(Object key) {
  try {
    return svg.cache.putIfAbsent(key, () => throw const _CacheMiss());
  } on _CacheMiss {
    return null;
  }
}

/// Reads and compiles SVG bytes on a cache miss, preserving the original error.
Future<ByteData> loadSvgBytes(
  Object cacheKey,
  SvgTheme theme,
  Future<Uint8List> Function() read,
) {
  Future<ByteData> load() async {
    final input = (await read(), theme.toVgTheme());
    if (kDebugMode || kIsWeb) return _encodeSvg(input);
    return compute(_encodeSvg, input, debugLabel: 'Decode SVG');
  }

  if (_evictsPending) return svg.cache.putIfAbsent(cacheKey, load);

  // A completed legacy cache hit is synchronous. A foreign pending future
  // can be a permanently retained prewarm failure. Listening across Dart
  // error zones would report that failure again and never deliver a result.
  final existing = _legacyLookup(cacheKey);
  if (existing is SynchronousFuture<ByteData>) return existing;
  if (existing != null) {
    final recovered = _legacyLookup((_legacyRecovery, cacheKey, existing));
    if (recovered != null) return recovered;
  }

  return _legacyPending.putIfAbsent(cacheKey, () async {
    try {
      final decoded = SynchronousFuture(await load());
      final shared = svg.cache.putIfAbsent(cacheKey, () => decoded);
      if (shared is SynchronousFuture<ByteData>) return await shared;
      // A prewarm may also have started during our read. Keep only successful
      // bytes under its specific request identity, in the same bounded cache.
      return await svg.cache.putIfAbsent((
        _legacyRecovery,
        cacheKey,
        shared,
      ), () => decoded);
    } finally {
      unawaited(_legacyPending.remove(cacheKey));
    }
  });
}

ByteData _encodeSvg((Uint8List, compiler.SvgTheme) input) {
  final encoded = compiler.encodeSvg(
    xml: utf8.decode(input.$1, allowMalformed: true),
    theme: input.$2,
    debugName: 'ImageView SVG',
    enableClippingOptimizer: false,
    enableMaskingOptimizer: false,
    enableOverdrawOptimizer: false,
  );
  return ByteData.sublistView(encoded);
}
