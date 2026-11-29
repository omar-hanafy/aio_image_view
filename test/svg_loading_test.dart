import 'dart:async';
import 'dart:convert';
import 'dart:ui' as ui;

import 'package:aio_image_view/aio_image_view.dart';
import 'package:flutter/rendering.dart' show RenderRepaintBoundary;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

String _svg(int size, {String fill = 'red'}) =>
    '<svg xmlns="http://www.w3.org/2000/svg" width="$size" height="$size">'
    '<rect width="$size" height="$size" fill="$fill"/></svg>';

Finder _picture(int size) => find.byWidgetPredicate(
  (widget) =>
      widget is SizedBox && widget.width == size && widget.height == size,
);

Widget _host(Widget image, {AssetBundle? bundle}) => Directionality(
  textDirection: TextDirection.ltr,
  child: Center(
    child: bundle == null
        ? image
        : DefaultAssetBundle(bundle: bundle, child: image),
  ),
);

class _Bundle extends CachingAssetBundle {
  _Bundle(this.read);

  final Future<String> Function(String name) read;
  final requests = <String>[];

  @override
  Future<ByteData> load(String key) async {
    requests.add(key);
    return ByteData.sublistView(utf8.encode(await read(key)));
  }
}

({List<Object> errors, List<Object> zoneErrors}) _startExternalPrewarm(
  SvgAssetLoader loader,
) {
  final errors = <Object>[];
  final zoneErrors = <Object>[];
  runZonedGuarded(() {
    unawaited(
      loader
          .loadBytes(null)
          .then<void>(
            (_) {},
            onError: (Object error, StackTrace _) => errors.add(error),
          ),
    );
  }, (error, _) => zoneErrors.add(error));
  return (errors: errors, zoneErrors: zoneErrors);
}

void main() {
  setUp(svg.cache.clear);
  tearDown(svg.cache.clear);

  testWidgets('a failed SVG preserves the other entry in a one-entry cache', (
    tester,
  ) async {
    final size = svg.cache.maximumSize;
    svg.cache.maximumSize = 1;
    addTearDown(() => svg.cache.maximumSize = size);
    final failure = StateError('asset unavailable');
    final bundle = _Bundle((name) async {
      if (name == 'good.svg') return _svg(17);
      throw failure;
    });
    final errors = <Object>[];
    Widget image(String asset) => _host(
      ImageView(
        asset: asset,
        dimension: 64,
        placeHolderEnabled: false,
        errorWidget: const SizedBox.shrink(),
        onError: errors.add,
      ),
      bundle: bundle,
    );

    await tester.pumpWidget(image('good.svg'));
    await tester.pumpAndSettle();
    expect(_picture(17), findsOneWidget);
    await tester.pumpWidget(image('bad.svg'));
    await tester.pumpAndSettle();
    await tester.pumpWidget(image('bad.svg'));
    expect(errors, [same(failure)]);
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(image('good.svg'));
    await tester.pumpAndSettle();
    expect(_picture(17), findsOneWidget);
    expect(bundle.requests, ['good.svg', 'bad.svg']);
  });

  testWidgets(
    'an upstream asset prewarm and eviction also apply to ImageView',
    (tester) async {
      const package = 'icons';
      const asset = 'logo.svg';
      var side = 19;
      final bundle = _Bundle((_) async => _svg(side));
      final loader = SvgAssetLoader(
        asset,
        packageName: package,
        assetBundle: bundle,
      );
      await loader.loadBytes(null);
      Widget image() => _host(
        const ImageView(asset: asset, package: package, dimension: 64),
        bundle: bundle,
      );

      await tester.pumpWidget(image());
      await tester.pumpAndSettle();
      expect(_picture(19), findsOneWidget);
      expect(bundle.requests, ['packages/icons/logo.svg']);

      await tester.pumpWidget(const SizedBox());
      expect(svg.cache.evict(loader.cacheKey(null)), isTrue);
      side = 23;
      await tester.pumpWidget(image());
      await tester.pumpAndSettle();
      expect(_picture(23), findsOneWidget);
      expect(bundle.requests, [
        'packages/icons/logo.svg',
        'packages/icons/logo.svg',
      ]);
    },
  );

  testWidgets('ImageView retries an asset after an external prewarm fails', (
    tester,
  ) async {
    const asset = 'recover.svg';
    final prewarmError = StateError('external prewarm');
    StateError? failure = prewarmError;
    var side = 37;
    final bundle = _Bundle((_) async {
      if (failure case final error?) throw error;
      return _svg(side);
    });
    final prewarm = _startExternalPrewarm(
      SvgAssetLoader(asset, assetBundle: bundle),
    );
    await tester.pump();
    expect(prewarm.errors, [same(prewarmError)]);
    // flutter_svg 2.3.0 also reports its own failed prewarm to its error zone.
    expect(prewarm.zoneErrors, anyOf(isEmpty, [same(prewarmError)]));
    final initialReports = List.of(prewarm.zoneErrors);

    final imageErrors = <Object>[];
    Future<void> remount() async {
      await tester.pumpWidget(const SizedBox());
      await tester.pumpWidget(
        _host(
          ImageView(
            asset: asset,
            dimension: 64,
            placeHolderEnabled: false,
            errorWidget: const SizedBox.shrink(),
            onError: imageErrors.add,
          ),
          bundle: bundle,
        ),
      );
      await tester.pumpAndSettle();
    }

    final first = StateError('first image read');
    final second = StateError('second image read');
    failure = first;
    await remount();
    expect(imageErrors, [same(first)]);
    failure = second;
    await remount();
    expect(imageErrors, [same(first), same(second)]);
    failure = null;
    await remount();
    expect(_picture(37), findsOneWidget);
    await remount();
    expect(_picture(37), findsOneWidget);
    expect(bundle.requests, hasLength(4));

    svg.cache.clear();
    side = 41;
    await remount();
    expect(_picture(41), findsOneWidget);
    expect(bundle.requests, hasLength(5));
    expect(prewarm.zoneErrors, initialReports);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'an external prewarm during an ImageView read preserves its result',
    (tester) async {
      const asset = 'concurrent.svg';
      final reading = Completer<String>();
      final externalFailure = StateError('external read failed');
      var reads = 0;
      final bundle = _Bundle(
        (_) => ++reads == 1 ? reading.future : Future.error(externalFailure),
      );
      final view = _host(
        const ImageView(asset: asset, dimension: 64, placeHolderEnabled: false),
        bundle: bundle,
      );
      await tester.pumpWidget(view);
      expect(reads, 1);
      final prewarm = _startExternalPrewarm(
        SvgAssetLoader(asset, assetBundle: bundle),
      );
      await tester.pump();
      // A modern prewarm joins the existing read, while 2.3.0 starts its own.
      expect(prewarm.errors, reads == 1 ? isEmpty : [same(externalFailure)]);
      final initialReports = List.of(prewarm.zoneErrors);
      final totalReads = reads;
      reading.complete(_svg(43));
      await tester.pumpAndSettle();
      expect(_picture(43), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      await tester.pumpWidget(view);
      await tester.pumpAndSettle();
      expect(_picture(43), findsOneWidget);
      expect(reads, totalReads);
      expect(prewarm.zoneErrors, initialReports);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('a public signed SVG shares the exact upstream network key', (
    tester,
  ) async {
    const url = 'https://assets.example/icon.svg?signature=one';
    const refreshed = 'https://assets.example/icon.svg?signature=two';
    const loader = SvgNetworkLoader(url);
    final requests = <String>[];
    await http.runWithClient(
      () async {
        await loader.loadBytes(null);
        Widget image(String url) => _host(ImageView(url: url, dimension: 64));
        await tester.pumpWidget(image(url));
        await tester.pumpAndSettle();
        expect(requests, [url]);
        expect(_picture(1), findsOneWidget);

        await tester.pumpWidget(image(refreshed));
        await tester.pumpAndSettle();
        expect(_picture(2), findsOneWidget);
        expect(svg.cache.evict(loader.cacheKey(null)), isTrue);
        await tester.pumpWidget(image(url));
        await tester.pumpAndSettle();
        expect(_picture(3), findsOneWidget);
        expect(requests, [url, refreshed, url]);
      },
      () => MockClient((request) async {
        requests.add(request.url.toString());
        return http.Response(_svg(requests.length), 200);
      }),
    );
  });

  testWidgets('network SVG cache identity snapshots request header values', (
    tester,
  ) async {
    const url = 'https://assets.example/avatar.svg';
    final headers = {'Authorization': 'first', 'Accept': 'image/svg+xml'};
    final tokens = <String?>[];
    Widget image(Map<String, String> requestHeaders) =>
        _host(ImageView(url: url, headers: requestHeaders, dimension: 64));

    await http.runWithClient(
      () async {
        final upstream = SvgNetworkLoader(url, headers: Map.of(headers));
        if (upstream.cacheKey(null) ==
            SvgNetworkLoader(url, headers: headers).cacheKey(null)) {
          await upstream.loadBytes(null);
        }
        await tester.pumpWidget(image(headers));
        await tester.pumpAndSettle();
        expect(tokens, ['first']);
        expect(_picture(1), findsOneWidget);
        headers['Authorization'] = 'second';
        await tester.pumpWidget(image(headers));
        await tester.pumpAndSettle();
        expect(_picture(2), findsOneWidget);
        await tester.pumpWidget(
          image({'Accept': 'image/svg+xml', 'Authorization': 'first'}),
        );
        await tester.pumpAndSettle();
        expect(_picture(1), findsOneWidget);
        expect(tokens, ['first', 'second']);
      },
      () => MockClient((request) async {
        tokens.add(request.headers['Authorization']);
        return http.Response(_svg(tokens.length), 200);
      }),
    );
  });

  for (final clearAll in [false, true]) {
    final operation = clearAll ? 'clear' : 'evict';
    testWidgets('a pending SVG honors flutter_svg cache $operation', (
      tester,
    ) async {
      // flutter_svg 2.3.0 only supports invalidating completed loads. Later
      // versions also detach pending loads. Compare against the installed cache.
      final reference = Cache();
      final pending = Future.value(ByteData(0));
      final first = reference.putIfAbsent(0, () => pending);
      if (clearAll) {
        reference.clear();
      } else {
        reference.evict(0);
      }
      final second = reference.putIfAbsent(0, () => Future.value(ByteData(0)));
      final invalidatesPending = !identical(first, second);
      await Future.wait([first, second]);

      final url = 'https://assets.example/pending-$operation.svg';
      final loader = SvgNetworkLoader(url);
      final requests = <Completer<http.Response>>[];
      const canvas = Key('SVG canvas');
      final view = _host(
        RepaintBoundary(
          key: canvas,
          child: ImageView(url: url, dimension: 64, placeHolderEnabled: false),
        ),
      );
      await http.runWithClient(
        () async {
          await tester.pumpWidget(view);
          expect(requests, hasLength(1));
          await tester.pumpWidget(const SizedBox());
          if (clearAll) {
            svg.cache.clear();
          } else {
            expect(svg.cache.evict(loader.cacheKey(null)), invalidatesPending);
          }
          await tester.pumpWidget(view);
          expect(requests, hasLength(invalidatesPending ? 2 : 1));
          requests.last.complete(http.Response(_svg(29, fill: 'blue'), 200));
          await tester.pumpAndSettle();
          expect(_picture(29), findsOneWidget);
          if (invalidatesPending) {
            requests.first.complete(http.Response(_svg(31), 200));
            await tester.pumpAndSettle();
          }
          await tester.pumpWidget(const SizedBox());
          await tester.pumpWidget(view);
          await tester.pumpAndSettle();
          expect(_picture(29), findsOneWidget);
          expect(requests, hasLength(invalidatesPending ? 2 : 1));
          final boundary = tester.renderObject<RenderRepaintBoundary>(
            find.byKey(canvas),
          );
          final centerRgba = await tester.runAsync(() async {
            final raster = await boundary.toImage();
            try {
              final pixels = await raster.toByteData(
                format: ui.ImageByteFormat.rawRgba,
              );
              final center =
                  (raster.height ~/ 2 * raster.width + raster.width ~/ 2) * 4;
              return pixels!.getUint32(center);
            } finally {
              raster.dispose();
            }
          });
          expect(centerRgba, 0x0000ffff); // Solid blue.
        },
        () => MockClient((_) {
          final response = Completer<http.Response>();
          requests.add(response);
          return response.future;
        }),
      );
    });
  }
}
