// 下载自动重试(退避 2s/8s、最多 3 次 attempt)的语义验证。
//
// 假载体用「手动完成」模式:每个 readBytes 窗口登记成可显式 settle 的请求,
// 不用脚本队列——dsh_client 的 4 路在途流水线(ed24ac497)会预发 4 窗,脚本式
// 假件会因队列被掏空而 RangeError(race/resume 旧假件的既有债,另案处理)。
// 交付路径的窗口必须全部 settle(eof 排干会 await 在途应答);失败路径的在途
// 窗口被 .ignore() 丢弃,不 settle 也安全。

import 'dart:async';
import 'dart:io';

import 'package:dsh_app/state/artifact_files.dart';
import 'package:dsh_app/state/artifacts.dart';
import 'package:dsh_app/state/connection_state.dart';
import 'package:dsh_app/state/download_tasks.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

const _artifact = Artifact(path: '/home/me/a.png', origin: ArtifactOrigin.linked, turn: 1);
const _fileBytes = [1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16];

class _ManualCarrier extends DshCarrier {
  String version = 'v1';
  int? size = 16;
  final requests = <Completer<RpcResult>>[];
  final offsets = <int>[];

  @override
  String get kind => 'memory';
  @override
  DshTracer? get tracer => null;
  @override
  Future<DshMuxLink> openLink(MuxOptions options) => throw UnsupportedError('unused');
  @override
  Future<void> close() async {}

  @override
  Future<RpcResult> call(String endpoint, Map<String, Object?> args, {Duration? timeout}) async {
    if (endpoint == 'workspaceFiles/stat') {
      return RpcOk({'absolutePath': args['path'], 'version': version, 'bytes': size});
    }
    if (endpoint == 'workspaceFiles/readBytes') {
      final range = (args['options'] as Map)['range'] as Map;
      offsets.add(range['offset'] as int);
      final request = Completer<RpcResult>();
      requests.add(request);
      return request.future;
    }
    return const RpcError(DshRemoteException('gateway/not-found', 'missing'));
  }

  /// 等到第 [count] 个 readBytes 窗口登记完成(4 路流水线每 attempt 4 窗)。
  Future<void> waited(int count) async {
    for (var i = 0; i < 400 && requests.length < count; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    if (requests.length < count) fail('载体只收到 ${requests.length}/$count 个窗口请求');
  }

  /// 完成第 [index] 个窗口。交付路径的应答按 offset 顺序消费,所以成功窗口
  /// 用整份数据 + eof:true 一次交付(eof 停发并排干)。
  void succeed(int index, {List<int> bytes = _fileBytes, bool eof = true}) {
    requests[index].complete(RpcOk({
      'absolutePath': _artifact.path,
      'version': version,
      'bytes': bytes.length,
      'offset': 0,
      'data': bytes,
      'eof': eof,
    }));
  }

  /// 第 [index] 个窗口以 [code] 失败。
  void failWindow(int index, String code) {
    requests[index].complete(RpcError(DshRemoteException('workspace-file/$code', 'synthetic $code')));
  }

  /// 用 eof 空应答补完成 [from] 号起的在途窗口:排干只等完成、丢弃应答,
  /// 内容无所谓,但不补完成成功路径会永远挂在 drain 上。
  void settleSpeculative(int from) {
    for (var i = from; i < requests.length; i++) {
      if (!requests[i].isCompleted) succeed(i, bytes: const [], eof: true);
    }
  }
}

class _Rig {
  _Rig(this.cache) {
    carrier = _ManualCarrier();
    client = DshClient.withCarrier(carrier);
    container = ProviderContainer();
    tasks = container.read(downloadTasksProvider.notifier);
    files = ArtifactFiles(
      connection: HostConnection(client: client, label: 'host-a', isLocal: false, hostId: 'host-a'),
      channel: const FilesChannel(),
      cacheRoot: () async => cache,
      tasks: tasks,
      retryDelays: const [Duration(milliseconds: 20), Duration(milliseconds: 40)],
    );
  }

  final Directory cache;
  late final _ManualCarrier carrier;
  late final DshClient client;
  late final ProviderContainer container;
  late final DownloadTasksController tasks;
  late final ArtifactFiles files;

  /// 唯一 artifact 的缓存目录(测试只有一个 key)。
  Directory get keyDir {
    final artifacts = cache.listSync().whereType<Directory>().single;
    return artifacts.listSync().whereType<Directory>().single;
  }

  File get part => File('${keyDir.path}/a.png.part');

  File get target => File('${keyDir.path}/a.png');
}

Future<Object> _observed(Future<Object> future) =>
    future.then<Object>((value) => value, onError: (Object error, StackTrace _) => error);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory cache;
  late _Rig rig;

  setUp(() {
    cache = Directory.systemTemp.createTempSync('artifact-retry');
    rig = _Rig(cache);
    addTearDown(() {
      rig.container.dispose();
      cache.deleteSync(recursive: true);
    });
  });

  test('首次失败第 2 次成功:同一次调用内退避重试,断点续传不重下', () async {
    final download = rig.files.materialize('s1', _artifact);
    await rig.carrier.waited(4); // 第一次 attempt:4 窗预发
    rig.carrier.failWindow(0, 'not-allowed'); // 首窗失败 → attempt 1 失败

    await rig.carrier.waited(8); // 退避后的第二次 attempt
    rig.carrier.succeed(4); // 整份交付 + eof
    rig.carrier.settleSpeculative(5); // 排干只等完成、丢弃应答

    final file = await download; // 自动退避重试,同一次调用内成功
    expect(file.path, rig.target.path);
    expect(await file.readAsBytes(), _fileBytes);
    expect(rig.carrier.requests, hasLength(8), reason: '两次 attempt,恰好 8 窗');
    expect(rig.carrier.offsets.first, 0);
    expect(rig.carrier.offsets[4], 0, reason: 'attempt 1 没写入字节,重试仍从 0 起');
    expect(rig.part.existsSync(), isFalse, reason: '发布后分片不复存在');
  });

  test('三次都失败:抛最后一次 attempt 的错误,不再有第四次', () async {
    final download = rig.files.materialize('s1', _artifact);
    await rig.carrier.waited(4);
    rig.carrier.failWindow(0, 'alpha');
    await rig.carrier.waited(8);
    rig.carrier.failWindow(4, 'beta');
    await rig.carrier.waited(12);
    rig.carrier.failWindow(8, 'gamma');

    final error = await _observed(download);
    expect(error, isA<DshRemoteException>().having((e) => e.code, 'code', 'workspace-file/gamma'),
        reason: '抛最后一次 attempt 的错误');
    expect(rig.carrier.requests, hasLength(12), reason: '恰好三次 attempt,无第四次');
    expect(rig.part.existsSync(), isTrue, reason: '网络类失败保留分片等续传');
  });

  test('取消绝不重试:任务出列且退避窗口内没有新 attempt', () async {
    final download = rig.files.materialize('s1', _artifact, taskLabel: 'a.png');
    await rig.carrier.waited(4);
    expect(rig.container.read(downloadTasksProvider), hasLength(1));
    rig.container.read(downloadTasksProvider).single.cancel();
    rig.carrier.succeed(0); // 交付推进,首窗 onChunk 检查取消 → ArtifactCancelled

    final error = await _observed(download);
    expect(error, isA<ArtifactCancelled>());
    expect(rig.container.read(downloadTasksProvider), isEmpty, reason: '取消的任务出列');
    // 越过首个重试延迟窗口,证明取消后没有自动重试。
    await Future<void>.delayed(const Duration(milliseconds: 150));
    expect(rig.carrier.requests, hasLength(4), reason: '没有第二次 attempt 的窗口');
    expect(rig.container.read(downloadTasksProvider), isEmpty, reason: '取消的任务不会重新入列');
    expect(rig.part.existsSync(), isTrue, reason: '取消保留分片');
  });

  test('重试窗口内后来的同目标调用共享同一最终结果,不重复下载', () async {
    final first = rig.files.materialize('s1', _artifact);
    await rig.carrier.waited(4);
    rig.carrier.failWindow(0, 'not-allowed'); // attempt 1 失败,进入退避窗口
    final second = rig.files.materialize('s1', _artifact); // 加入同一份 inflight

    await rig.carrier.waited(8); // 第二次 attempt 是同一份下载
    rig.carrier.succeed(4);
    rig.carrier.settleSpeculative(5);

    final a = await first;
    final b = await second;
    expect(a.path, b.path);
    expect(rig.carrier.requests, hasLength(8), reason: '等待者没有另起下载');
  });
}
