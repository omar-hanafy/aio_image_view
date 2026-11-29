import 'package:file/file.dart' as f;
import 'package:file/local.dart';
import 'package:flutter_cache_manager/flutter_cache_manager.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

/// A native bucket file system rooted in Application Support.
class PersistentIOFileSystem implements FileSystem {
  /// Stores files under the Application Support directory named by [cacheKey].
  PersistentIOFileSystem(String cacheKey) : _fileDir = _directoryFor(cacheKey);

  final Future<f.Directory> _fileDir;

  static Future<f.Directory> _directoryFor(String key) async {
    final support = await getApplicationSupportDirectory();
    final directory = const LocalFileSystem().directory(
      p.join(support.path, key),
    );
    return directory.create(recursive: true);
  }

  @override
  Future<f.File> createFile(String name) async {
    final directory = await _fileDir;
    await directory.create(recursive: true);
    return directory.childFile(name);
  }
}
