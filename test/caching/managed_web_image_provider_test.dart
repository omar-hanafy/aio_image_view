import 'dart:async';
import 'dart:convert';
import 'dart:ui' as ui;

import 'package:aio_image_view/src/caching/cache_write_barrier.dart';
import 'package:aio_image_view/src/caching/managed_web_image_provider.dart';
import 'package:cached_network_image/cached_network_image.dart';
import 'package:file/file.dart' show FileSystemException;
import 'package:file/memory.dart';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/painting.dart';
import 'package:flutter_cache_manager/flutter_cache_manager.dart';
import 'package:flutter_test/flutter_test.dart';

const _url = 'https://images.example.org/avatar';
const _redPng =
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGP4z8DwHwAFAAH/iZk9HQAAAABJRU5ErkJggg==';
const _bluePng =
    'iVBORw0KGgoAAAANSUhEUgAAAAIAAAABCAYAAAD0In+KAAAAEUlEQVR4nGNkYPj/n4GBgQEACwcCAKXJIuMAAAAASUVORK5CYII=';
// Valid PNG metadata with an invalid DEFLATE stream in the image body.
const _damagedPng =
    'iVBORw0KGgoAAAANSUhEUgAAAAIAAAABCAYAAAD0In+KAAAAKElEQVRkZWZpbml0ZWx5IG5vdCBhIGNvbXByZXNzZWQgcGl4ZWwgc3RyZWFtpPxsQAAAAABJRU5ErkJggg==';
const _animatedGif =
    'R0lGODlhAgABAIEAAP8AAAAAAAAAAAAAACH/C05FVFNDQVBFMi4wAwEBAAAh+QQABgAAACwAAAAAAgABAAAIBQABAAgIACH5BAEGAAEALAAAAAACAAEAgQAA/wAAAAAAAAAAAAgFAAEACAgAOw==';

FileInfo _file(List<int> bytes) {
  final file = MemoryFileSystem().file('/avatar')..writeAsBytesSync(bytes);
  return FileInfo(file, FileSource.Cache, DateTime(2040), _url);
}

class _Cache extends Fake implements BaseCacheManager {
  late Stream<FileResponse> Function() responses;
  String? requestedUrl;
  String? requestedKey;
  Map<String, String>? requestedHeaders;
  bool? requestedProgress;
  final removed = <String>[];
  final removal = Completer<void>();
  int requests = 0;
  FileInfo? stored;
  StateError? removalFailure;

  @override
  Stream<FileResponse> getFileStream(
    String url, {
    String? key,
    Map<String, String>? headers,
    bool withProgress = false,
  }) {
    requests++;
    requestedUrl = url;
    requestedKey = key;
    requestedHeaders = headers;
    requestedProgress = withProgress;
    return responses().map((event) {
      if (event is FileInfo) stored = event;
      return event;
    });
  }

  @override
  Future<FileInfo?> getFileFromCache(
    String key, {
    bool ignoreMemCache = false,
  }) async => stored;

  @override
  Future<void> removeFile(String key) async {
    removed.add(key);
    if (!removal.isCompleted) removal.complete();
    if (removalFailure case final StateError failure) throw failure;
  }
}

class _LookupCache extends CacheManager
    with ImageCacheManager, TrackedCacheStreams {
  _LookupCache()
    : super(
        trackCacheWrites(
          Config(
            'managed-images',
            fileSystem: MemoryCacheSystem(),
            repo: JsonCacheInfoRepository.withFile(
              MemoryFileSystem().file('/cache.json'),
            ),
          ),
        ),
      );

  Future<void> Function()? afterLookup;

  @override
  Future<FileInfo?> getFileFromCache(
    String key, {
    bool ignoreMemCache = false,
  }) async {
    final current = await super.getFileFromCache(
      key,
      ignoreMemCache: ignoreMemCache,
    );
    await afterLookup?.call();
    return current;
  }
}

/// Each result is the width of a decoded frame. Cancelling detaches the listener.
Stream<int> _widths(
  ImageProvider<Object> provider, {
  ImageChunkListener? onChunk,
}) {
  return _streamWidths(
    provider.resolve(ImageConfiguration.empty),
    onChunk: onChunk,
  );
}

Stream<int> _streamWidths(ImageStream stream, {ImageChunkListener? onChunk}) {
  final frames = StreamController<int>();
  final listener = ImageStreamListener(
    (image, _) {
      frames.add(image.image.width);
      image.dispose();
    },
    onChunk: onChunk,
    onError: (Object error, StackTrace? stack) => frames.addError(error, stack),
  );
  frames.onListen = () => stream.addListener(listener);
  frames.onCancel = () => stream.removeListener(listener);
  return frames.stream;
}

class _DeferredCodec extends Fake implements ui.Codec {
  final requested = Completer<void>();
  final result = Completer<ui.FrameInfo>();
  bool disposed = false;

  @override
  int get frameCount => 1;
  @override
  int get repetitionCount => 0;
  @override
  Future<ui.FrameInfo> getNextFrame() {
    requested.complete();
    return result.future;
  }

  @override
  void dispose() {
    if (disposed) throw StateError('Codec disposed twice');
    disposed = true;
  }
}

class _AnimationCodec extends _DeferredCodec {
  _AnimationCodec(this.first);
  final ui.FrameInfo first;
  bool primed = false;
  @override
  int get frameCount => 2;
  @override
  Future<ui.FrameInfo> getNextFrame() {
    if (!primed) {
      primed = true;
      return Future.value(first);
    }
    return super.getNextFrame();
  }
}

class _StepCodec extends Fake implements ui.Codec {
  _StepCodec({this.repetitionCount = -1});
  @override
  final int repetitionCount;
  @override
  int get frameCount => 2;
  final reads = <Completer<ui.FrameInfo>>[];
  bool disposed = false;
  @override
  Future<ui.FrameInfo> getNextFrame() {
    final next = Completer<ui.FrameInfo>();
    reads.add(next);
    return next.future;
  }

  @override
  void dispose() {
    if (disposed) throw StateError('Codec disposed twice');
    disposed = true;
  }
}

class _TimedFrame extends Fake implements ui.FrameInfo {
  _TimedFrame(this.image);
  @override
  final ui.Image image;
  @override
  Duration get duration => const Duration(milliseconds: 100);
}

Future<ui.Image> _opaque(WidgetTester tester, String encoded) async {
  final image = await tester.runAsync(() async {
    final codec = await ui.instantiateImageCodec(base64Decode(encoded));
    try {
      return (await codec.getNextFrame()).image;
    } finally {
      codec.dispose();
    }
  });
  return image!;
}

Future<void> _awaitReads(
  WidgetTester tester,
  _StepCodec codec,
  int count,
) async {
  for (
    var attempt = 0;
    attempt < 100 && codec.reads.length < count;
    attempt++
  ) {
    await tester.idle();
    if (codec.reads.length < count) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 5)),
      );
    }
  }
  expect(codec.reads.length, count);
}

class _LateImage extends Fake implements ui.Image {
  bool released = false;
  @override
  void dispose() {
    if (released) throw StateError('Image disposed twice');
    released = true;
  }
}

class _LateFrame extends Fake implements ui.FrameInfo {
  @override
  final _LateImage image = _LateImage();
}

ImageStream _withDecoder(
  ManagedWebImageProvider provider,
  ImageDecoderCallback decode,
) {
  // This fixture controls exactly when each engine codec receives a first frame.
  // ignore: invalid_use_of_protected_member
  final completer = provider.loadImage(provider, decode);
  return ImageStream()..setCompleter(completer);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late _Cache cache;
  late ManagedWebImageProvider provider;
  const headers = {'Authorization': 'Bearer test-account'};

  setUp(() {
    cache = _Cache();
    provider = ManagedWebImageProvider(
      _url,
      cacheManager: cache,
      cacheKey: 'account-avatar',
      headers: headers,
    );
  });

  tearDown(() {
    PaintingBinding.instance.imageCache.clear();
    PaintingBinding.instance.imageCache.clearLiveImages();
  });

  test(
    'forwards progress, request headers and key, then recovers from a bad stale file',
    () async {
      cache.responses = () => Stream.fromIterable([
        DownloadProgress(_url, 10, 7),
        _file([1, 2, 3]),
        _file(base64Decode(_bluePng)),
      ]);
      final chunks = <ImageChunkEvent>[];
      expect(await _widths(provider, onChunk: chunks.add).first, 2);
      expect(cache.requestedUrl, _url);
      expect(cache.requestedKey, 'account-avatar');
      expect(cache.requestedHeaders, headers);
      expect(cache.requestedProgress, isTrue);
      expect(chunks.single.cumulativeBytesLoaded, 7);
      expect(chunks.single.expectedTotalBytes, 10);
      expect(cache.removed, isEmpty);
    },
  );

  test(
    'reports unreadable bytes, evicts only their key and retries the same provider',
    () async {
      final missing = MemoryFileSystem().file('/no-such-image');
      cache.responses = () => Stream.value(
        FileInfo(missing, FileSource.Cache, DateTime(2040), _url),
      );
      cache.removalFailure = StateError('cannot delete');
      await expectLater(
        _widths(provider).first,
        throwsA(isA<FileSystemException>()),
      );
      expect(cache.removed, ['account-avatar']);

      cache.responses = () => Stream.value(_file(base64Decode(_redPng)));
      expect(await _widths(provider).first, 1);
    },
  );

  test(
    'corrupt bytes reach the image error listener and are evicted',
    () async {
      cache.responses = () => Stream.value(_file([1, 2, 3]));
      await expectLater(_widths(provider).first, throwsA(isA<Exception>()));
      expect(cache.removed, ['account-avatar']);
    },
  );

  test('an empty response reports an error without removing a file', () async {
    cache.responses = () => const Stream.empty();
    await expectLater(_widths(provider).first, throwsStateError);
    expect(cache.removed, isEmpty);
  });

  test(
    'keeps the transport error when refresh fails after a corrupt cache hit',
    () async {
      final transportError = StateError('offline');
      cache.responses = () async* {
        yield _file([1, 2, 3]);
        throw transportError;
      };
      await expectLater(_widths(provider).first, throwsA(same(transportError)));
      expect(cache.removed, ['account-avatar']);
    },
  );

  test(
    'presents stale then fresh frames and keeps a valid frame after a bad refresh',
    () async {
      final events = StreamController<FileResponse>();
      cache.responses = () => events.stream;
      final finishedRefresh = Completer<void>();
      final providerStream = provider.resolve(ImageConfiguration.empty);
      final frames = StreamIterator(
        _streamWidths(
          providerStream,
          onChunk: (_) => finishedRefresh.complete(),
        ),
      );
      addTearDown(frames.cancel);
      events.add(_file(base64Decode(_redPng)));
      expect(await frames.moveNext(), isTrue);
      expect(frames.current, 1);
      events.add(_file(base64Decode(_bluePng)));
      expect(await frames.moveNext(), isTrue);
      expect(frames.current, 2);
      events.add(_file([1, 2, 3]));
      events.add(DownloadProgress(_url, 10, 10));
      await events.close();
      await finishedRefresh.future;
      await cache.removal.future;
      await Future<void>.delayed(Duration.zero);
      expect(cache.removed, ['account-avatar']);
      // The current stream keeps its good frame. A new resolve refetches.
      expect(await _streamWidths(providerStream).first, 2);
      cache.responses = () => Stream.value(_file(base64Decode(_redPng)));
      expect(await _widths(provider).first, 1);
      expect(cache.requests, 2);
    },
  );

  test(
    'isolates managers, ordinary providers, headers and resize sizes, without exposing credentials',
    () async {
      final other = _Cache()
        ..responses = () => Stream.value(_file(base64Decode(_bluePng)));
      cache.responses = () => Stream.value(_file(base64Decode(_redPng)));
      const token = 'private-fixture-header';
      final originalHeaders = {'Authorization': token};
      final a = ManagedWebImageProvider(
        _url,
        cacheManager: cache,
        cacheKey: 'shared',
        headers: originalHeaders,
      );
      originalHeaders['Authorization'] = 'changed after construction';
      final again = ManagedWebImageProvider(
        '$_url?rotated',
        cacheManager: cache,
        cacheKey: 'shared',
        headers: const {'Authorization': token},
      );
      final b = ManagedWebImageProvider(
        _url,
        cacheManager: other,
        cacheKey: 'shared',
        headers: const {'Authorization': token},
      );
      final plain = CachedNetworkImageProvider(
        _url,
        cacheManager: cache,
        cacheKey: 'shared',
      );
      expect(a, again);
      expect(a.hashCode, again.hashCode);
      expect(a, isNot(b));
      expect(a, isNot(plain));
      expect(plain, isNot(a));
      expect(a.toString(), isNot(contains(token)));
      expect(
        a,
        isNot(
          ManagedWebImageProvider(
            _url,
            cacheManager: cache,
            cacheKey: 'shared',
            headers: const {'Authorization': 'other'},
          ),
        ),
      );
      expect(await _widths(a).first, 1);
      expect(await _widths(again).first, 1);
      expect(await _widths(b).first, 2);
      expect(cache.requests, 1);
      expect(other.requests, 1);
      expect(
        a,
        isNot(
          ManagedWebImageProvider(
            _url,
            cacheManager: cache,
            cacheKey: 'shared',
            headers: const {'Authorization': token},
            memCacheWidth: 1,
          ),
        ),
      );
    },
  );

  test(
    'a late first frame cannot overwrite a fresh image and its handles are released',
    () async {
      final files = StreamController<FileResponse>();
      cache.responses = () => files.stream;
      final stale = _DeferredCodec();
      var calls = 0;
      final stream = _withDecoder(provider, (buffer, {getTargetSize}) async {
        if (++calls == 1) {
          buffer.dispose();
          return stale;
        }
        return ui.instantiateImageCodecWithSize(
          buffer,
          getTargetSize: getTargetSize,
        );
      });
      final frames = StreamIterator(_streamWidths(stream));
      addTearDown(frames.cancel);
      files.add(_file(base64Decode(_redPng)));
      await stale.requested.future;
      files.add(_file(base64Decode(_bluePng)));
      expect(await frames.moveNext(), isTrue);
      expect(frames.current, 2);
      expect(stale.disposed, isTrue);
      final lateFrame = _LateFrame();
      stale.result.complete(lateFrame);
      await files.close();
      await Future<void>.delayed(Duration.zero);
      expect(lateFrame.image.released, isTrue);
      expect(await _streamWidths(stream).first, 2);
    },
  );

  test(
    'a codec that fails on its first frame reports the original error and releases the codec',
    () async {
      final first = _DeferredCodec();
      cache.responses = () => Stream.value(_file(base64Decode(_redPng)));
      final stream = _withDecoder(provider, (buffer, {getTargetSize}) async {
        buffer.dispose();
        return first;
      });
      final error = StateError('first frame did not decode');
      final observed = expectLater(
        _streamWidths(stream).first,
        throwsA(same(error)),
      );
      await first.requested.future;
      first.result.completeError(error);
      await observed;
      expect(first.disposed, isTrue);
      expect(cache.removed, ['account-avatar']);
    },
  );

  test(
    'disposing the last listener releases an outstanding codec and its late frame',
    () async {
      final files = StreamController<FileResponse>();
      cache.responses = () => files.stream;
      final codec = _DeferredCodec();
      final stream = _withDecoder(provider, (buffer, {getTargetSize}) async {
        buffer.dispose();
        return codec;
      });
      final listener = ImageStreamListener((info, _) {
        info.dispose();
        fail('disposed image was displayed');
      });
      stream.addListener(listener);
      files.add(_file(base64Decode(_redPng)));
      await codec.requested.future;
      stream.removeListener(listener);
      expect(codec.disposed, isTrue);
      final frame = _LateFrame();
      codec.result.complete(frame);
      await files.close();
      await Future<void>.delayed(Duration.zero);
      expect(frame.image.released, isTrue);
    },
  );

  test(
    'a resized stale image at scale two does not block a retry after a terminal refresh error',
    () async {
      final resized = ManagedWebImageProvider(
        _url,
        cacheManager: cache,
        cacheKey: 'resized',
        scale: 2,
        memCacheWidth: 1,
      );
      final files = StreamController<FileResponse>();
      cache.responses = () => files.stream;
      final stream = resized.resolve(ImageConfiguration.empty);
      final got = Completer<(int, double)>();
      final reported = Completer<Object>();
      final listener = ImageStreamListener(
        (info, _) {
          if (!got.isCompleted) got.complete((info.image.width, info.scale));
          info.dispose();
        },
        onError: (Object error, StackTrace? stack) {
          if (!got.isCompleted) {
            got.completeError(error, stack);
          } else if (!reported.isCompleted) {
            reported.complete(error);
          }
        },
      );
      stream.addListener(listener);
      try {
        files.add(_file(base64Decode(_bluePng)));
        expect(await got.future, (1, 2.0));
        final missing = StateError('404 after cache hit');
        files.addError(missing);
        await files.close();
        expect(await reported.future, same(missing));
        cache.responses = () => Stream.value(_file(base64Decode(_redPng)));
        expect(await _widths(resized).first, 1);
        expect(cache.requests, 2);
        expect(cache.removed, isEmpty);
      } finally {
        stream.removeListener(listener);
      }
    },
  );

  test(
    'a PNG with readable dimensions but invalid first frame can be retried',
    () async {
      final bytes = base64Decode(_damagedPng);
      final descriptor = await ui.instantiateImageCodec(bytes);
      try {
        await expectLater(descriptor.getNextFrame(), throwsA(anything));
      } finally {
        descriptor.dispose();
      }
      cache.responses = () => Stream.value(_file(bytes));
      await expectLater(_widths(provider).first, throwsA(anything));
      expect(cache.removed, ['account-avatar']);
      cache.responses = () => Stream.value(_file(base64Decode(_redPng)));
      expect(await _widths(provider).first, 1);
      expect(cache.requests, 2);
    },
    skip: kIsWeb,
  ); // On web, some decoders reject the body during codec construction.

  testWidgets(
    'an animation frame finishing after the last listener leaves is released',
    (tester) async {
      final first = await tester.runAsync(() async {
        final decoder = await ui.instantiateImageCodec(base64Decode(_redPng));
        try {
          return await decoder.getNextFrame();
        } finally {
          decoder.dispose();
        }
      });
      final codec = _AnimationCodec(first!);
      cache.responses = () => Stream.value(_file(base64Decode(_redPng)));
      final stream = _withDecoder(provider, (buffer, {getTargetSize}) async {
        buffer.dispose();
        return codec;
      });
      final listener = ImageStreamListener((info, _) => info.dispose());
      stream.addListener(listener);
      try {
        for (var i = 0; i < 30 && !codec.requested.isCompleted; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 10)),
          );
          await tester.pump(const Duration(milliseconds: 60));
        }
        expect(codec.requested.isCompleted, isTrue);
      } finally {
        stream.removeListener(listener);
      }
      expect(codec.disposed, isTrue);
      final lateFrame = _LateFrame();
      codec.result.complete(lateFrame);
      await tester.pump();
      expect(lateFrame.image.released, isTrue);
    },
  );

  for (final replacement in ['none', 'stored', 'in-place', 'resolved']) {
    final replace = replacement != 'none';
    testWidgets(
      replace
          ? 'a later animation failure preserves a $replacement replacement and permits a retry'
          : 'a later animation failure removes current bytes and permits a same-key retry',
      (tester) async {
        final first = await tester.runAsync(() async {
          final decoder = await ui.instantiateImageCodec(base64Decode(_redPng));
          try {
            return await decoder.getNextFrame();
          } finally {
            decoder.dispose();
          }
        });
        final codec = _AnimationCodec(first!);
        final file = _file(base64Decode(_animatedGif));
        cache.responses = () => Stream.value(file);
        final controlled = _withDecoder(provider, (
          buffer, {
          getTargetSize,
        }) async {
          buffer.dispose();
          return codec;
        });
        PaintingBinding.instance.imageCache.putIfAbsent(
          provider,
          () => controlled.completer!,
        );
        final stream = provider.resolve(ImageConfiguration.empty);
        final errors = <Object>[];
        final listener = ImageStreamListener(
          (info, _) => info.dispose(),
          onError: (Object error, StackTrace? _) => errors.add(error),
        );
        stream.addListener(listener);
        try {
          for (var i = 0; i < 30 && !codec.requested.isCompleted; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 10)),
            );
            await tester.pump(const Duration(milliseconds: 60));
          }
          expect(codec.requested.isCompleted, isTrue);
          if (replacement == 'resolved') {
            PaintingBinding.instance.imageCache.evict(provider);
            cache.responses = () => Stream.value(_file(base64Decode(_bluePng)));
            expect(await tester.runAsync(() => _widths(provider).first), 2);
          } else if (replacement == 'in-place') {
            await file.file.writeAsBytes(base64Decode(_bluePng));
          } else if (replace) {
            final replacement = MemoryFileSystem().file('/newer-avatar')
              ..writeAsBytesSync(base64Decode(_bluePng));
            cache.stored = FileInfo(
              replacement,
              FileSource.Online,
              DateTime(2040),
              _url,
            );
          }
          final lateError = StateError('failed second GIF frame');
          codec.result.completeError(lateError);
          await tester.pump();
          expect(errors, [same(lateError)]);
          expect(cache.removed, replace ? isEmpty : ['account-avatar']);
          cache.responses = () => Stream.value(_file(base64Decode(_bluePng)));
          final width = await tester.runAsync(() => _widths(provider).first);
          expect(width, 2);
          expect(cache.requests, 2);
        } finally {
          stream.removeListener(listener);
        }
      },
    );
  }

  test('a queued write survives cleanup of a corrupt managed file', () async {
    final raw = _LookupCache();
    final managed = CacheWriteBarrier(raw);
    addTearDown(managed.dispose);
    await managed.putFile(_url, base64Decode(_redPng));
    final provider = ManagedWebImageProvider(_url, cacheManager: managed);
    final codec = _DeferredCodec();
    final stream = _withDecoder(provider, (buffer, {getTargetSize}) async {
      buffer.dispose();
      return codec;
    });
    final error = StateError('corrupt frame');
    final failed = expectLater(
      _streamWidths(stream).first,
      throwsA(same(error)),
    );
    await codec.requested.future;
    final read = Completer<void>();
    final resume = Completer<void>();
    raw.afterLookup = () {
      raw.afterLookup = null;
      read.complete();
      return resume.future;
    };
    codec.result.completeError(error);
    await read.future;
    final blue = base64Decode(_bluePng);
    final replacement = managed.putFile(_url, blue);
    resume.complete();
    await failed;
    await replacement;
    final stored = await managed.getFileFromCache(_url);
    expect(stored, isNotNull);
    expect(await stored!.file.readAsBytes(), blue);
  });

  test(
    'a replacement with identical file metadata survives a failed decode',
    () async {
      final managed = CacheWriteBarrier(_LookupCache());
      addTearDown(managed.dispose);
      final file = await managed.putFile(_url, base64Decode(_redPng));
      final image = ManagedWebImageProvider(_url, cacheManager: managed);
      final codec = _DeferredCodec();
      final stream = _withDecoder(image, (buffer, {getTargetSize}) async {
        buffer.dispose();
        return codec;
      });
      final error = StateError('corrupt frame');
      final failed = expectLater(
        _streamWidths(stream).first,
        throwsA(same(error)),
      );
      await codec.requested.future;
      final blue = base64Decode(_bluePng);
      await file.writeAsBytes(blue);
      codec.result.completeError(error);
      await failed;
      final current = await managed.getFileFromCache(_url);
      expect(current, isNotNull);
      expect(await current!.file.readAsBytes(), blue);
    },
  );

  test(
    'a replacement stored at another decode size survives a failed first frame',
    () async {
      final damaged = _file(base64Decode(_redPng));
      cache.responses = () => Stream.value(damaged);
      final bad = _DeferredCodec();
      final stream = _withDecoder(provider, (buffer, {getTargetSize}) async {
        buffer.dispose();
        return bad;
      });
      final failure = StateError('bad old frame');
      final result = expectLater(
        _streamWidths(stream).first,
        throwsA(same(failure)),
      );
      await bad.requested.future;
      final replacementFile = MemoryFileSystem().file('/replacement.png')
        ..writeAsBytesSync(base64Decode(_bluePng));
      cache.responses = () => Stream.value(
        FileInfo(replacementFile, FileSource.Online, DateTime(2040), _url),
      );
      final otherSize = ManagedWebImageProvider(
        _url,
        cacheManager: cache,
        cacheKey: 'account-avatar',
        headers: headers,
        memCacheWidth: 2,
      );
      expect(await _widths(otherSize).first, 2);
      bad.result.completeError(failure);
      await result;
      expect(cache.removed, isEmpty);
      expect(await _widths(otherSize).first, 2);
      expect(cache.requests, 2);
    },
  );

  testWidgets('a terminal 404 disconnects a displayed stale animation', (
    tester,
  ) async {
    final red = await _opaque(tester, _redPng);
    final blue = await _opaque(tester, _bluePng);
    addTearDown(red.dispose);
    addTearDown(blue.dispose);
    final codec = _StepCodec();
    final events = StreamController<FileResponse>();
    cache.responses = () => events.stream;
    final stream = _withDecoder(provider, (buffer, {getTargetSize}) async {
      buffer.dispose();
      return codec;
    });
    final shown = <int>[];
    final errors = <Object>[];
    final listener = ImageStreamListener((info, _) {
      shown.add(info.image.width);
      info.dispose();
    }, onError: (Object error, StackTrace? _) => errors.add(error));
    stream.addListener(listener);
    try {
      events.add(_file(base64Decode(_animatedGif)));
      await _awaitReads(tester, codec, 1);
      codec.reads[0].complete(_TimedFrame(red.clone()));
      await tester.idle();
      await tester.pump();
      await _awaitReads(tester, codec, 2);
      expect(shown, [1]);
      final error = StateError('refresh returned 404');
      events.addError(error);
      unawaited(events.close());
      await tester.idle();
      expect(errors, [same(error)]);
      final discarded = blue.clone();
      codec.reads[1].complete(_TimedFrame(discarded));
      await tester.idle();
      await tester.pump(const Duration(milliseconds: 200));
      expect(shown, [1]);
      expect(codec.disposed, isTrue);
      expect(discarded.debugDisposed, isTrue);
    } finally {
      stream.removeListener(listener);
    }
  });

  testWidgets(
    'reattaching before the first scheduled animation frame preserves that frame',
    (tester) async {
      final red = await _opaque(tester, _redPng);
      addTearDown(red.dispose);
      final codec = _StepCodec();
      cache.responses = () => Stream.value(_file(base64Decode(_animatedGif)));
      final stream = _withDecoder(provider, (buffer, {getTargetSize}) async {
        buffer.dispose();
        return codec;
      });
      final shown = <int>[];
      final listener = ImageStreamListener((info, _) {
        shown.add(info.image.width);
        info.dispose();
      });
      stream.addListener(listener);
      final handle = stream.completer!.keepAlive();
      try {
        await _awaitReads(tester, codec, 1);
        codec.reads[0].complete(_TimedFrame(red.clone()));
        await tester.idle();
        stream.removeListener(listener);
        stream.addListener(listener);
        await tester.pump();
        expect(tester.takeException(), isNull);
        expect(shown, [1]);
      } finally {
        stream.removeListener(listener);
        handle.dispose();
      }
    },
  );

  testWidgets(
    'reattaching while the next frame is pending replays the current frame exactly once',
    (tester) async {
      final red = await _opaque(tester, _redPng);
      final blue = await _opaque(tester, _bluePng);
      addTearDown(red.dispose);
      addTearDown(blue.dispose);
      final codec = _StepCodec(repetitionCount: 0);
      cache.responses = () => Stream.value(_file(base64Decode(_animatedGif)));
      final stream = _withDecoder(provider, (buffer, {getTargetSize}) async {
        buffer.dispose();
        return codec;
      });
      final shown = <int>[];
      final listener = ImageStreamListener((info, _) {
        shown.add(info.image.width);
        info.dispose();
      });
      stream.addListener(listener);
      final handle = stream.completer!.keepAlive();
      try {
        await _awaitReads(tester, codec, 1);
        codec.reads[0].complete(_TimedFrame(red.clone()));
        await tester.idle();
        await tester.pump();
        await _awaitReads(tester, codec, 2);
        expect(shown, [1]);
        codec.reads[1].complete(_TimedFrame(blue.clone()));
        await tester.idle();
        stream.removeListener(listener);
        await tester.pump(const Duration(milliseconds: 200));
        expect(shown, [1]);
        expect(codec.reads.length, 2);
        stream.addListener(listener);
        expect(shown, [1, 1]);
        await tester.pump();
        expect(tester.takeException(), isNull);
        expect(shown, [1, 1, 2]);
        expect(codec.reads.length, 2);
        expect(codec.disposed, isTrue);
      } finally {
        stream.removeListener(listener);
        handle.dispose();
      }
    },
  );

  testWidgets('a managed animated GIF displays both original frames', (
    tester,
  ) async {
    cache.responses = () => Stream.value(_file(base64Decode(_animatedGif)));
    final stream = provider.resolve(ImageConfiguration.empty);
    final seen = <ui.Image>[];
    final listener = ImageStreamListener((info, _) {
      seen.add(info.image.clone());
      info.dispose();
    });
    stream.addListener(listener);
    try {
      for (var attempt = 0; attempt < 30 && seen.length < 2; attempt++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump(const Duration(milliseconds: 60));
      }
      expect(seen.length, greaterThanOrEqualTo(2));
      await tester.runAsync(() async {
        // Compare with this engine's GIF decoder. Browser pixel readback can
        // differ from the palette by a channel value even for unmodified frames.
        final source = await ui.instantiateImageCodec(
          base64Decode(_animatedGif),
        );
        try {
          expect(source.frameCount, 2);
          final originalPixels = <List<int>>[];
          for (final displayed in seen.take(2)) {
            final original = (await source.getNextFrame()).image;
            try {
              expect(displayed.width, original.width);
              expect(displayed.height, original.height);
              final expected = (await original.toByteData())!.buffer
                  .asUint8List();
              originalPixels.add(expected);
              expect(
                (await displayed.toByteData())!.buffer.asUint8List(),
                expected,
              );
            } finally {
              original.dispose();
            }
          }
          expect(originalPixels.first, isNot(equals(originalPixels.last)));
        } finally {
          source.dispose();
        }
      });
    } finally {
      stream.removeListener(listener);
      for (final image in seen) {
        image.dispose();
      }
    }
  });
}
