import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:aio_image_view/aio_image_view.dart';
import 'package:aio_image_view/src/caching/managed_web_image_provider.dart';
import 'package:cached_network_image/cached_network_image.dart';
import 'package:file/memory.dart';
import 'package:flutter/foundation.dart';
// This is the legacy app theme that the package still supports.
// ignore: deprecated_member_use
import 'package:flutter/material.dart' as sdk;
import 'package:flutter/rendering.dart' show RenderRepaintBoundary;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_cache_manager/flutter_cache_manager.dart';
import 'package:flutter_shimmer_effects/flutter_shimmer_effects.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart' as material;
import 'package:octo_image/octo_image.dart';

const _loading = SizedBox(key: Key('loading'), width: 12, height: 12);
const _failed = SizedBox(key: Key('failed'), width: 12, height: 12);
const _svg =
    '<svg xmlns="http://www.w3.org/2000/svg" width="8" height="8">'
    '<rect width="8" height="8" fill="red"/></svg>';

const _pixel =
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJ'
    'AAAACklEQVR4nGMAAQAABQABDQottAAAAABJRU5Erg==';

Finder get _decodedImage => find.byWidgetPredicate(
  (widget) => widget is RawImage && widget.image != null,
);

Future<void> _pumpUntil(WidgetTester tester, Finder target) async {
  for (var attempt = 0; attempt < 100 && target.evaluate().isEmpty; attempt++) {
    // Native file reads and engine image decoding use the real event loop.
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 10)),
    );
    await tester.pump();
  }
  expect(target, findsOneWidget);
}

Widget _host(Widget child, {bool reducedMotion = false}) => Directionality(
  textDirection: TextDirection.ltr,
  child: MediaQuery(
    data: MediaQueryData(disableAnimations: reducedMotion),
    child: Center(child: child),
  ),
);

const _redPixel =
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGP4z8DwHwAFAAH/iZk9HQAAAABJRU5ErkJggg==';
const _bluePixels =
    'iVBORw0KGgoAAAANSUhEUgAAAAIAAAABCAYAAAD0In+KAAAAEUlEQVR4nGNkYPj/n4GBgQEACwcCAKXJIuMAAAAASUVORK5CYII=';

Future<List<int>?> _centerPixel(
  WidgetTester tester,
  Key boundary,
) => tester.runAsync(() async {
  final box = tester.renderObject<RenderRepaintBoundary>(find.byKey(boundary));
  final image = await box.toImage();
  try {
    final rgba = (await image.toByteData(format: ui.ImageByteFormat.rawRgba))!;
    final offset = ((image.height ~/ 2) * image.width + image.width ~/ 2) * 4;
    return List.generate(4, (i) => rgba.getUint8(offset + i));
  } finally {
    image.dispose();
  }
});

class _RequestedFiles extends Fake implements CacheManager {
  final requests = <String>[];
  final keys = <String?>[];
  final _streams = <String, StreamController<FileResponse>>{};
  final _failures = <String, Object>{};

  @override
  Stream<FileResponse> getFileStream(
    String url, {
    String? key,
    Map<String, String>? headers,
    bool withProgress = false,
  }) {
    requests.add(url);
    keys.add(key);
    final error = _failures[url];
    if (error != null) return Stream.error(error);
    return (_streams[url] ??= StreamController<FileResponse>.broadcast())
        .stream;
  }

  void succeed(String url, String png) {
    final file = MemoryFileSystem().file('/pixel.png')
      ..writeAsBytesSync(base64Decode(png));
    _streams[url]!.add(FileInfo(file, FileSource.Online, DateTime(2040), url));
    unawaited(_streams[url]!.close());
  }

  void fail(String url) {
    final error = StateError('failed: $url');
    _failures[url] = error;
    _streams[url]!.addError(error);
    unawaited(_streams[url]!.close());
  }
}

class _CacheManager extends Fake implements CacheManager {
  final responses = StreamController<FileResponse>.broadcast();
  void completeImage(String url, {String png = _pixel}) {
    final file = MemoryFileSystem().file('/pixel.png')
      ..writeAsBytesSync(base64Decode(png));
    responses.add(FileInfo(file, FileSource.Cache, DateTime(2040), url));
  }

  String? requestedUrl;
  Map<String, String>? requestHeaders;

  @override
  Stream<FileResponse> getFileStream(
    String url, {
    String? key,
    Map<String, String>? headers,
    bool withProgress = false,
  }) {
    requestedUrl = url;
    requestHeaders = headers;
    return responses.stream;
  }
}

class _PendingAssetBundle extends CachingAssetBundle {
  final contents = Completer<ByteData>();

  @override
  Future<ByteData> load(String key) {
    final manifest = const StandardMessageCodec().encodeMessage(
      <String, Object>{},
    )!;
    if (key == 'AssetManifest.bin') return SynchronousFuture(manifest);
    if (key == 'AssetManifest.bin.json') {
      final encoded = jsonEncode(base64Encode(Uint8List.sublistView(manifest)));
      return SynchronousFuture(ByteData.sublistView(utf8.encode(encoded)));
    }
    return contents.future;
  }
}

void main() {
  testWidgets(
    'a fresh signed URL retries a failed raw request with its normalized storage key',
    (tester) async {
      final manager = _RequestedFiles();
      const directory = 'https://images.example/signed.png';
      const oldUrl = '$directory?token=expired';
      const newUrl = '$directory?token=fresh';
      final errors = <String>[];
      const boundary = ValueKey('signed-pixels');
      Widget view(String url) => _host(
        RepaintBoundary(
          key: boundary,
          child: ImageView(
            url: url,
            cacheManager: manager,
            dimension: 20,
            memCacheWidth: 2,
            fit: BoxFit.fill,
            useOldImageOnUrlChange: true,
            placeholderWidget: _loading,
            errorWidget: _failed,
            fadeInDuration: Duration.zero,
            fadeOutDuration: Duration.zero,
            onError: (error) => errors.add(url),
          ),
        ),
      );
      await tester.pumpWidget(view(oldUrl));
      manager.fail(oldUrl);
      await _pumpUntil(tester, find.byKey(_failed.key!));
      expect(errors, [oldUrl]);

      await tester.pumpWidget(view(newUrl));
      expect(manager.requests, [oldUrl, newUrl]);
      expect(manager.keys, [directory, directory]);
      expect(errors, [oldUrl]);
      manager.succeed(newUrl, _bluePixels);
      await _pumpUntil(tester, _decodedImage);
      expect(await _centerPixel(tester, boundary), [0, 0, 255, 255]);
      await tester.pumpWidget(view('$directory?token=still-fresh'));
      expect(await _centerPixel(tester, boundary), [0, 0, 255, 255]);
      expect(manager.requests, [oldUrl, newUrl]);
    },
  );

  testWidgets(
    'gapless handoff paints red then blue and ignores obsolete failures',
    (tester) async {
      final manager = _RequestedFiles();
      const root = 'https://images.example';
      final errors = <String>[];
      const boundary = ValueKey('gapless-pixels');
      Widget view(String path) => _host(
        RepaintBoundary(
          key: boundary,
          child: ImageView(
            url: '$root/$path.png',
            cacheManager: manager,
            dimension: 20,
            memCacheWidth: 2,
            fit: BoxFit.fill,
            useOldImageOnUrlChange: true,
            placeholderWidget: _loading,
            errorWidget: _failed,
            fadeInDuration: Duration.zero,
            fadeOutDuration: Duration.zero,
            onError: (_) => errors.add(path),
          ),
        ),
      );
      await tester.pumpWidget(view('red'));
      manager.succeed('$root/red.png', _redPixel);
      await _pumpUntil(tester, _decodedImage);
      expect(await _centerPixel(tester, boundary), [255, 0, 0, 255]);
      await tester.pumpWidget(view('obsolete'));
      expect(await _centerPixel(tester, boundary), [255, 0, 0, 255]);
      await tester.pumpWidget(view('blue'));
      manager.fail('$root/obsolete.png');
      await tester.pump();
      await tester.pump();
      expect(errors, isEmpty);
      expect(await _centerPixel(tester, boundary), [255, 0, 0, 255]);
      manager.succeed('$root/blue.png', _bluePixels);
      await _pumpUntil(
        tester,
        find.byWidgetPredicate((w) => w is RawImage && w.image?.width == 2),
      );
      expect(await _centerPixel(tester, boundary), [0, 0, 255, 255]);

      await tester.pumpWidget(view('failed'));
      manager.fail('$root/failed.png');
      await _pumpUntil(tester, find.byKey(_failed.key!));
      expect(errors, ['failed']);
      await tester.pumpWidget(view('last'));
      await tester.pump();
      expect(errors, ['failed']);
      expect(find.byKey(_failed.key!), findsNothing);
      manager.fail('$root/last.png');
      await _pumpUntil(tester, find.byKey(_failed.key!));
      expect(errors, ['failed', 'last']);
    },
  );

  testWidgets(
    'a superseded pending signed URL cannot report its failure for the next token',
    (tester) async {
      final manager = _RequestedFiles();
      const root = 'https://images.example/coalesced.png?token=';
      final errors = <String>[];
      Widget view(String token) => _host(
        ImageView(
          url: '$root$token',
          cacheManager: manager,
          dimension: 16,
          placeholderWidget: _loading,
          errorWidget: _failed,
          onError: (_) => errors.add(token),
        ),
      );
      await tester.pumpWidget(view('one'));
      await tester.pumpWidget(view('two'));
      manager.fail('${root}one');
      for (var i = 0; i < 6; i++) {
        await tester.pump();
      }
      expect(manager.requests, ['${root}one', '${root}two']);
      expect(errors, isEmpty);
      manager.fail('${root}two');
      await _pumpUntil(tester, find.byKey(_failed.key!));
      expect(errors, ['two']);
    },
  );

  testWidgets(
    'a labeled SVG has a text direction while waiting or failed outside Directionality',
    (tester) async {
      final bundle = _PendingAssetBundle();
      await tester.pumpWidget(
        DefaultAssetBundle(
          bundle: bundle,
          child: const Center(
            child: ImageView(
              asset: 'isolated.svg',
              dimension: 24,
              semanticLabel: 'Logo outside the app',
              placeholderWidget: _loading,
              errorWidget: _failed,
            ),
          ),
        ),
      );
      expect(tester.takeException(), isNull);
      expect(find.bySemanticsLabel('Logo outside the app'), findsOneWidget);
      bundle.contents.completeError(StateError('missing'));
      await tester.pump();
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(find.byKey(_failed.key!), findsOneWidget);
      expect(find.bySemanticsLabel('Logo outside the app'), findsOneWidget);
    },
  );

  testWidgets(
    'custom network frames show progress immediately and keep pixels while replacing an image',
    (tester) async {
      final manager = _CacheManager();
      addTearDown(manager.responses.close);
      imageCaches.setUserId('load-one');
      addTearDown(() => imageCaches.setUserId(null));
      Widget image(String url) => _host(
        ImageView(
          url: url,
          cacheManager: manager,
          cacheBucket: ImageCacheBucket.avatar,
          memCacheWidth: 1,
          gaplessPlayback: true,
          placeholderWidget: _loading,
          frameBuilder: (_, child, _, _) => child,
          progressIndicatorBuilder: (_, _, progress) =>
              Text('progress ${progress.downloaded}'),
        ),
      );
      const first = 'https://images.example/first-custom.png';
      const second = 'https://images.example/second-custom.png';
      await tester.pumpWidget(image(first));
      expect(find.text('progress 0'), findsOneWidget);
      expect(find.byKey(_loading.key!), findsNothing);
      manager.completeImage(first);
      await _pumpUntil(tester, _decodedImage);
      await tester.pumpWidget(image(second));
      expect(_decodedImage, findsOneWidget);
      expect(find.text('progress 0'), findsNothing);
      manager.responses.add(DownloadProgress(second, 50, 12));
      await tester.pump();
      await tester.pump();
      expect(_decodedImage, findsOneWidget);
      expect(find.text('progress 12'), findsNothing);

      imageCaches.setUserId('load-two');
      await tester.pump();
      expect(_decodedImage, findsNothing);
      expect(find.text('progress 0'), findsOneWidget);
    },
  );

  testWidgets(
    'a gapless asset keeps its previous pixels while the new asset is pending',
    (tester) async {
      Widget view(String name, AssetBundle bundle) => _host(
        DefaultAssetBundle(
          bundle: bundle,
          child: ImageView(
            asset: name,
            gaplessPlayback: true,
            placeholderWidget: _loading,
            frameBuilder: (_, child, _, _) => child,
          ),
        ),
      );
      final first = _PendingAssetBundle();
      await tester.pumpWidget(view('old.png', first));
      first.contents.complete(ByteData.sublistView(base64Decode(_pixel)));
      await _pumpUntil(tester, _decodedImage);
      await tester.pumpWidget(view('replacement.png', _PendingAssetBundle()));
      expect(_decodedImage, findsOneWidget);
      expect(find.byKey(_loading.key!), findsNothing);
    },
  );

  testWidgets(
    'a shared network failure notifies each still-mounted image once',
    (tester) async {
      for (final useCustomFrames in [false, true]) {
        for (final removeFirst in [false, true]) {
          final manager = _CacheManager();
          addTearDown(manager.responses.close);
          final errors = <String>[];
          final url =
              'https://images.example/shared-$useCustomFrames-$removeFirst.png';
          Widget view(bool showFirst) => _host(
            Row(
              children: [
                for (final id in [if (showFirst) 'first', 'second'])
                  ImageView(
                    key: ValueKey(id),
                    url: url,
                    cacheManager: manager,
                    dimension: 24,
                    errorWidget: _failed,
                    placeholderWidget: _loading,
                    onError: (_) => errors.add(id),
                    frameBuilder: useCustomFrames
                        ? (_, child, _, _) => child
                        : null,
                  ),
              ],
            ),
          );
          await tester.pumpWidget(view(true));
          if (removeFirst) await tester.pumpWidget(view(false));
          manager.responses.addError(StateError('shared load failed'));
          await tester.pump();
          await tester.pump();
          expect(
            errors,
            unorderedEquals([if (!removeFirst) 'first', 'second']),
          );
          await tester.pumpWidget(view(!removeFirst));
          expect(errors.length, removeFirst ? 1 : 2);
        }
      }
    },
  );

  testWidgets(
    'a lower-priority URL change does not repeat an asset error callback',
    (tester) async {
      final bundle = _PendingAssetBundle();
      final failures = <Object>[];
      Widget view(String url) => _host(
        DefaultAssetBundle(
          bundle: bundle,
          child: ImageView(
            asset: 'missing-effective.svg',
            url: url,
            onError: failures.add,
            errorWidget: _failed,
          ),
        ),
      );
      await tester.pumpWidget(view('https://images.example/ignored-a'));
      bundle.contents.completeError(StateError('missing asset'));
      await tester.pump();
      await tester.pump();
      expect(failures, hasLength(1));
      await tester.pumpWidget(view('https://images.example/ignored-b'));
      expect(failures, hasLength(1));
    },
  );

  testWidgets('SVG exposes one image label during loading, error and success', (
    tester,
  ) async {
    for (final fail in [true, false]) {
      final bundle = _PendingAssetBundle();
      await tester.pumpWidget(
        _host(
          DefaultAssetBundle(
            bundle: bundle,
            child: ImageView(
              asset: 'labeled-$fail.svg',
              semanticLabel: 'Company logo',
              placeholderWidget: _loading,
              errorWidget: _failed,
            ),
          ),
        ),
      );
      expect(find.bySemanticsLabel('Company logo'), findsOneWidget);
      if (fail) {
        bundle.contents.completeError(StateError('missing'));
      } else {
        bundle.contents.complete(ByteData.sublistView(utf8.encode(_svg)));
      }
      await tester.pump();
      await tester.pump();
      expect(find.bySemanticsLabel('Company logo'), findsOneWidget);
      expect(
        fail ? find.byKey(_failed.key!) : find.byType(FittedBox),
        findsOneWidget,
      );
    }
  });

  testWidgets(
    'a mounted const private SVG follows registry user changes on its own',
    (tester) async {
      imageCaches.setUserId('const-one');
      addTearDown(() => imageCaches.setUserId(null));
      final users = <String?>[];
      await http.runWithClient(
        () async {
          const image = ImageView(
            url: 'https://images.example/const-avatar.svg',
            cacheBucket: ImageCacheBucket.avatar,
            dimension: 32,
            placeholderWidget: _loading,
          );
          await tester.pumpWidget(_host(image));
          await tester.pump();
          await tester.pump();
          expect(users, ['const-one']);
          imageCaches.setUserId('const-two');
          await tester.pump();
          await tester.pump();
          expect(users, ['const-one', 'const-two']);
        },
        () => MockClient((_) async {
          users.add(imageCaches.currentUserId);
          return http.Response(_svg, 200);
        }),
      );
    },
  );

  testWidgets('enabling reduced motion finishes an active image crossfade', (
    tester,
  ) async {
    final manager = _CacheManager();
    addTearDown(manager.responses.close);
    final view = ImageView(
      url: 'https://images.example/live-fade.png',
      cacheManager: manager,
      memCacheWidth: 1,
      fadeInDuration: const Duration(seconds: 2),
      fadeOutDuration: const Duration(seconds: 2),
      placeholderWidget: _loading,
    );
    await tester.pumpWidget(_host(view));
    manager.completeImage(view.url!);
    await _pumpUntil(tester, _decodedImage);
    await tester.pump(const Duration(milliseconds: 200));
    expect(
      tester
          .widgetList<FadeTransition>(find.byType(FadeTransition))
          .any((fade) => fade.opacity.value > 0 && fade.opacity.value < 1),
      isTrue,
    );
    await tester.pumpWidget(_host(view, reducedMotion: true));
    await tester.pump();
    expect(find.byKey(_loading.key!), findsNothing);
    expect(_decodedImage, findsOneWidget);
    expect(
      tester
          .widgetList<FadeTransition>(find.byType(FadeTransition))
          .every((fade) => fade.opacity.value == 1),
      isTrue,
    );
  });

  testWidgets(
    'the default indicator inherits the enclosing Material progress theme',
    (tester) async {
      const branded = Color(0xffed4404);
      final indicator = ImagePlaceholders.loadingIndicator(dimension: 60);
      for (final app in [
        sdk.MaterialApp(
          theme: sdk.ThemeData(
            progressIndicatorTheme: const sdk.ProgressIndicatorThemeData(
              color: branded,
            ),
          ),
          home: Center(child: indicator),
        ),
        material.MaterialApp(
          theme: material.ThemeData(
            progressIndicatorTheme: const material.ProgressIndicatorThemeData(
              color: branded,
            ),
          ),
          home: Center(child: indicator),
        ),
      ]) {
        await tester.pumpWidget(app);
        await tester.pump(const Duration(milliseconds: 200));
        final painted = find.descendant(
          of: find.byWidget(indicator),
          matching: find.byType(CustomPaint),
        );
        expect(
          painted,
          paints..something(
            (method, arguments) =>
                method == #drawArc &&
                (arguments.last as Paint).color.toARGB32() ==
                    branded.toARGB32(),
          ),
        );
      }
    },
  );

  testWidgets(
    'SVG failure callbacks fire once per failed source even when hidden',
    (tester) async {
      final reported = <Object>[];
      final bundle = _PendingAssetBundle();
      Widget view({required bool hidden}) => _host(
        DefaultAssetBundle(
          bundle: bundle,
          child: ImageView(
            asset: 'callback.svg',
            onError: reported.add,
            errorWidget: _failed,
            errorEnabled: !hidden,
            placeholderWidget: _loading,
          ),
        ),
      );
      await tester.pumpWidget(view(hidden: true));
      final failure = StateError('fixture unavailable');
      bundle.contents.completeError(failure);
      await tester.pump();
      await tester.pump();
      expect(reported, [failure]);
      expect(find.byKey(_loading.key!), findsNothing);
      expect(find.byKey(_failed.key!), findsNothing);

      await tester.pumpWidget(view(hidden: false));
      expect(reported, [failure]);
      expect(find.byKey(_failed.key!), findsOneWidget);
    },
  );

  testWidgets('a failed SVG request can be retried with the same URL', (
    tester,
  ) async {
    const url = 'https://images.example/retry.svg';
    var attempts = 0;
    await http.runWithClient(
      () async {
        const view = ImageView(
          url: url,
          placeholderWidget: _loading,
          errorWidget: _failed,
        );
        await tester.pumpWidget(_host(view));
        await tester.pump();
        await tester.pump();
        expect(find.byKey(_failed.key!), findsOneWidget);
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox());
        await tester.pumpWidget(_host(view));
        await tester.pump();
        await tester.pump();
        expect(find.byType(FittedBox), findsOneWidget);
        expect(attempts, 2);
      },
      () => MockClient((_) async {
        attempts++;
        return attempts == 1
            ? http.Response('Not found', 404)
            : http.Response(_svg, 200);
      }),
    );
  });

  testWidgets('a stale SVG failure cannot replace a newer successful image', (
    tester,
  ) async {
    final first = Completer<http.Response>();
    final callbacks = <Object>[];
    await http.runWithClient(
      () async {
        Widget view(String path) => _host(
          ImageView(
            url: 'https://images.example/$path.svg',
            placeholderWidget: _loading,
            errorWidget: _failed,
            onError: callbacks.add,
          ),
        );
        await tester.pumpWidget(view('old'));
        expect(find.byKey(_loading.key!), findsOneWidget);
        await tester.pumpWidget(view('new'));
        await tester.pump();
        await tester.pump();
        expect(find.byType(FittedBox), findsOneWidget);
        first.complete(http.Response('malformed SVG', 200));
        await tester.pump();
        await tester.pump();
        expect(find.byType(FittedBox), findsOneWidget);
        expect(find.byKey(_failed.key!), findsNothing);
        expect(callbacks, isEmpty);
        expect(tester.takeException(), isNull);
      },
      () => MockClient(
        (request) async => request.url.path == '/old.svg'
            ? first.future
            : http.Response(_svg, 200),
      ),
    );
  });

  testWidgets(
    'gapless private rasters retain images only within the current account',
    (tester) async {
      final manager = _CacheManager();
      addTearDown(manager.responses.close);
      imageCaches.setUserId('first');
      addTearDown(() => imageCaches.setUserId(null));
      const firstUrl = 'https://images.example/account-photo.png';
      const boundary = ValueKey('account-pixels');
      Widget view(String url) => _host(
        RepaintBoundary(
          key: boundary,
          child: ImageView(
            url: url,
            cacheBucket: ImageCacheBucket.avatar,
            cacheManager: manager,
            useOldImageOnUrlChange: true,
            fadeInDuration: Duration.zero,
            fadeOutDuration: Duration.zero,
            dimension: 20,
            fit: BoxFit.fill,
            memCacheWidth: 2,
            placeholderWidget: _loading,
          ),
        ),
      );
      await tester.pumpWidget(view(firstUrl));
      manager.completeImage(firstUrl, png: _redPixel);
      await _pumpUntil(tester, _decodedImage);
      expect(await _centerPixel(tester, boundary), [255, 0, 0, 255]);
      const nextUrl = 'https://images.example/new-account-photo.png';
      await tester.pumpWidget(view(nextUrl));
      expect(await _centerPixel(tester, boundary), [255, 0, 0, 255]);

      imageCaches.setUserId('second');
      await tester.pump();
      expect(_decodedImage, findsNothing);
      expect(find.byKey(_loading.key!), findsOneWidget);
      expect(await _centerPixel(tester, boundary), [0, 0, 0, 0]);
      manager.completeImage(nextUrl, png: _bluePixels);
      await _pumpUntil(tester, _decodedImage);
      expect(await _centerPixel(tester, boundary), [0, 0, 255, 255]);
    },
  );

  testWidgets(
    'private SVG loads and previous results stay with their account',
    (tester) async {
      final requests = <Completer<http.Response>>[];
      imageCaches.setUserId('first');
      addTearDown(() => imageCaches.setUserId(null));
      const url = 'https://images.example/private-avatar.svg';
      Widget view({String? cacheKey}) => _host(
        ImageView(
          url: url,
          cacheKey: cacheKey,
          cacheBucket: ImageCacheBucket.avatar,
          dimension: 32,
          placeholderWidget: _loading,
        ),
      );
      Finder vector(double side) => find.byWidgetPredicate(
        (widget) =>
            widget is SizedBox && widget.width == side && widget.height == side,
      );
      await http.runWithClient(
        () async {
          await tester.pumpWidget(view());
          expect(requests.length, 1);
          imageCaches.setUserId('second');
          await tester.pumpWidget(view());
          expect(requests.length, 2);
          requests[0].complete(
            http.Response(_svg.replaceAll('"8"', '"6"'), 200),
          );
          await tester.pump();
          expect(vector(6), findsNothing);
          expect(find.byKey(_loading.key!), findsOneWidget);
          requests[1].complete(http.Response(_svg, 200));
          await tester.pump();
          await tester.pump();
          expect(vector(8), findsOneWidget);

          imageCaches.setUserId('first');
          await tester.pumpWidget(view());
          await tester.pump();
          expect(vector(6), findsOneWidget);
          expect(requests.length, 2);

          await tester.pumpWidget(view(cacheKey: 'shared-photo'));
          expect(requests.length, 3);
          requests[2].complete(http.Response(_svg, 200));
          await tester.pump();
          await tester.pump();
          imageCaches.setUserId('second');
          await tester.pumpWidget(view(cacheKey: 'shared-photo'));
          expect(vector(8), findsOneWidget);
          expect(requests.length, 3);
        },
        () => MockClient((_) {
          final response = Completer<http.Response>();
          requests.add(response);
          return response.future;
        }),
      );
    },
  );

  testWidgets('a disabled error does not return to a loading placeholder', (
    tester,
  ) async {
    const url = 'https://images.example/hidden-error.png';
    final manager = _CacheManager();
    addTearDown(manager.responses.close);
    await tester.pumpWidget(
      _host(
        ImageView(
          url: url,
          cacheManager: manager,
          placeholderWidget: _loading,
          errorWidget: _failed,
          errorEnabled: false,
        ),
      ),
    );
    expect(find.byKey(_loading.key!), findsOneWidget);

    manager.responses.addError(StateError('unavailable'));
    await tester.pump();
    await tester.pump();
    expect(find.byKey(_loading.key!), findsNothing);
    expect(find.byKey(_failed.key!), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a progress builder receives bytes from the supplied manager', (
    tester,
  ) async {
    const url = 'https://images.example/progress.png';
    const headers = {'X-Image-Test': 'gallery'};
    final manager = _CacheManager();
    addTearDown(manager.responses.close);
    await tester.pumpWidget(
      _host(
        ImageView(
          url: url,
          cacheManager: manager,
          headers: headers,
          placeholderWidget: _loading,
          progressIndicatorBuilder: (context, url, progress) =>
              Text('${progress.downloaded}/${progress.totalSize}'),
        ),
      ),
    );
    expect(tester.takeException(), isNull);
    expect(manager.requestedUrl, url);
    expect(manager.requestHeaders, headers);
    manager.responses.add(DownloadProgress(url, 20, 10));
    await tester.pump();
    await tester.pump();
    expect(find.text('10/20'), findsOneWidget);
    expect(find.byKey(_loading.key!), findsNothing);
  });

  testWidgets('reduced motion freezes shimmer and skips network fades', (
    tester,
  ) async {
    final manager = _CacheManager();
    addTearDown(manager.responses.close);
    const fadeIn = Duration(milliseconds: 240);
    const fadeOut = Duration(milliseconds: 600);
    final view = ImageView(
      url: 'https://images.example/shimmer.png',
      cacheManager: manager,
      useShimmerEffect: true,
      shimmerConfig: const ShimmerConfig(period: Duration(seconds: 2)),
      fadeInDuration: fadeIn,
      fadeOutDuration: fadeOut,
      dimension: 48,
    );

    await tester.pumpWidget(_host(view));
    final shimmer = tester.state<ShimmerState>(find.byType(Shimmer));
    final network = find.byType(OctoImage);
    expect(shimmer.isAnimating, isTrue);
    expect(tester.widget<OctoImage>(network).fadeInDuration, fadeIn);
    expect(tester.widget<OctoImage>(network).fadeOutDuration, fadeOut);
    await tester.pump(const Duration(milliseconds: 80));
    expect(shimmer.value, greaterThan(0));
    expect(
      tester.widget<FadeTransition>(find.byType(FadeTransition)).opacity.value,
      allOf(greaterThan(0), lessThan(1)),
    );

    await tester.pumpWidget(_host(view, reducedMotion: true));
    final frozen = tester.state<ShimmerState>(find.byType(Shimmer));
    final value = frozen.value;
    expect(frozen.isAnimating, isFalse);
    await tester.pump(const Duration(seconds: 1));
    expect(frozen.value, value);
    final reduced = tester.widget<OctoImage>(network);
    expect(reduced.placeholderFadeInDuration, Duration.zero);
    expect(reduced.fadeInDuration, Duration.zero);
    expect(reduced.fadeOutDuration, Duration.zero);
    manager.completeImage(view.url!);
    await _pumpUntil(tester, _decodedImage);
    expect(find.byType(Shimmer), findsNothing);
    for (final fade in tester.widgetList<FadeTransition>(
      find.byType(FadeTransition),
    )) {
      expect(fade.opacity.value, 1);
    }
  });

  testWidgets('a mounted shimmer adopts the new period', (tester) async {
    Widget placeholder(Duration period) => _host(
      ImagePlaceholders.shimmerPlaceholder(
        dimension: 30,
        shimmerConfig: ShimmerConfig(period: period),
      ),
    );
    await tester.pumpWidget(placeholder(const Duration(seconds: 4)));
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pumpWidget(placeholder(const Duration(seconds: 1)));
    await tester.pump();
    final shimmer = tester.state<ShimmerState>(find.byType(Shimmer));
    final before = shimmer.value;
    await tester.pump(const Duration(milliseconds: 200));
    expect(shimmer.value - before, closeTo(0.2, 0.03));
  });

  testWidgets(
    'network frame builders receive decoded and synchronous cached frames',
    (tester) async {
      const url = 'https://images.example/frames.png';
      final manager = _CacheManager();
      addTearDown(manager.responses.close);
      final frames = <(int?, bool)>[];
      Widget view(Key key) => _host(
        ImageView(
          key: key,
          url: url,
          cacheManager: manager,
          memCacheWidth: 1,
          placeholderWidget: _loading,
          frameBuilder: (context, child, frame, synchronous) {
            frames.add((frame, synchronous));
            return child;
          },
        ),
      );
      await tester.pumpWidget(view(const Key('first')));
      expect(frames, contains((null, false)));
      expect(find.byKey(_loading.key!), findsOneWidget);
      manager.completeImage(url);
      await _pumpUntil(tester, _decodedImage);
      expect(frames.last, (0, false));
      expect(find.byKey(_loading.key!), findsNothing);

      frames.clear();
      await tester.pumpWidget(view(const Key('cached')));
      expect(frames, [(0, true)]);
    },
  );

  testWidgets(
    'raster asset loading uses the configured placeholder and error',
    (tester) async {
      final bundle = _PendingAssetBundle();
      await tester.pumpWidget(
        _host(
          DefaultAssetBundle(
            bundle: bundle,
            child: const ImageView(
              asset: 'pending.png',
              placeholderWidget: _loading,
              errorWidget: _failed,
            ),
          ),
        ),
      );
      expect(find.byKey(_loading.key!), findsOneWidget);
      bundle.contents.completeError(StateError('missing image'));
      await tester.pump();
      await tester.pump();
      expect(find.byKey(_failed.key!), findsOneWidget);
      expect(find.byKey(_loading.key!), findsNothing);
    },
  );

  testWidgets('a frame builder can return its child while an asset is loading', (
    tester,
  ) async {
    final frames = <(int?, bool)>[];
    final bundle = _PendingAssetBundle();
    await tester.pumpWidget(
      _host(
        DefaultAssetBundle(
          bundle: bundle,
          child: ImageView(
            asset: 'wrapped.png',
            placeholderWidget: _loading,
            frameBuilder: (context, child, frame, synchronous) {
              frames.add((frame, synchronous));
              // Bound an accidental self-reference so a regression has a useful failure.
              return frames.length > 3 ? const SizedBox() : child;
            },
          ),
        ),
      ),
    );
    expect(frames, [(null, false)]);
    expect(find.byKey(_loading.key!), findsOneWidget);
  });

  testWidgets('SVG asset errors replace the configured loading widget', (
    tester,
  ) async {
    final bundle = _PendingAssetBundle();
    await tester.pumpWidget(
      _host(
        DefaultAssetBundle(
          bundle: bundle,
          child: const ImageView(
            asset: 'missing.svg',
            placeholderWidget: _loading,
            errorWidget: _failed,
          ),
        ),
      ),
    );
    expect(find.byKey(_loading.key!), findsOneWidget);
    bundle.contents.completeError(StateError('missing SVG'));
    await tester.pump();
    await tester.pump();
    expect(find.byKey(_failed.key!), findsOneWidget);
    expect(find.byKey(_loading.key!), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'a signed SVG URL selects the vector renderer and retains headers',
    (tester) async {
      const url = 'https://images.example/icon.SVG?signature=abc#shape';
      const headers = {'X-Image-Test': 'vector'};
      final manager = _CacheManager();
      addTearDown(manager.responses.close);
      http.Request? received;
      await http.runWithClient(
        () async {
          await tester.pumpWidget(
            _host(
              ImageView(
                url: url,
                cacheManager: manager,
                headers: headers,
                dimension: 32,
                placeHolderEnabled: false,
              ),
            ),
          );
          await tester.pump();
          await tester.pump();
          expect(find.byType(SvgPicture), findsOneWidget);
          expect(received?.url.toString(), url);
          expect(received?.headers['X-Image-Test'], 'vector');
          expect(find.byType(FittedBox), findsOneWidget);
        },
        () => MockClient((request) async {
          received = request;
          return http.Response(_svg, 200);
        }),
      );
    },
  );

  if (!kIsWeb) {
    testWidgets('a native raster file paints its decoded frame', (
      tester,
    ) async {
      final directory = Directory.systemTemp.createTempSync('aio-image-view-');
      addTearDown(() => directory.deleteSync(recursive: true));
      final file = File('${directory.path}/pixel.png')
        ..writeAsBytesSync(base64Decode(_pixel));
      await tester.pumpWidget(
        _host(
          ImageView(
            path: file.path,
            dimension: 32,
            placeholderWidget: _loading,
          ),
        ),
      );
      await _pumpUntil(tester, _decodedImage);
      expect(tester.widget<RawImage>(find.byType(RawImage)).image!.width, 1);
      expect(find.byKey(_loading.key!), findsNothing);
    });

    testWidgets('a native file path renders SVG content', (tester) async {
      final directory = Directory.systemTemp.createTempSync('aio-image-view-');
      addTearDown(() => directory.deleteSync(recursive: true));
      final file = File('${directory.path}/icon.svg')..writeAsStringSync(_svg);
      await tester.pumpWidget(
        _host(
          ImageView(
            path: file.path,
            dimension: 32,
            placeholderWidget: _loading,
            errorWidget: _failed,
          ),
        ),
      );
      await _pumpUntil(tester, find.byType(FittedBox));
      expect(find.byType(SvgPicture), findsOneWidget);
      expect(find.byType(FittedBox), findsOneWidget);
      expect(find.byKey(_failed.key!), findsNothing);
    });
  } else {
    testWidgets(
      'corrupt managed browser bytes reach the default and custom frame error paths',
      (tester) async {
        for (final customFrame in [false, true]) {
          final url = 'https://images.example/corrupt-$customFrame.png';
          final manager = _CacheManager();
          final errors = <Object>[];
          await tester.pumpWidget(
            _host(
              ImageView(
                url: url,
                cacheManager: manager,
                placeholderWidget: _loading,
                errorWidget: _failed,
                onError: errors.add,
                frameBuilder: customFrame ? (_, child, _, _) => child : null,
              ),
            ),
          );
          final file = MemoryFileSystem().file('/invalid.png')
            ..writeAsStringSync('not PNG bytes');
          manager.responses.add(
            FileInfo(file, FileSource.Online, DateTime(2040), url),
          );
          unawaited(manager.responses.close());
          await _pumpUntil(tester, find.byKey(_failed.key!));
          expect(errors, hasLength(1));
          expect(tester.takeException(), isNull);
        }
      },
    );
    testWidgets(
      'browser avatars use HTTP only when the request is user scoped',
      (tester) async {
        imageCaches.setUserId('viewer');
        addTearDown(() => imageCaches.setUserId(null));
        for (final isPrivate in [true, false]) {
          final url = 'https://images.example/avatar-$isPrivate.png';
          final cacheKey = imageCaches.buildCacheKey(url, isPrivate: isPrivate);
          // Preload only the expected route's distinct memory key to keep this
          // selector test independent of the external network.
          final ImageProvider<Object> provider = isPrivate
              ? ManagedWebImageProvider(
                  url,
                  cacheManager: imageCaches.getManager(ImageCacheBucket.avatar),
                  cacheKey: cacheKey,
                  memCacheWidth: 1,
                )
              : ResizeImage(
                  CachedNetworkImageProvider(url, cacheKey: cacheKey),
                  width: 1,
                );
          final key = await provider.obtainKey(ImageConfiguration.empty);
          tester.binding.imageCache.putIfAbsent(
            key,
            () => OneFrameImageStreamCompleter(Completer<ImageInfo>().future),
          );
          await tester.pumpWidget(
            _host(
              ImageView(
                url: url,
                cacheBucket: ImageCacheBucket.avatar,
                isPrivateImage: isPrivate ? null : false,
                memCacheWidth: 1,
                placeholderWidget: _loading,
              ),
            ),
          );
          final image = tester.widget<Image>(find.byType(Image));
          expect(image.image, provider);
          if (isPrivate) {
            expect(image.image, isA<ManagedWebImageProvider>());
          } else {
            expect(
              (image.image as ResizeImage).imageProvider,
              isA<CachedNetworkImageProvider>(),
            );
          }
        }
      },
    );

    testWidgets('a browser file path displays the configured error', (
      tester,
    ) async {
      await tester.pumpWidget(
        _host(const ImageView(path: '/device/image.png', errorWidget: _failed)),
      );
      expect(find.byKey(_failed.key!), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }
}
