import 'dart:async';
import 'dart:convert';
import 'dart:io' as io;
import 'dart:typed_data';

import 'package:file/file.dart' as f;
import 'package:flutter_cache_manager/flutter_cache_manager.dart';

/// Orders bucket clears with downloads, resized variants, and explicit writes.
///
/// Independent keys run concurrently. Explicit writes and forced refreshes
/// wait for prior work on their key. A clear drains earlier operations in the
/// bucket before later ones can begin.
class CacheWriteBarrier implements CacheManager, ImageCacheManager {
  /// Wraps a bucket manager that also provides [ImageCacheManager] resizing.
  CacheWriteBarrier(this._manager)
    : _images = _manager as ImageCacheManager,
      _files = _manager.config.fileSystem as _BucketFiles;

  // The delegate's nested calls (for example getImageFile → putFile) belong
  // to the original request and must finish even when a clear is waiting.
  final CacheManager _manager;
  final ImageCacheManager _images;
  final _BucketFiles _files;
  final _active = <Future<void>>{};
  final _keys = <String, _KeyAccess>{};
  Future<void>? _clearing;

  @override
  Config get config => _files.config;

  @override
  get store => _manager.store;

  @override
  get webHelper => _manager.webHelper;

  Future<T> _run<T>(
    Future<T> Function() operation, {
    List<String> keys = const [],
    bool exclusive = false,
    String? variant,
  }) async {
    final done = Completer<void>();
    _active.add(done.future);
    final claims = [...keys, ?variant];
    final waitFor = <Future<void>>{?_clearing};
    for (final key in claims) {
      final slot = _keys.putIfAbsent(key, _KeyAccess.new);
      if (slot.writer case final writer?) waitFor.add(writer);
      if (exclusive || key == variant) {
        waitFor.addAll(slot.readers);
        slot.writer = done.future;
      } else {
        slot.readers.add(done.future);
      }
    }
    final scope = _CacheOperation(_files);
    try {
      if (waitFor.isNotEmpty) await Future.wait(waitFor);
      return await runZoned(operation, zoneValues: {_operation: scope});
    } finally {
      await scope.settle();
      for (final key in claims) {
        final slot = _keys[key]!;
        if (identical(slot.writer, done.future)) slot.writer = null;
        slot.readers.remove(done.future);
        if (slot.writer == null && slot.readers.isEmpty) _keys.remove(key);
      }
      _active.remove(done.future);
      done.complete();
    }
  }

  @override
  Future<void> emptyCache() => _exclusive(() async {
    await _files._removeUnpublished();
    await _manager.emptyCache();
    _manager.store.emptyMemoryCache();
  });

  Future<void> _exclusive(Future<void> Function() action) async {
    final ready = Future.wait<void>([?_clearing, ..._active]);
    final done = Completer<void>();
    _clearing = done.future;
    try {
      await ready;
      await _files.repository.settle();
      await action();
    } finally {
      if (identical(_clearing, done.future)) _clearing = null;
      done.complete();
    }
  }

  Stream<T> _stream<T>(
    Stream<T> Function() source, {
    bool startOnListen = false,
    required List<String> keys,
    String? variant,
  }) => _drainStream(
    source,
    (work) => _run(work, keys: keys, variant: variant),
    startOnListen: startOnListen,
  );

  @override
  Future<f.File> getSingleFile(
    String url, {
    String? key,
    Map<String, String>? headers,
  }) => _run(
    () => _manager.getSingleFile(url, key: key, headers: headers),
    keys: [key ?? url],
  );

  @override
  @Deprecated('Prefer to use the new getFileStream method')
  Stream<FileInfo> getFile(
    String url, {
    String? key,
    Map<String, String>? headers,
  }) => _stream(
    () => _manager.getFile(url, key: key, headers: headers),
    keys: [key ?? url],
  );

  @override
  Stream<FileResponse> getFileStream(
    String url, {
    String? key,
    Map<String, String>? headers,
    bool withProgress = false,
  }) => _stream(
    () => _manager.getFileStream(
      url,
      key: key,
      headers: headers,
      withProgress: withProgress,
    ),
    keys: [key ?? url],
  );

  @override
  Stream<FileResponse> getImageFile(
    String url, {
    String? key,
    Map<String, String>? headers,
    bool withProgress = false,
    int? maxHeight,
    int? maxWidth,
  }) => _stream(
    () => _images.getImageFile(
      url,
      key: key,
      headers: headers,
      withProgress: withProgress,
      maxHeight: maxHeight,
      maxWidth: maxWidth,
    ),
    startOnListen: true,
    keys: [key ?? url],
    variant: maxWidth == null && maxHeight == null
        ? null
        : 'resized${maxWidth == null ? '' : '_w$maxWidth'}'
              '${maxHeight == null ? '' : '_h$maxHeight'}_${key ?? url}',
  );

  @override
  Future<FileInfo> downloadFile(
    String url, {
    String? key,
    Map<String, String>? authHeaders,
    bool force = false,
  }) => _run(
    () => _manager.downloadFile(
      url,
      key: key,
      authHeaders: authHeaders,
      force: force,
    ),
    keys: [key ?? url],
    exclusive: force,
  );

  @override
  Future<f.File> putFile(
    String url,
    Uint8List fileBytes, {
    String? key,
    String? eTag,
    Duration maxAge = const Duration(days: 30),
    String fileExtension = 'file',
  }) => _run(
    () => _manager.putFile(
      url,
      fileBytes,
      key: key,
      eTag: eTag,
      maxAge: maxAge,
      fileExtension: fileExtension,
    ),
    keys: [key ?? url],
    exclusive: true,
  );

  @override
  Future<f.File> putFileStream(
    String url,
    Stream<List<int>> source, {
    String? key,
    String? eTag,
    Duration maxAge = const Duration(days: 30),
    String fileExtension = 'file',
  }) => _run(
    () => _manager.putFileStream(
      url,
      source,
      key: key,
      eTag: eTag,
      maxAge: maxAge,
      fileExtension: fileExtension,
    ),
    keys: [key ?? url],
    exclusive: true,
  );

  @override
  Future<FileInfo?> getFileFromCache(
    String key, {
    bool ignoreMemCache = false,
  }) => _run(
    () => _manager.getFileFromCache(key, ignoreMemCache: ignoreMemCache),
    keys: [key],
  );

  @override
  Future<FileInfo?> getFileFromMemory(String key) =>
      _run(() => _manager.getFileFromMemory(key));

  @override
  Future<void> removeFile(String key) =>
      _run(() => _manager.removeFile(key), keys: [key], exclusive: true);

  /// Removes the entry for [key] when its current file matches [matches].
  Future<void> removeFileIf(String key, bool Function(FileInfo) matches) =>
      _run(
        () async {
          final current = await _manager.getFileFromCache(key);
          if (current != null && matches(current)) {
            await _manager.removeFile(key);
          }
        },
        keys: [key],
        exclusive: true,
      );

  @override
  Future<void> dispose() => _exclusive(() async {
    await _files._removeUnpublished();
    await _manager.dispose();
  });
}

class _KeyAccess {
  Future<void>? writer;
  final readers = <Future<void>>{};
}

final _operation = Object();

class _CacheOperation {
  _CacheOperation(this.files);

  final _BucketFiles files;
  final _producers = <Future<void>>{};

  Future<void> track(Future<void> Function() work) async {
    final done = Completer<void>();
    _producers.add(done.future);
    try {
      await work();
    } finally {
      _producers.remove(done.future);
      done.complete();
    }
  }

  Future<void> settle() async {
    while (_producers.isNotEmpty) {
      await Future.wait(_producers);
    }
  }
}

Stream<T> _drainStream<T>(
  Stream<T> Function() source,
  Future<void> Function(Future<void> Function()) track, {
  bool startOnListen = false,
}) {
  final output = StreamController<T>();
  void start() {
    unawaited(
      track(() async {
        try {
          await source().handleError(output.addError).forEach(output.add);
        } on Object catch (error, stack) {
          output.addError(error, stack);
        } finally {
          // Consumers may cancel, pause, or never listen. The producer still ends.
          unawaited(output.close());
        }
      }),
    );
  }

  if (startOnListen) {
    output.onListen = start;
  } else {
    start();
  }
  return output.stream;
}

/// Retains the original producer when resizing stops consuming stale bytes.
mixin TrackedCacheStreams on CacheManager {
  @override
  Stream<FileResponse> getFileStream(
    String url, {
    String? key,
    Map<String, String>? headers,
    bool withProgress = false,
  }) {
    Stream<FileResponse> source() => super.getFileStream(
      url,
      key: key,
      headers: headers,
      withProgress: withProgress,
    );
    final scope = Zone.current[_operation];
    return scope is _CacheOperation
        ? _drainStream(source, scope.track)
        : source();
  }

  @override
  Future<FileInfo> downloadFile(
    String url, {
    String? key,
    Map<String, String>? authHeaders,
    bool force = false,
  }) async {
    FileInfo? result;
    await for (final event in webHelper.downloadFile(
      url,
      key: key ?? url,
      authHeaders: authHeaders,
      ignoreMemCache: force,
    )) {
      if (event is FileInfo) result = event;
    }
    return result ??
        (throw StateError('The download completed without a file.'));
  }
}

/// Instruments a bucket's actual writes and metadata commits for clearing.
///
/// A failed byte stream can leave a partial file without a cache-info row.
/// Tracking the exact writes lets a clear remove those files even in a shared
/// native temporary directory.
Config trackCacheWrites(Config config) {
  final files = _BucketFiles(config);
  return Config(
    config.cacheKey,
    fileService: config.fileService,
    fileSystem: files,
    repo: files.repository,
    stalePeriod: config.stalePeriod,
    maxNrOfCacheObjects: config.maxNrOfCacheObjects,
  );
}

class _BucketFiles implements FileSystem {
  _BucketFiles(this.config);

  final Config config;
  late final repository = _BucketRepository(config.repo, this);
  final _unpublished = <String, _FileWrite>{};

  @override
  Future<f.File> createFile(String name) async {
    final file = await config.fileSystem.createFile(name);
    if (!_ownsOperation) return file;
    return _BucketFile(file, this, name, file.path);
  }

  _FileWrite begin(String name, f.File file) {
    final write = _FileWrite(file);
    _unpublished[name] = write;
    return write;
  }

  bool get _ownsOperation {
    final scope = Zone.current[_operation];
    return scope is _CacheOperation && identical(scope.files, this);
  }

  Future<void> finish(
    String name,
    _FileWrite? write, {
    required bool commit,
  }) async {
    if (write == null || !identical(write, _unpublished[name])) return;
    if (commit) {
      await write.commit();
    } else {
      await write.rollback();
    }
    if (identical(write, _unpublished[name])) _unpublished.remove(name);
  }

  Future<void> _removeUnpublished() async {
    for (final entry in _unpublished.entries.toList()) {
      await finish(entry.key, entry.value, commit: false);
    }
  }
}

class _BucketFile extends f.ForwardingFileSystemEntity<f.File, io.File>
    with f.ForwardingFile {
  _BucketFile(this.delegate, this._owner, this._name, this._ownedPath);

  @override
  final f.File delegate;
  final _BucketFiles _owner;
  final String _name;
  final String _ownedPath;

  @override
  f.FileSystem get fileSystem => delegate.fileSystem;

  @override
  _BucketFile wrap(io.File file) =>
      _BucketFile(fileSystem.file(file.path), _owner, _name, _ownedPath);

  @override
  f.File wrapFile(io.File file) => fileSystem.file(file.path);

  @override
  f.Directory wrapDirectory(io.Directory dir) => fileSystem.directory(dir.path);

  @override
  f.Link wrapLink(io.Link link) => fileSystem.link(link.path);

  @override
  io.IOSink openWrite({
    io.FileMode mode = io.FileMode.write,
    Encoding encoding = utf8,
  }) {
    if (!_tracked(mode)) {
      return delegate.openWrite(mode: mode, encoding: encoding);
    }
    final write = _owner.begin(_name, delegate);
    return _WriteSink(
      write.output.openWrite(mode: mode, encoding: encoding),
      write.install,
      () => _owner.finish(_name, write, commit: false),
    );
  }

  @override
  Future<f.File> writeAsBytes(
    List<int> bytes, {
    io.FileMode mode = io.FileMode.write,
    bool flush = false,
  }) async {
    if (!_tracked(mode)) {
      return delegate.writeAsBytes(bytes, mode: mode, flush: flush);
    }
    final write = _owner.begin(_name, delegate);
    try {
      await write.output.writeAsBytes(bytes, mode: mode, flush: flush);
      write.install();
      return this;
    } on Object {
      await _owner.finish(_name, write, commit: false);
      rethrow;
    }
  }

  bool _tracked(io.FileMode mode) =>
      mode == io.FileMode.write && path == _ownedPath && _owner._ownsOperation;
}

// New files can be rolled back directly. Stage an overwrite beside its
// destination so an interrupted input or failed metadata commit preserves the
// previously indexed bytes. Both renames stay on the same file system.
class _FileWrite {
  _FileWrite(this.target)
    : scratch = target.existsSync()
          ? target.parent.createTempSync('.aio-write-')
          : null;

  final f.File target;
  final f.Directory? scratch;
  f.File get output => scratch?.childFile('new') ?? target;
  bool _installed = false;
  bool _committed = false;

  void install() {
    final dir = scratch;
    if (dir == null) return;
    final backup = dir.childFile('old');
    target.renameSync(backup.path);
    try {
      output.renameSync(target.path);
      _installed = true;
    } on Object {
      backup.renameSync(target.path);
      rethrow;
    }
  }

  Future<void> commit() async {
    _committed = true;
    await _discardScratch();
  }

  Future<void> _discardScratch() async {
    final dir = scratch;
    if (dir != null && dir.existsSync()) await dir.delete(recursive: true);
  }

  Future<void> rollback() async {
    if (_committed) return _discardScratch();
    final dir = scratch;
    if (dir == null) {
      if (target.existsSync()) await target.delete();
    } else {
      if (_installed) {
        dir.childFile('old').renameSync(target.path);
        _installed = false;
      }
      await _discardScratch();
    }
  }
}

class _WriteSink implements io.IOSink {
  _WriteSink(this._sink, this._install, this._rollback);

  final io.IOSink _sink;
  final void Function() _install;
  final Future<void> Function() _rollback;

  @override
  Future<void> addStream(Stream<List<int>> stream) async {
    try {
      await _sink.addStream(stream);
    } on Object {
      try {
        await _sink.close();
      } on Object {
        // Native streams can close their file handle on the original error.
      }
      await _rollback();
      rethrow;
    }
  }

  @override
  Future<void> close() async {
    try {
      await _sink.close();
      _install();
    } on Object {
      await _rollback();
      rethrow;
    }
  }

  @override
  Encoding get encoding => _sink.encoding;
  @override
  set encoding(Encoding value) => _sink.encoding = value;
  @override
  void add(List<int> data) => _sink.add(data);
  @override
  void addError(Object error, [StackTrace? stackTrace]) =>
      _sink.addError(error, stackTrace);
  @override
  void write(Object? object) => _sink.write(object);
  @override
  void writeAll(Iterable<Object?> objects, [String separator = '']) =>
      _sink.writeAll(objects, separator);
  @override
  void writeCharCode(int charCode) => _sink.writeCharCode(charCode);
  @override
  void writeln([Object? object = '']) => _sink.writeln(object);
  @override
  Future<void> flush() async {
    await _sink.flush();
  }

  @override
  Future<void> get done async {
    await _sink.done;
  }
}

/// Refreshes the access time only while [hit] still identifies the committed file.
Future<void> touchCommittedMemoryFile(
  Config config,
  String key,
  FileInfo hit,
) => (config.repo as _BucketRepository).touch(key, hit);

class _BucketRepository implements CacheInfoRepository {
  _BucketRepository(this._repo, this._files);

  final CacheInfoRepository _repo;
  final _BucketFiles _files;
  final _writing = <String, Completer<void>>{};
  final _reads = Expando<bool>();

  Future<T> _mutate<T>(String key, Future<T> Function() change) async {
    final earlier = _writing[key];
    final done = Completer<void>();
    _writing[key] = done;
    try {
      if (earlier != null) await earlier.future;
      return await change();
    } finally {
      if (identical(_writing[key], done)) _writing.remove(key);
      done.complete();
    }
  }

  Future<void> settle() async {
    while (_writing.isNotEmpty) {
      await Future.wait(_writing.values.map((pending) => pending.future));
    }
  }

  Future<void> touch(String key, FileInfo hit) async {
    // The concurrent commit already updates the timestamp. A provisional
    // memory entry may still be waiting for its first metadata row.
    if (_writing.containsKey(key)) return;
    await _mutate(key, () async {
      final current = await _repo.get(key);
      if (current == null) return;
      final file = await _files.config.fileSystem.createFile(
        current.relativePath,
      );
      if (file.path == hit.file.path && file.existsSync()) {
        await _repo.updateOrInsert(current);
      }
    });
  }

  @override
  Future<Object?> updateOrInsert(CacheObject object) =>
      _mutate(object.key, () async {
        // CacheStore sends the same object returned by get() to refresh access
        // time. Content writes send a copy. A detached touch must never restore
        // a displaced row, path, or old expiry metadata.
        if (_reads[object] ?? false) {
          final current = await _repo.get(object.key);
          if (current == null ||
              current.id != object.id ||
              current.relativePath != object.relativePath) {
            return 0;
          }
          return _repo.updateOrInsert(current);
        }
        final write = _files._unpublished[object.relativePath];
        final Object? result;
        try {
          result = await _repo.updateOrInsert(object);
        } on Object {
          await _files.finish(object.relativePath, write, commit: false);
          rethrow;
        }
        final stored =
            (result is CacheObject && result.id != null) ||
            (result is int && result > 0);
        await _files.finish(object.relativePath, write, commit: stored);
        if (!stored) throw StateError('Cache metadata was not committed.');
        return result;
      });

  @override
  Future<CacheObject?> get(String key) async {
    final object = await _repo.get(key);
    if (object != null) _reads[object] = true;
    return object;
  }

  @override
  Future<List<CacheObject>> getAllObjects() => _repo.getAllObjects();

  @override
  Future<List<CacheObject>> getObjectsOverCapacity(int capacity) =>
      _repo.getObjectsOverCapacity(capacity);

  @override
  Future<List<CacheObject>> getOldObjects(Duration maxAge) =>
      _repo.getOldObjects(maxAge);

  @override
  Future<CacheObject> insert(
    CacheObject object, {
    bool setTouchedToNow = true,
  }) => _repo.insert(object, setTouchedToNow: setTouchedToNow);

  @override
  Future<int> update(CacheObject object, {bool setTouchedToNow = true}) =>
      _repo.update(object, setTouchedToNow: setTouchedToNow);

  @override
  Future<int> delete(int id) => _repo.delete(id);

  @override
  Future<int> deleteAll(Iterable<int> ids) => _repo.deleteAll(ids);

  @override
  Future<void> deleteDataFile() => _repo.deleteDataFile();

  @override
  Future<bool> open() => _repo.open();

  @override
  Future<bool> close() => _repo.close();

  @override
  Future<bool> exists() => _repo.exists();
}
