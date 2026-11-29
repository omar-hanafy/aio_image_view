@TestOn('vm')
library;

import 'dart:io';

import 'package:aio_image_view/aio_image_view.dart';
import 'package:aio_image_view/src/caching/cache_directory_cleanup.dart';
import 'package:aio_image_view/src/caching/persistent_file_system.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

class _TestPaths extends PathProviderPlatform {
  _TestPaths(this.root);
  final Directory root;

  late Directory support = Directory(p.join(root.path, 'support'));
  late Directory temp = Directory(p.join(root.path, 'temp'));

  @override
  Future<String> getApplicationSupportPath() async => support.path;

  @override
  Future<String> getTemporaryPath() async => temp.path;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _TestPaths paths;
  setUp(() async {
    final root = await Directory.systemTemp.createTemp('aio_image_');
    paths = _TestPaths(root);
    final previous = PathProviderPlatform.instance;
    PathProviderPlatform.instance = paths;
    addTearDown(() async {
      PathProviderPlatform.instance = previous;
      await root.delete(recursive: true);
    });
  });

  test('recreates a missing bucket inside Application Support', () async {
    final fs = PersistentIOFileSystem('img-avatar-v1');
    final file = await fs.createFile('avatar.bin');
    expect(
      file.path,
      p.join(paths.support.path, 'img-avatar-v1', 'avatar.bin'),
    );
    await file.writeAsBytes([1, 2]);
    await file.parent.delete(recursive: true);

    final replacement = await fs.createFile('avatar.bin');
    expect(replacement.path, file.path);
    await replacement.writeAsBytes([3]);
    expect(await replacement.readAsBytes(), [3]);
  });

  test(
    'startup removes only older versions of known cache directories',
    () async {
      final old = Directory(p.join(paths.support.path, 'img-avatar-v0'));
      final oldTemp = Directory(p.join(paths.temp.path, 'img-content-v0'));
      final keep = [
        Directory(p.join(paths.support.path, 'img-avatar-v1')),
        Directory(p.join(paths.support.path, 'img-avatar-v2')),
        Directory(p.join(paths.support.path, 'img-avatar-videos')),
        Directory(p.join(paths.support.path, 'img-avatar-v0-backup')),
        Directory(p.join(paths.support.path, 'unrelated-v0')),
      ];
      for (final dir in [old, oldTemp, ...keep]) {
        await dir.create(recursive: true);
      }

      imageCaches.initialize();
      final hasAppTemp =
          Platform.isAndroid || Platform.isIOS || Platform.isMacOS;
      await Future.doWhile(() async {
        if (!old.existsSync() && (!hasAppTemp || !oldTemp.existsSync())) {
          return false;
        }
        await Future<void>.delayed(const Duration(milliseconds: 10));
        return true;
      }).timeout(const Duration(seconds: 10));

      expect(oldTemp.existsSync(), !hasAppTemp);
      for (final dir in keep) {
        expect(
          dir.statSync().type,
          FileSystemEntityType.directory,
          reason: dir.path,
        );
      }
    },
  );

  for (final os in ['linux', 'windows']) {
    test(
      '$os prunes application support and leaves the shared temp root alone',
      () async {
        final oldSupport = Directory(
          p.join(paths.support.path, 'img-avatar-v0'),
        );
        final otherApp = Directory(p.join(paths.temp.path, 'img-content-v0'));
        await oldSupport.create(recursive: true);
        await otherApp.create(recursive: true);

        await pruneOldCacheDirectories(os);

        expect(oldSupport.existsSync(), isFalse);
        expect(otherApp.existsSync(), isTrue);
      },
    );
  }

  test(
    'macOS skips bare Foundation roots without a bundle directory',
    () async {
      paths.support = Directory(
        p.join(paths.root.path, 'Library', 'Application Support'),
      );
      paths.temp = Directory(p.join(paths.root.path, 'Library', 'Caches'));
      for (final root in [paths.support, paths.temp]) {
        await Directory(
          p.join(root.path, 'img-avatar-v0'),
        ).create(recursive: true);
      }
      await pruneOldCacheDirectories('macos');
      for (final root in [paths.support, paths.temp]) {
        expect(
          Directory(p.join(root.path, 'img-avatar-v0')).existsSync(),
          isTrue,
        );
      }
    },
  );
}
