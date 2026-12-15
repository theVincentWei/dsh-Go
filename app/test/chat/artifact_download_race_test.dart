import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dsh_app/state/artifact_files.dart';
import 'package:dsh_app/state/artifacts.dart';
import 'package:dsh_app/state/connection_state.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/painting.dart';
import 'package:flutter_test/flutter_test.dart';

const _artifact = Artifact(path: '/home/me/a.png', origin: ArtifactOrigin.linked, turn: 1);

class _Carrier extends DshCarrier {
  String version = 'v1';
  int? size = 4;
  final requests = <Completer<RpcResult>>[];

  @override
  String get kind => 'memory';
  @override
  DshTracer? get tracer => null;

  @override
  Future<RpcResult> call(String endpoint, Map<String, Object?> args, {Duration? timeout}) async {
    if (endpoint == 'workspaceFiles/stat') {
      return RpcOk({'absolutePath': args['path'], 'version': version, 'bytes': size});
    }
    if (endpoint == 'workspaceFiles/readBytes') {
      // 手动完成模式:请求登记到待结算表,由用例显式 settle。真 Host 语义
      // 按请求 offset 寻址、越界返回空 + eof;脚本队列在 4 路流水线(ed24ac497)
      // 预发 4 窗时会被掏空,已弃用。
      final request = Completer<RpcResult>();
      requests.add(request);
      return request.future;
    }
    return const RpcError(DshRemoteException('gateway/not-found', 'missing'));
  }

  void succeed(int index, {List<int> bytes = const [1, 2, 3, 4], String responseVersion = 'v1', bool eof = true}) {
    requests[index].complete(
      RpcOk({
        'absolutePath': _artifact.path,
        'version': responseVersion,
        'bytes': bytes.length,
        'offset': 0,
        'data': bytes,
        'eof': eof,
      }),
    );
  }

  /// 等到第 [calls] 次 readBytes 请求出现(每窗口一次)。
  Future<void> waited(int calls) async {
    for (var i = 0; i < 200 && requests.length < calls; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    if (requests.length < calls) {
      throw StateError('carrier 只收到 ${requests.length}/$calls 次 readBytes');
    }
  }

  /// 第 [index] 个窗口以网络断开失败(保持旧的 DshClosedException 语义)。
  void closeWindow(int index) {
    requests[index].completeError(const DshClosedException('carrier closed'));
  }

  /// 用 eof 空应答补完成 [from] 号起的在途窗口:排干只等完成、丢弃应答,
  /// 内容无所谓,但不补完成成功路径会永远挂在 drain 上。
  void settleSpeculative(int from) {
    for (var i = from; i < requests.length; i++) {
      if (!requests[i].isCompleted) succeed(i, bytes: const [], eof: true);
    }
  }

  @override
  Future<DshMuxLink> openLink(MuxOptions options) => throw UnsupportedError('unused');
  @override
  Future<void> close() async {}
}

class _Rig {
  _Rig(this.cache);
  final Directory cache;

  /// 唯一 artifact 的缓存目录(仅单 key 的测试使用)。
  Directory get keyDir {
    final artifacts = cache.listSync().whereType<Directory>().single;
    return artifacts.listSync().whereType<Directory>().single;
  }

  File get part => File('${keyDir.path}/a.png.part');
  final carrier = _Carrier();
  late final client = DshClient.withCarrier(carrier);
  late final files = forHost('host-a');

  ArtifactFiles forHost(String host) => ArtifactFiles(
    connection: HostConnection(client: client, label: host, isLocal: false, hostId: host),
    channel: const FilesChannel(),
    cacheRoot: () async => cache,
    // 关掉 App 层自动退避重试:失败类用例自己驱动重试,断言失败即时浮出。
    retryDelays: const [],
  );

  Future<void> noStagingLeft() async {
    final staging = await cache
        .list(recursive: true)
        .where((entry) => entry.path.split('/').last.startsWith('.part-'))
        .toList();
    expect(staging, isEmpty);
  }
}

Future<Object> _observed(Future<Object> future) =>
    future.then<Object>((value) => value, onError: (Object error, StackTrace _) => error);

const _noSpace = FileSystemException('write failed', '', OSError('No space left', 28));

class _FailingConsumer implements StreamConsumer<List<int>> {
  @override
  Future<void> addStream(Stream<List<int>> stream) async {
    await for (final _ in stream) {
      throw _noSpace;
    }
  }

  @override
  Future<void> close() async {}
}

class _FailingHandle implements RandomAccessFile {
  _FailingHandle(this.file);
  final RandomAccessFile file;
  @override
  Future<RandomAccessFile> writeFrom(List<int> buffer, [int start = 0, int? end]) async => throw _noSpace;
  @override
  Future<void> close() => file.close();
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FaultFile implements File {
  _FaultFile(this.file, {required this.openFailure, required this.makeFile});
  final File file;
  final bool openFailure;
  final File Function(String) makeFile;
  File get missing => makeFile('${file.path}.missing-parent/clip');
  @override
  String get path => file.path;
  @override
  Directory get parent => file.parent;
  @override
  bool existsSync() => file.existsSync();
  @override
  int lengthSync() => file.lengthSync();
  @override
  String readAsStringSync({Encoding encoding = utf8}) => file.readAsStringSync(encoding: encoding);
  @override
  void writeAsStringSync(String contents, {Encoding encoding = utf8, bool flush = false, FileMode mode = FileMode.write}) =>
      file.writeAsStringSync(contents, encoding: encoding, flush: flush, mode: mode);
  @override
  void deleteSync({bool recursive = false}) => file.deleteSync(recursive: recursive);
  @override
  IOSink openWrite({FileMode mode = FileMode.write, Encoding encoding = utf8}) =>
      openFailure ? missing.openWrite(mode: mode, encoding: encoding) : IOSink(_FailingConsumer());
  @override
  Future<RandomAccessFile> open({FileMode mode = FileMode.read}) async =>
      openFailure ? await missing.open(mode: mode) : _FailingHandle(await file.open(mode: mode));
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late _Rig rig;
  setUp(() async {
    rig = _Rig(await Directory.systemTemp.createTemp('artifact-download-test-'));
  });
  tearDown(() async {
    await rig.client.close();
    await rig.cache.delete(recursive: true);
  });

  test('thumbnail and preview share one download', () async {
    final thumbnail = rig.files.thumbnail('s1', _artifact.path);
    await rig.carrier.waited(1);
    final preview = rig.files.materialize('s1', _artifact);
    rig.carrier.succeed(0);
    rig.carrier.settleSpeculative(1); // 排干预发的在途窗口
    final image = await thumbnail as FileImage;
    final file = await preview;
    expect(image.file.path, file.path, reason: '单飞:缩略图与预览共享同一次下载');
    expect(await image.file.readAsBytes(), [1, 2, 3, 4]);
    expect(await file.readAsBytes(), [1, 2, 3, 4]);
    // 一次 attempt 恰好 4 窗预发;重复下载会让请求超过一次 attempt。
    expect(rig.carrier.requests, hasLength(filePipelineWindows));
    await rig.noStagingLeft();
  });

  test('a failed download keeps its part, and a retry resumes', () async {
    final failed = _observed(rig.files.materialize('s1', _artifact));
    await rig.carrier.waited(4); // attempt 1:4 窗预发
    rig.carrier.succeed(0, bytes: [1, 2, 3, 4], eof: false); // 短窗交付,写 4 字节
    rig.carrier.settleSpeculative(1); // 排干预发窗,顺序兜底接着读
    await rig.carrier.waited(5);
    rig.carrier.closeWindow(4); // 兜底请求断开 → attempt 1 失败
    expect(await failed, isA<DshClosedException>());
    expect(rig.part.existsSync(), isTrue, reason: '失败保留分片');

    final retry = rig.files.materialize('s1', _artifact);
    await rig.carrier.waited(9); // attempt2 预发 4 窗(requests 5..8;0..4 是 attempt1 的)
    rig.carrier.succeed(5, bytes: [5, 6, 7, 8]);
    rig.carrier.settleSpeculative(6);
    final file = await retry;
    expect(await file.readAsBytes(), [1, 2, 3, 4, 5, 6, 7, 8]);
    expect(rig.part.existsSync(), isFalse, reason: '发布后分片不复存在');
    await rig.noStagingLeft();
  });

  test('a stricter caller keeps its byte limit, and the wider download retries fresh', () async {
    rig.carrier.size = null;
    final strict = _observed(rig.files.materialize('s1', _artifact, maxBytes: 3));
    await rig.carrier.waited(filePipelineWindows); // strict attempt 预发 4 窗
    rig.carrier.succeed(0); // 4 字节超过 maxBytes → too-large,在途窗被丢弃
    expect(await strict, isA<DshRemoteException>().having((e) => e.code, 'code', 'workspace-file/too-large'));
    // strict 完成后 inflight 已清空:wider 走自己的新 attempt(fresh 下载)。
    final wider = rig.files.materialize('s1', _artifact);
    await rig.carrier.waited(2 * filePipelineWindows); // wider 的 4 窗预发
    rig.carrier.succeed(4);
    rig.carrier.settleSpeculative(5);
    final file = await wider;
    expect(await file.readAsBytes(), [1, 2, 3, 4]);
    expect(rig.carrier.requests, hasLength(2 * filePipelineWindows), reason: 'strict 与 wider 各恰好一次 attempt');
    await rig.noStagingLeft();
  });

  test('overlapping versions publish matching bytes and marker, then refresh as needed', () async {
    final old = rig.files.materialize('s1', _artifact);
    await rig.carrier.waited(filePipelineWindows);
    rig.carrier.version = 'v2';
    final newer = rig.files.materialize('s1', _artifact); // 单飞:与 old 共享同一份
    rig.carrier.succeed(0, bytes: [1, 1, 1, 1]);
    rig.carrier.settleSpeculative(1); // v1 attempt 的在途窗排干
    final last = await old; // 发布 v1
    expect(await File('${last.parent.path}/.version').readAsString(), 'v1');
    // 等待者共享首份(发起时 inflight 还在):拿到的是 v1 文件与同一路径。
    final current = await newer;
    expect(current.path, last.path, reason: '单飞:等待者共享同一次下载');
    expect(await current.readAsBytes(), [1, 1, 1, 1], reason: '等待者拿到首份结果,不重复下载');

    // inflight 清空后的重入:stat 已是 v2,v1 缓存不再命中 → 重新下载。
    final refresh = rig.files.materialize('s1', _artifact);
    await rig.carrier.waited(2 * filePipelineWindows);
    rig.carrier.succeed(4, bytes: [2, 2, 2, 2], responseVersion: 'v2');
    rig.carrier.settleSpeculative(5);
    final refreshed = await refresh;
    expect(await refreshed.readAsBytes(), [2, 2, 2, 2]);
    expect(await File('${refreshed.parent.path}/.version').readAsString(), 'v2');
    final cached = rig.files.materialize('s1', _artifact);
    expect((await cached).path, refreshed.path);
    expect(rig.carrier.requests, hasLength(2 * filePipelineWindows), reason: '两轮下载各一次 attempt');
    await rig.noStagingLeft();
  });

  for (final openFailure in [false, true]) {
    test('async ${openFailure ? 'open' : 'write'} failure stays in materialize and deletes the bad part', () async {
      final zoneErrors = <Object>[];
      final finished = Completer<Object>();
      final outer = Zone.current;
      File realFile(String path) => outer.run(() => File(path));
      runZonedGuarded(
        () => IOOverrides.runZoned(
          () async {
            try {
              finished.complete(await rig.files.materialize('s1', _artifact));
            } catch (error) {
              finished.complete(error);
            }
          },
          createFile: (path) {
            final file = realFile(path);
            final base = path.split('/').last;
            return base == 'a.png.part' || base == 'a.png.part.version'
                ? _FaultFile(file, openFailure: openFailure, makeFile: realFile)
                : file;
          },
        ),
        (error, _) => zoneErrors.add(error),
      );
      if (openFailure) {
        // 分片打不开就不会有任何窗口请求。
        final failure = await finished.future;
        expect(zoneErrors, isEmpty, reason: 'Every async file error belongs to the materialize Future');
        expect(
          failure,
          isA<FileSystemException>()
              .having((e) => e.osError?.errorCode, 'errno', 2)
              .having((e) => e.path, 'path', endsWith('.missing-parent/clip')),
        );
        expect(rig.carrier.requests, isEmpty);
        expect(rig.part.existsSync(), isFalse, reason: '坏分片被删除,等待下次全新下载');
      } else {
        await rig.carrier.waited(filePipelineWindows); // 一次 attempt 的 4 窗预发
        rig.carrier.succeed(0, bytes: [1, 2], eof: false); // 写入即 ENOSPC,在途窗被丢弃
        final failure = await finished.future;
        expect(zoneErrors, isEmpty, reason: 'Every async file error belongs to the materialize Future');
        expect(failure, same(_noSpace), reason: 'close must not replace the original ENOSPC');
        expect(rig.carrier.requests, hasLength(filePipelineWindows), reason: '失败中止在预发的窗口内,无后续请求');
        expect(rig.part.existsSync(), isFalse, reason: '坏分片被删除,等待下次全新下载');
      }
    });
  }

  test('a real zero-byte eof publishes an empty file and matching marker', () async {
    rig.carrier.size = 0;
    final download = rig.files.materialize('s1', _artifact);
    await rig.carrier.waited(filePipelineWindows); // 零字节也预发满 4 窗
    rig.carrier.succeed(0, bytes: const []); // 空 eof 停发
    rig.carrier.settleSpeculative(1); // 排干在途窗
    final file = await download;
    expect(await file.length(), 0);
    expect(await File('${file.parent.path}/.version').readAsString(), 'v1');
    expect(rig.carrier.requests, hasLength(filePipelineWindows), reason: '一次 attempt 恰好 4 窗');
    await rig.noStagingLeft();
  });
}

