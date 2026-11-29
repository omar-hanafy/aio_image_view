import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:aio_image_view/src/caching/cache_write_barrier.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter_cache_manager/flutter_cache_manager.dart';

/// An HTTP-backed browser image whose pixels belong to one cache manager.
@immutable
final class ManagedWebImageProvider
    extends ImageProvider<ManagedWebImageProvider> {
  /// Creates a provider for the request and snapshots its headers.
  ManagedWebImageProvider(
    this.url, {
    required this.cacheManager,
    this.cacheKey,
    Map<String, String>? headers,
    this.scale = 1,
    this.maxWidth,
    this.maxHeight,
    this.memCacheWidth,
    this.memCacheHeight,
  }) : headers = headers == null || headers.isEmpty
           ? null
           : Map.unmodifiable(headers);

  /// The original URL sent to the manager, including any signing parameters.
  final String url;

  /// The manager that owns the stored bytes for this image.
  final BaseCacheManager cacheManager;

  /// The public storage key passed to [cacheManager].
  final String? cacheKey;

  /// HTTP headers used to fetch missing or stale bytes.
  final Map<String, String>? headers;

  /// The logical scale of the decoded frames.
  final double scale;

  /// Requested disk resize bounds, retained in the provider identity.
  final int? maxWidth;

  /// Requested disk height, retained in the provider identity.
  final int? maxHeight;

  /// Optional decoded pixel width, capped at the source width.
  final int? memCacheWidth;

  /// Optional decoded pixel height, capped at the source height.
  final int? memCacheHeight;

  String get _storageKey => cacheKey ?? url;

  @override
  Future<ManagedWebImageProvider> obtainKey(ImageConfiguration configuration) =>
      SynchronousFuture(this);

  @override
  ImageStreamCompleter loadImage(
    ManagedWebImageProvider key,
    ImageDecoderCallback decode,
  ) => _ManagedImageStream(key, decode);

  @override
  bool operator ==(Object other) =>
      other is ManagedWebImageProvider &&
      identical(cacheManager, other.cacheManager) &&
      _storageKey == other._storageKey &&
      scale == other.scale &&
      maxWidth == other.maxWidth &&
      maxHeight == other.maxHeight &&
      memCacheWidth == other.memCacheWidth &&
      memCacheHeight == other.memCacheHeight &&
      mapEquals(headers, other.headers);

  @override
  int get hashCode => Object.hash(
    identityHashCode(cacheManager),
    _storageKey,
    scale,
    maxWidth,
    maxHeight,
    memCacheWidth,
    memCacheHeight,
    headers == null
        ? null
        : Object.hashAllUnordered(
            headers!.entries.map(
              (entry) => Object.hash(entry.key, entry.value),
            ),
          ),
  );
}

typedef _Failure = (Object, StackTrace);

/// Validates each file's first frame before it can replace the displayed image.
class _ManagedImageStream extends ImageStreamCompleter {
  _ManagedImageStream(this.key, this.decode) {
    _owners = _managerOwners[key.cacheManager] ??= {};
    _owners[key] = _owner;
    // Register the Flutter image-cache entry before a manager can fail.
    unawaited(Future<void>.microtask(_load));
  }

  // An old animation can outlive eviction and a replacement resolve. Its
  // eventual error must not evict the newer stream from Flutter's image cache.
  static final _managerOwners = Expando<Map<ManagedWebImageProvider, Object>>();
  late final Map<ManagedWebImageProvider, Object> _owners;
  final _owner = Object();
  final ManagedWebImageProvider key;
  final ImageDecoderCallback decode;
  final _decoding = <int, ui.Codec>{};
  StreamIterator<FileResponse>? _input;
  _ManagedAnimation? _animation;
  int _latestFile = 0;
  int _displayedFile = 0;
  bool _disposed = false;
  _Failure? _latestFileError;

  bool _inputFinished = false;
  bool _handledFailure = false;
  ({FileInfo file, Digest? digest})? _failedFile;

  void _animationFailed(
    int revision,
    FileInfo file,
    Digest digest,
    Object error,
    StackTrace stack,
  ) {
    if (_disposed || revision != _latestFile) return;
    _failedFile = (file: file, digest: digest);
    _latestFileError = (error, stack);
    // A still-open manager stream can replace a damaged animation.
    if (_inputFinished) unawaited(_settle(null));
  }

  Future<void> _load() async {
    if (_disposed) return;
    _Failure? transportError;
    final pending = <Future<void>>[];
    try {
      final input = StreamIterator(
        key.cacheManager.getFileStream(
          key.url,
          key: key.cacheKey,
          headers: key.headers,
          withProgress: true,
        ),
      );
      _input = input;
      while (await input.moveNext()) {
        if (_disposed) return;
        final event = input.current;
        if (event is DownloadProgress) {
          reportImageChunkEvent(
            ImageChunkEvent(
              cumulativeBytesLoaded: event.downloaded,
              expectedTotalBytes: event.totalSize,
            ),
          );
        } else if (event is FileInfo) {
          // A fresh response can display before a slow stale decode finishes.
          _latestFileError = null;
          _failedFile = null;
          pending.add(_read(event, ++_latestFile));
        }
      }
    } on Object catch (error, stack) {
      transportError = (error, stack);
    }
    await Future.wait(pending);
    _inputFinished = true;
    if (!_disposed) await _settle(transportError);
  }

  Future<void> _read(FileInfo file, int revision) async {
    ui.FrameInfo? frame;
    Uint8List? bytes;
    try {
      bytes = await file.file.readAsBytes();
      if (_obsolete(revision)) return;
      final buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
      if (_obsolete(revision)) {
        buffer.dispose();
        return;
      }
      final codec = await decode(
        buffer,
        getTargetSize: key.memCacheWidth == null && key.memCacheHeight == null
            ? null
            : _targetSize,
      );
      if (_obsolete(revision)) {
        codec.dispose();
        return;
      }
      _decoding[revision] = codec;
      frame = await codec.getNextFrame();
      if (_obsolete(revision)) return;

      _displayedFile = revision;
      for (final older
          in _decoding.keys.where((value) => value < revision).toList()) {
        _decoding.remove(older)?.dispose();
      }
      _releaseAnimation();
      if (codec.frameCount == 1) {
        final image = frame.image;
        frame = null;
        setImage(ImageInfo(image: image, scale: key.scale));
      } else {
        // A later frame can fail after this path has been overwritten.
        final digest = sha256.convert(bytes);
        final animation = _ManagedAnimation(
          codec,
          frame,
          onFrame: (image) {
            if (_obsolete(revision)) {
              image.dispose();
            } else {
              setImage(ImageInfo(image: image, scale: key.scale));
            }
          },
          onError: (error, stack) =>
              _animationFailed(revision, file, digest, error, stack),
        );
        frame = null;
        _decoding.remove(revision);
        _animation = animation;
        animation.listening = hasListeners;
      }
    } on Object catch (error, stack) {
      if (revision == _latestFile && !_disposed) {
        _latestFileError = (error, stack);
        _failedFile = (
          file: file,
          digest: bytes == null ? null : sha256.convert(bytes),
        );
      }
    } finally {
      frame?.image.dispose();
      _decoding.remove(revision)?.dispose();
    }
  }

  ui.TargetImageSize _targetSize(int width, int height) {
    final requestedWidth = key.memCacheWidth;
    final requestedHeight = key.memCacheHeight;
    final scaledWidth = requestedWidth == null
        ? null
        : math.min(width, requestedWidth);
    final scaledHeight = requestedHeight == null
        ? null
        : math.min(height, requestedHeight);
    // Engines can round a thin image's inferred side down to zero.
    return ui.TargetImageSize(
      width:
          scaledWidth ?? math.max(1, (width * scaledHeight! / height).round()),
      height:
          scaledHeight ?? math.max(1, (height * scaledWidth! / width).round()),
    );
  }

  bool _obsolete(int revision) => _disposed || revision < _displayedFile;

  Future<void> _settle(_Failure? transportError) async {
    if (_handledFailure) return;
    final invalidFile = _latestFileError;
    final failedFile = _failedFile;
    final error =
        transportError ??
        (_displayedFile == _latestFile ? invalidFile : null) ??
        (_displayedFile == 0
            ? invalidFile ??
                  (
                    StateError('The cache manager returned no image file.'),
                    StackTrace.current,
                  )
            : null);
    if (invalidFile == null && error == null) {
      if (_animation == null) _forgetOwner();
      return;
    }
    _handledFailure = true;
    if (error != null) _releaseAnimation();

    if (failedFile != null && _ownsKey) {
      try {
        // A different size or a direct manager write may have replaced the
        // original file while its bytes or any of its frames were decoding.
        Future<bool> matches(FileInfo current) async {
          final original = failedFile.file;
          if (!_ownsKey ||
              !identical(current.file.fileSystem, original.file.fileSystem) ||
              current.file.path != original.file.path ||
              current.originalUrl != original.originalUrl ||
              current.validTill != original.validTill) {
            return false;
          }
          final digest = failedFile.digest;
          // A failed read identifies a missing file only while it stays missing.
          final sameBody = digest == null
              ? !await current.file.exists()
              : await sha256.bind(current.file.openRead()).first == digest;
          return sameBody && _ownsKey;
        }

        final manager = key.cacheManager;
        if (manager is CacheWriteBarrier) {
          await manager.removeFileIf(key._storageKey, matches);
        } else {
          // An external manager may only expose separate lookup and removal.
          final current = await manager.getFileFromCache(key._storageKey);
          if (current != null && await matches(current)) {
            await manager.removeFile(key._storageKey);
          }
        }
      } on Object {
        // Preserve the image/transport error if lookup or removal also fails.
      }
    }
    if (_disposed) return;
    _evict();
    if (!_disposed && error != null) _report(error);
  }

  bool get _ownsKey => identical(_owners[key], _owner);

  void _forgetOwner() {
    if (_ownsKey) _owners.remove(key);
  }

  void _evict() {
    if (!_ownsKey) return;
    _owners.remove(key);
    PaintingBinding.instance.imageCache.evict(key);
  }

  void _report(_Failure failure) {
    reportError(
      context: ErrorDescription('loading a managed browser image'),
      exception: failure.$1,
      stack: failure.$2,
      silent: true,
    );
  }

  @override
  void addListener(ImageStreamListener listener) {
    super.addListener(listener);
    _animation?.listening = hasListeners;
  }

  @override
  void removeListener(ImageStreamListener listener) {
    super.removeListener(listener);
    _animation?.listening = hasListeners;
  }

  void _releaseAnimation() {
    _animation?.dispose();
    _animation = null;
  }

  @override
  void onDisposed() {
    super.onDisposed();
    _disposed = true;
    _forgetOwner();
    unawaited(_input?.cancel());
    _releaseAnimation();
    for (final codec in _decoding.values) {
      codec.dispose();
    }
    _decoding.clear();
  }
}

/// Presents one codec on Flutter frames while the outer stream has listeners.
/// A pause retains the prefetched frame and cancels every scheduled wake-up.
class _ManagedAnimation {
  _ManagedAnimation(
    this._codec,
    this._next, {
    required this.onFrame,
    required this.onError,
  });

  ui.Codec? _codec;
  ui.FrameInfo? _next;
  final void Function(ui.Image) onFrame;
  final void Function(Object, StackTrace) onError;
  bool _listening = false;
  bool _decoding = false;
  int? _callback;
  Timer? _timer;
  int _shown = 0;
  Duration? _shownAt;
  Duration _duration = Duration.zero;

  set listening(bool value) {
    if (_listening == value) return;
    _listening = value;
    if (value) {
      _advance();
    } else {
      _cancelPresentation();
    }
  }

  void _advance() {
    final codec = _codec;
    if (!_listening || codec == null) return;
    if (_next != null) {
      if (_timer == null && _callback == null) {
        _callback = SchedulerBinding.instance.scheduleFrameCallback(_present);
      }
    } else if (!_decoding) {
      unawaited(_readNext(codec));
    }
  }

  Future<void> _readNext(ui.Codec codec) async {
    _decoding = true;
    try {
      final frame = await codec.getNextFrame();
      if (_codec == null) {
        frame.image.dispose();
      } else {
        _next = frame;
      }
    } on Object catch (error, stack) {
      if (_codec != null) {
        dispose();
        onError(error, stack);
      }
    } finally {
      _decoding = false;
    }
    _advance();
  }

  void _present(Duration timestamp) {
    _callback = null;
    final frame = _next;
    final codec = _codec;
    if (!_listening || frame == null || codec == null) return;
    final shownAt = _shownAt;
    if (shownAt != null) {
      final remaining = _duration - (timestamp - shownAt);
      if (remaining > Duration.zero) {
        _timer = Timer(remaining * timeDilation, () {
          _timer = null;
          _advance();
        });
        return;
      }
    }
    _next = null;
    _shownAt = timestamp;
    _duration = frame.duration;
    _shown++;
    if (codec.repetitionCount >= 0 &&
        _shown >= codec.frameCount * (codec.repetitionCount + 1)) {
      _codec = null;
      codec.dispose();
    }
    onFrame(frame.image);
    _advance();
  }

  void _cancelPresentation() {
    _timer?.cancel();
    _timer = null;
    final callback = _callback;
    _callback = null;
    if (callback != null) {
      SchedulerBinding.instance.cancelFrameCallbackWithId(callback);
    }
  }

  void dispose() {
    _listening = false;
    _cancelPresentation();
    _next?.image.dispose();
    _next = null;
    final codec = _codec;
    _codec = null;
    codec?.dispose();
  }
}
