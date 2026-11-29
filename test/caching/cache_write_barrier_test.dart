@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io' as io;
import 'dart:typed_data';

import 'package:aio_image_view/src/caching/cache_write_barrier.dart';
import 'package:file/file.dart' as f;
import 'package:file/local.dart';
import 'package:flutter_cache_manager/flutter_cache_manager.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

const _url = 'https://images.example/private.png';
const _oldKey = 'u:previous|$_url';
final _png = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAQAAAAECAIAAAAmkwkpAAAAEElEQVR4nGP4z8AARwzE'
  'cQCukw/x0F8jngAAAABJRU5ErkJggg==',
);

class _Files implements FileSystem {
  _Files(this.directory);

  final f.Directory directory;

  @override
  Future<f.File> createFile(String name) async => directory.childFile(name);
}

class _Manager extends CacheManager
    with ImageCacheManager, TrackedCacheStreams {
  _Manager(super.config);

  Future<void> Function(String)? afterLookup;

  @override
  Future<FileInfo?> getFileFromCache(
    String key, {
    bool ignoreMemCache = false,
  }) async {
    final result = await super.getFileFromCache(
      key,
      ignoreMemCache: ignoreMemCache,
    );
    await afterLookup?.call(key);
    return result;
  }
}

class _Repository extends JsonCacheInfoRepository {
  _Repository(super.file) : super.withFile();

  String? holdKey;
  final writeStarted = Completer<void>();
  final allowWrite = Completer<void>();
  final written = Completer<void>();
  final events = <String>[];
  bool failNextClear = false;
  bool failNextRead = false;
  bool failWrite = false;
  bool zeroRows = false;

  @override
  Future<CacheObject?> get(String key) {
    if (failNextRead) {
      failNextRead = false;
      throw StateError('Cannot read metadata');
    }
    return super.get(key);
  }

  @override
  Future<Object?> updateOrInsert(CacheObject object) async {
    if (zeroRows) return 0;
    if (object.key == holdKey && !writeStarted.isCompleted) {
      writeStarted.complete();
      await allowWrite.future;
      if (failWrite) throw StateError('Could not commit metadata');
    }
    final result = await super.updateOrInsert(object);
    events.add('write ${object.key}');
    if (object.key == holdKey && !written.isCompleted) written.complete();
    return result;
  }

  @override
  Future<List<CacheObject>> getAllObjects() {
    events.add('clear');
    if (failNextClear) {
      failNextClear = false;
      throw StateError('Cannot enumerate files');
    }
    return super.getAllObjects();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late f.Directory files;
  late _Repository repo;
  late Completer<void> requested;
  late Completer<http.Response> response;
  Stream<List<int>>? streamedBody;
  late _Manager raw;
  late CacheWriteBarrier manager;
  Future<http.StreamedResponse> Function(http.BaseRequest)? serve;
  late Future<void> Function() closeManager;

  setUp(() async {
    final root = await io.Directory.systemTemp.createTemp('aio_barrier_');
    files = await const LocalFileSystem()
        .directory(root.path)
        .childDirectory('files')
        .create();
    repo = _Repository(io.File('${root.path}/metadata.json'));
    requested = Completer<void>();
    response = Completer<http.Response>();
    streamedBody = null;
    serve = null;
    final client = MockClient.streaming((request, _) async {
      if (!requested.isCompleted) requested.complete();
      if (serve case final handler?) return handler(request);
      final body = streamedBody;
      if (body != null) {
        return http.StreamedResponse(
          body,
          200,
          headers: {'content-type': 'image/png'},
        );
      }
      final reply = await response.future;
      return http.StreamedResponse(
        Stream.value(reply.bodyBytes),
        reply.statusCode,
        headers: reply.headers,
      );
    });
    raw = _Manager(
      trackCacheWrites(
        Config(
          'test',
          repo: repo,
          fileSystem: _Files(files),
          fileService: HttpFileService(httpClient: client),
        ),
      ),
    );
    manager = CacheWriteBarrier(raw);
    var closed = false;
    closeManager = () async {
      if (!closed) {
        closed = true;
        await manager.dispose();
      }
    };
    addTearDown(() async {
      client.close();
      await closeManager();
      await root.delete(recursive: true);
    });
  });

  void respond([int status = 200]) => response.complete(
    http.Response.bytes(_png, status, headers: {'content-type': 'image/png'}),
  );

  Future<void> expectRemoved(String key) async {
    expect(await repo.get(key), isNull, reason: key);
    expect(await manager.getFileFromMemory(key), isNull, reason: key);
    expect(await manager.getFileFromCache(key), isNull, reason: key);
  }

  for (final cancel in [true, false]) {
    test('clear drains the download after its listener '
        '${cancel ? 'cancels' : 'pauses'}', () async {
      final subscription = manager
          .getFileStream(_url, key: _oldKey)
          .listen((_) {});
      await requested.future;
      if (cancel) {
        await subscription.cancel();
      } else {
        subscription.pause();
      }
      final clear = manager.emptyCache();
      await Future<void>.delayed(Duration.zero);
      respond();

      await clear;
      if (!cancel) await subscription.cancel();
      expect(repo.events, containsAllInOrder(['write $_oldKey', 'clear']));
      await expectRemoved(_oldKey);
      expect(files.listSync(), isEmpty);
    });
  }

  for (final operation in [
    'putFile',
    'putFileStream',
    'getSingleFile',
    'downloadFile',
    'getImageFile',
  ]) {
    test('$operation waits for metadata before clearing the file', () async {
      final key = operation == 'getImageFile' ? 'resized_w1_$_oldKey' : _oldKey;
      repo.holdKey = key;
      respond();
      final Future<Object?> pending = switch (operation) {
        'putFile' => manager.putFile(_url, _png, key: _oldKey),
        'putFileStream' => manager.putFileStream(
          _url,
          Stream.value(_png),
          key: _oldKey,
        ),
        'getSingleFile' => manager.getSingleFile(_url, key: _oldKey),
        'downloadFile' => manager.downloadFile(_url, key: _oldKey),
        _ => manager.getImageFile(_url, key: _oldKey, maxWidth: 1).toList(),
      };
      await repo.writeStarted.future;
      final clear = manager.emptyCache();
      await Future<void>.delayed(Duration.zero);
      repo.allowWrite.complete();

      await Future.wait<Object?>([pending, clear, repo.written.future]);
      expect(repo.events, containsAllInOrder(['write $key', 'clear']));
      await expectRemoved(key);
      await expectRemoved(_oldKey);
      expect(files.listSync(), isEmpty);
    });
  }

  test('a write between two clears is swept by the second clear', () async {
    final first = manager.downloadFile(_url, key: _oldKey);
    await requested.future;
    final firstClear = manager.emptyCache();
    final middle = manager.putFile(
      _url,
      Uint8List.fromList([2]),
      key: 'middle',
    );
    final secondClear = manager.emptyCache();
    final last = manager.putFile(_url, Uint8List.fromList([3]), key: 'last');
    await Future<void>.delayed(Duration.zero);
    respond();

    await Future.wait<Object?>([first, firstClear, middle, secondClear, last]);
    expect(repo.events, [
      'write $_oldKey',
      'clear',
      'write middle',
      'clear',
      'write last',
    ]);
    await expectRemoved(_oldKey);
    await expectRemoved('middle');
    final survivor = (await manager.getFileFromCache('last'))!.file;
    expect(await survivor.readAsBytes(), [3]);
    expect(files.listSync().map((file) => file.path), [survivor.path]);
  });

  test(
    'a download error releases the clear and the key can be retried',
    () async {
      final failure = expectLater(
        manager.getFileStream(_url, key: _oldKey),
        emitsInOrder([emitsError(isA<HttpExceptionWithStatus>()), emitsDone]),
      );
      await requested.future;
      final clear = manager.emptyCache();
      respond(503);
      await Future.wait([failure, clear]);
      await expectRemoved(_oldKey);

      response = Completer<http.Response>();
      respond();
      final file = await manager.getSingleFile(_url, key: _oldKey);
      expect(await file.readAsBytes(), _png);
    },
  );

  test('a corrupt resized image releases the clear', () async {
    final resize = manager
        .getImageFile(_url, key: _oldKey, maxWidth: 1)
        // Supported managers can report a decode error or return the original.
        .handleError((Object _) {})
        .drain<void>();
    await requested.future;
    final clear = manager.emptyCache();
    response.complete(
      http.Response.bytes([0, 1], 200, headers: {'content-type': 'image/png'}),
    );
    await Future.wait([resize, clear]);
    await expectRemoved(_oldKey);
    expect(files.listSync(), isEmpty);
  });

  test('a failed metadata read releases the clear', () async {
    repo.failNextRead = true;
    respond();
    final download = manager.getSingleFile(_url, key: _oldKey);
    final clear = manager.emptyCache();
    await Future.wait<Object?>([download, clear]);
    await expectRemoved(_oldKey);
    expect(files.listSync(), isEmpty);
  });

  test(
    'a memory hit before a failed commit cannot hide unindexed bytes',
    () async {
      repo.holdKey = _oldKey;
      repo.failWrite = true;
      final failure = expectLater(
        manager.putFile(_url, _png, key: _oldKey),
        throwsStateError,
      );
      await repo.writeStarted.future;
      final provisional = await manager.getFileFromMemory(_oldKey);
      expect(await provisional!.file.readAsBytes(), _png);
      final clear = manager.emptyCache();
      repo.allowWrite.complete();
      await Future.wait([failure, clear]);
      await expectRemoved(_oldKey);
      expect(files.listSync(), isEmpty);
    },
  );

  test(
    'a body error during a stale refresh is cleared with the old image',
    () async {
      await manager.putFile(
        _url,
        _png,
        key: _oldKey,
        maxAge: const Duration(days: -1),
      );
      final source = StreamController<List<int>>();
      final writing = Completer<void>();
      source.onListen = writing.complete;
      streamedBody = source.stream;
      final observed = manager.getFileStream(_url, key: _oldKey).toList();
      await writing.future;
      final clear = manager.emptyCache();
      source.add(_png);
      source.addError(StateError('The connection closed during refresh'));
      await source.close();
      // The upstream stream can serve the stale file and suppress the body error.
      expect((await observed).whereType<FileInfo>(), hasLength(1));
      await clear;
      await expectRemoved(_oldKey);
      expect(files.listSync(), isEmpty);
    },
  );

  test(
    'a failed overwrite cannot remove the same key written after clear',
    () async {
      final before = await manager.putFile(_url, _png, key: _oldKey);
      final source = StreamController<List<int>>();
      final writing = Completer<void>();
      source.onListen = writing.complete;
      final failure = expectLater(
        manager.putFileStream(_url, source.stream, key: _oldKey),
        throwsStateError,
      );
      await writing.future;
      final clear = manager.emptyCache();
      final replacement = manager.putFile(
        _url,
        Uint8List.fromList([3]),
        key: _oldKey,
      );
      source.add([2]);
      source.addError(StateError('The connection closed'));
      await source.close();
      await Future.wait([failure, clear]);
      expect(await (await replacement).readAsBytes(), [3]);
      expect(before.existsSync(), isFalse);
      final cached = await manager.getFileFromCache(_oldKey);
      expect(await cached!.file.readAsBytes(), [3]);
    },
  );

  test(
    'a failed stream leaves no private bytes in a shared directory',
    () async {
      final unrelated = await files.childFile('another-app').writeAsBytes([7]);
      final previous = await manager.putFile(_url, _png, key: 'good');
      final source = StreamController<List<int>>();
      final writing = Completer<void>();
      source.onListen = writing.complete;
      final failed = expectLater(
        manager.putFileStream(_url, source.stream, key: _oldKey),
        throwsStateError,
      );
      await writing.future;
      final clear = manager.emptyCache();
      source.add(_png);
      expect(await previous.readAsBytes(), _png);
      source.addError(StateError('The connection closed'));
      await source.close();
      await Future.wait([failed, clear]);

      await expectRemoved(_oldKey);
      expect(files.listSync().map((file) => file.path), [unrelated.path]);
      expect(await unrelated.readAsBytes(), [7]);
    },
  );

  test('a failed clear propagates and releases later operations', () async {
    repo.failNextClear = true;
    final failed = expectLater(manager.emptyCache(), throwsStateError);
    final put = manager.putFile(_url, _png, key: _oldKey);
    await failed;
    expect(await (await put).readAsBytes(), _png);

    await manager.emptyCache();
    await expectRemoved(_oldKey);
    expect(files.listSync(), isEmpty);
  });

  test('a completed read cannot restore a metadata row after clear', () async {
    await manager.putFile(_url, _png, key: _oldKey);
    repo.holdKey = _oldKey;
    final hit = await manager.getFileFromCache(_oldKey, ignoreMemCache: true);
    expect(await hit!.file.readAsBytes(), _png);
    await repo.writeStarted.future;
    final clear = manager.emptyCache();
    await Future<void>.delayed(Duration.zero);
    repo.allowWrite.complete();
    await Future.wait([clear, repo.written.future]);
    expect(repo.events.last, 'clear');
    await expectRemoved(_oldKey);
  });

  test('two first puts for one key retain only its current file', () async {
    final body = StreamController<List<int>>();
    final started = Completer<void>();
    body.onListen = started.complete;
    final first = manager.putFileStream(_url, body.stream, key: _oldKey);
    await started.future;
    final second = manager.putFileStream(_url, Stream.value([2]), key: _oldKey);
    // A different key can finish while this input is still held.
    final other = await manager.putFile(_url, _png, key: 'other');
    body.add([1]);
    await body.close();
    final results = await Future.wait([first, second]);
    expect(results[0].path, results[1].path);
    expect(await results.last.readAsBytes(), [2]);
    expect(await other.readAsBytes(), _png);
    expect(files.listSync(), hasLength(2));
    await manager.emptyCache();
    expect(files.listSync(), isEmpty);
  });

  test('two forced requests for one queued key both finish', () async {
    manager.config.fileService.concurrentFetches = 1;
    final arrivals = List.generate(3, (_) => Completer<String>());
    final replies = List.generate(3, (_) => Completer<http.StreamedResponse>());
    var requests = 0;
    serve = (request) {
      final index = requests++;
      arrivals[index].complete(request.url.path);
      return replies[index].future;
    };
    void release(int i) => replies[i].complete(
      http.StreamedResponse(
        Stream.value([i]),
        200,
        headers: {'content-type': 'image/png'},
      ),
    );
    final blocker = manager.downloadFile('https://images.example/block');
    expect(await arrivals[0].future, '/block');
    final first = manager.downloadFile(_url, key: _oldKey, force: true);
    final second = manager.downloadFile(_url, key: _oldKey, force: true);
    final clear = manager.emptyCache();
    release(0);
    expect(await arrivals[1].future, '/private.png');
    release(1);
    expect(await arrivals[2].future, '/private.png');
    release(2);
    await Future.wait<Object?>([blocker, first, second, clear]);
    await expectRemoved(_oldKey);
    expect(files.listSync(), isEmpty);
  });

  test('a stale corrupt resize drains its detached HTTP refresh', () async {
    await manager.putFile(
      _url,
      Uint8List.fromList([0]),
      key: _oldKey,
      fileExtension: 'png',
      maxAge: const Duration(days: -1),
    );
    repo.holdKey = _oldKey;
    final stale = Completer<void>();
    final sub = manager
        .getImageFile(_url, key: _oldKey, maxWidth: 1)
        .listen(
          (event) {
            if (event is FileInfo && !stale.isCompleted) stale.complete();
          },
          onError: (Object _) {
            if (!stale.isCompleted) stale.complete();
          },
        );
    await Future.wait([requested.future, stale.future]);
    await sub.cancel();
    final clear = manager.emptyCache();
    await Future<void>.delayed(Duration.zero);
    respond();
    await repo.writeStarted.future;
    repo.allowWrite.complete();
    await Future.wait([clear, repo.written.future]);
    await expectRemoved(_oldKey);
    await expectRemoved('resized_w1_$_oldKey');
    expect(repo.events.last, 'clear');
    expect(files.listSync(), isEmpty);
  });

  test('a detached read touch skips a row removed since its lookup', () async {
    await manager.putFile(_url, _png, key: _oldKey);
    final trackedRepo = raw.config.repo;
    final observed = (await trackedRepo.get(_oldKey))!;
    await manager.removeFile(_oldKey);
    expect(await trackedRepo.updateOrInsert(observed), 0);
    await expectRemoved(_oldKey);
  });

  for (final overwrite in [false, true]) {
    test(
      'zero-row content commit fails and rolls back (overwrite: $overwrite)',
      () async {
        final old = overwrite
            ? await manager.putFile(_url, _png, key: _oldKey)
            : null;
        final previous = await manager.getFileFromMemory(_oldKey);
        final stored = await repo.get(_oldKey);
        repo.zeroRows = true;
        await expectLater(
          manager.putFile(_url, Uint8List.fromList([23]), key: _oldKey),
          throwsStateError,
        );
        if (old == null) {
          await expectRemoved(_oldKey);
          expect(files.listSync(), isEmpty);
        } else {
          final memory = await manager.getFileFromMemory(_oldKey);
          expect(memory!.validTill, previous!.validTill);
          expect(await memory.file.readAsBytes(), _png);
          expect((await repo.get(_oldKey))!.validTill, stored!.validTill);
          expect(files.listSync().map((file) => file.path), [old.path]);
        }
      },
    );
  }

  test(
    'a conditional removal cannot delete a replacement queued during its lookup',
    () async {
      await manager.putFile(_url, _png, key: _oldKey);
      final expected = (await manager.getFileFromCache(_oldKey))!;
      final read = Completer<void>();
      final release = Completer<void>();
      raw.afterLookup = (key) async {
        if (key == _oldKey) {
          read.complete();
          await release.future;
        }
      };
      final remove = manager.removeFileIf(
        _oldKey,
        (current) =>
            current.file.path == expected.file.path &&
            current.originalUrl == expected.originalUrl &&
            current.validTill == expected.validTill,
      );
      await read.future;
      final replacement = manager.putFile(
        _url,
        Uint8List.fromList([23]),
        key: _oldKey,
      );
      final other = await manager.putFile(
        _url,
        _png,
        key: 'resized_w2_$_oldKey',
      );
      raw.afterLookup = null;
      release.complete();
      await Future.wait<Object?>([remove, replacement]);
      expect(await other.readAsBytes(), _png);
      final stored = await manager.getFileFromCache(_oldKey);
      expect(stored, isNotNull);
      expect(await stored!.file.readAsBytes(), [23]);
    },
  );

  test(
    'an interrupted overwrite preserves previously committed bytes',
    () async {
      final old = await manager.putFile(_url, _png, key: _oldKey);
      final source = StreamController<List<int>>();
      final failure = expectLater(
        manager.putFileStream(_url, source.stream, key: _oldKey),
        throwsStateError,
      );
      source.add([23]);
      source.addError(StateError('Connection interrupted'));
      await source.close();
      await failure;
      expect(await old.readAsBytes(), _png);
      expect(files.listSync().map((f) => f.path), [old.path]);
    },
  );

  test(
    'a failed replacement metadata commit restores the indexed file',
    () async {
      final old = await manager.putFile(_url, _png, key: _oldKey);
      repo.holdKey = _oldKey;
      repo.failWrite = true;
      final failure = expectLater(
        manager.putFile(_url, Uint8List.fromList([23]), key: _oldKey),
        throwsStateError,
      );
      await repo.writeStarted.future;
      repo.allowWrite.complete();
      await failure;
      expect(await old.readAsBytes(), _png);
      expect(
        await (await manager.getFileFromCache(_oldKey))!.file.readAsBytes(),
        _png,
      );
      expect(files.listSync().map((f) => f.path), [old.path]);
    },
  );

  test(
    'a failed new write is rolled back before a fresh manager clears',
    () async {
      final foreign = await files.childFile('another-app').writeAsBytes([7]);
      final good = await manager.putFile(_url, _png, key: 'good');
      final source = StreamController<List<int>>();
      final failure = expectLater(
        manager.putFileStream(_url, source.stream, key: _oldKey),
        throwsStateError,
      );
      source.add([23]);
      source.addError(StateError('Connection interrupted'));
      await source.close();
      await failure;
      expect(
        files.listSync().map((f) => f.path),
        unorderedEquals([foreign.path, good.path]),
      );
      await closeManager();
      final reopened = CacheWriteBarrier(
        _Manager(
          trackCacheWrites(
            Config(
              'test',
              repo: JsonCacheInfoRepository.withFile(
                io.File('${files.parent.path}/metadata.json'),
              ),
              fileSystem: _Files(files),
            ),
          ),
        ),
      );
      try {
        expect(
          await (await reopened.getFileFromCache('good'))!.file.readAsBytes(),
          _png,
        );
        await reopened.emptyCache();
        expect(files.listSync().map((f) => f.path), [foreign.path]);
      } finally {
        await reopened.dispose();
      }
    },
  );
}
