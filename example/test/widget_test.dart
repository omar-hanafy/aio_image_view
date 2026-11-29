import 'dart:async';

import 'package:aio_image_view/aio_image_view.dart';
import 'package:aio_image_view_example/main.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

// Hold the disk-backed raster requests at their loading placeholders.
class _PendingCachePaths extends PathProviderPlatform {
  final _path = Completer<String>();

  @override
  Future<String> getApplicationSupportPath() => _path.future;

  @override
  Future<String> getTemporaryPath() => _path.future;
}

void main() {
  final originalPaths = PathProviderPlatform.instance;
  setUpAll(() => PathProviderPlatform.instance = _PendingCachePaths());
  tearDownAll(() => PathProviderPlatform.instance = originalPaths);
  tearDown(() => imageCaches.setUserId(null));

  testWidgets('gallery shows the raster placeholder and SVG error', (
    tester,
  ) async {
    await http.runWithClient(() async {
      await tester.pumpWidget(const MyApp());
      await tester.pump(const Duration(milliseconds: 350));
      expect(find.text('AIO Image View Demo'), findsOneWidget);
      final networkImage = find.byWidgetPredicate(
        (w) => w is ImageView && w.placeholderWidget != null,
      );
      expect(
        find.descendant(
          of: networkImage,
          matching: find.byType(CircularProgressIndicator),
        ),
        findsOneWidget,
      );
      expect(find.text('SVG unavailable'), findsOneWidget);
    }, () => MockClient((_) async => http.Response('Missing', 404)));
  });

  testWidgets('logout hides the avatar while clearing and can retry', (
    tester,
  ) async {
    final attempts = <Completer<void>>[];
    await http.runWithClient(() async {
      await tester.pumpWidget(
        MaterialApp(
          home: MyHomePage(
            title: 'AIO Image View Demo',
            clearUserCaches: () {
              final attempt = Completer<void>();
              attempts.add(attempt);
              return attempt.future;
            },
          ),
        ),
      );
      final avatar = find.byWidgetPredicate(
        (w) =>
            w is ImageView &&
            w.cacheBucket == ImageCacheBucket.avatar &&
            w.isPrivateImage,
      );
      final logout = find.byTooltip('Logout');
      expect(avatar, findsOneWidget);
      expect(imageCaches.currentUserId, 'user_123');

      await tester.tap(logout);
      await tester.tap(logout);
      await tester.pump();
      expect(attempts, hasLength(1));
      expect(avatar, findsNothing);
      expect(find.text('Clearing cached image files…'), findsOneWidget);
      expect(
        find.textContaining('Avatar and content cache files cleared.'),
        findsNothing,
      );
      expect(find.byTooltip('Login'), findsNothing);

      attempts.single.completeError(StateError('storage unavailable'));
      await tester.pump();
      expect(find.textContaining('Tap Logout to retry'), findsOneWidget);
      expect(imageCaches.currentUserId, 'user_123');
      await tester.tap(logout);
      await tester.pump();
      expect(attempts, hasLength(2));
      attempts.last.complete();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump();
      expect(imageCaches.currentUserId, isNull);
      expect(
        find.textContaining('Avatar and content cache files cleared.'),
        findsOneWidget,
      );
      expect(avatar, findsNothing);

      await tester.tap(find.byTooltip('Login'));
      await tester.pump();
      expect(imageCaches.currentUserId, 'user_123');
      expect(avatar, findsOneWidget);
    }, () => MockClient((_) async => http.Response('Missing', 404)));
  });
}
