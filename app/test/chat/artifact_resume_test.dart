import 'dart:async';
import 'dart:io';

import 'package:dsh_app/state/artifact_files.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:flutter/material.dart';
import 'package:dsh_app/state/artifacts.dart';
import 'package:dsh_app/state/connection_state.dart';
import 'package:dsh_app/l10n/l10n.dart';
import 'package:dsh_app/state/download_tasks.dart';
import 'package:dsh_app/ui/pets/pet_download_sheet.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

const _artifact = Artifact(path: '/home/me/a.png', origin: ArtifactOrigin.linked, turn: 1);

/// 每个窗口请求登记进待结算表,由用例显式 settle(手动完成模式)。dsh_client
/// 的 4 路流水线(ed24ac497)会预发 4 窗,脚本队列会被掏空 RangeError,已弃用。
class _Carrier extends DshCarrier {
  String version = 'v1';
  int? size = 16;
  final offsets = <int>[];
  final requests = <Completer<RpcResult>>[];

  /// 等到第 [calls] 次 readBytes 请求出现(每窗口一次)。
  Future<void> waited(int calls) async {
    for (var i = 0; i < 200 && requests.length < calls; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    if (requests.length < calls) fail('carrier 只收到 ${requests.length}/$calls 次 readBytes');
  }

  @override
  String get kind => 'memory';
  @override
  DshTracer? get tracer => null;

  @override
  Future<RpcResult> call(String endpoint, Map<String, Object?> args, {Duration? timeout}) async {
    if (endpoint == 'workspaceFiles/stat') {
      return RpcOk({'absolutePath': _artifact.path, 'version': version, 'bytes': size});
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

  void succeed(int index, {List<int> bytes = _windowBytes, String responseVersion = 'v1', bool eof = true}) {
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

  /// 第 [index] 个窗口以网络断开失败。
  void closeWindow(int index) {
    requests[index].completeError(const DshClosedException('carrier closed'));
  }

  /// 用 eof 空应答补完成 [from] 号起的在途窗口:排干只等完成、丢弃应答,
  /// 但不补完成成功路径会永远挂在 drain 上。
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

const _windowBytes = [1, 2, 3, 4, 5, 6, 7, 8];

class _Rig {
  _Rig(this.cache) {
    carrier = _Carrier();
    client = DshClient.withCarrier(carrier);
    container = ProviderContainer();
    tasks = container.read(downloadTasksProvider.notifier);
    files = ArtifactFiles(
      connection: HostConnection(client: client, label: 'host-a', isLocal: false, hostId: 'host-a'),
      channel: const FilesChannel(),
      cacheRoot: () async => cache,
      tasks: tasks,
      // 关掉 App 层自动退避重试:失败类用例自己驱动重试,断言失败即时浮出。
      retryDelays: const [],
    );
  }

  final Directory cache;
  late final _Carrier carrier;
  late final DshClient client;
  late final ProviderContainer container;
  late final DownloadTasksController tasks;
  late final ArtifactFiles files;

  /// 唯一的 artifact 缓存目录(测试里只有一个 key)。
  Directory get keyDir {
    final artifacts = cache.listSync().whereType<Directory>().single;
    return artifacts.listSync().whereType<Directory>().single;
  }

  bool get partExists {
    final artifacts = cache.listSync().whereType<Directory>().toList();
    if (artifacts.length != 1) return false;
    final keyDirs = artifacts.single.listSync().whereType<Directory>().toList();
    return keyDirs.length == 1 && File('${keyDirs.single.path}/a.png.part').existsSync();
  }

  File get part => File('${keyDir.path}/a.png.part');

  File get partVersion => File('${keyDir.path}/a.png.part.version');

  File get target => File('${keyDir.path}/a.png');

  List<int> get windowBytes => const [1, 2, 3, 4, 5, 6, 7, 8];
}

void _noopOpen(HostRef host, String sessionId) {}

Future<Object> _observed(Future<Object> future) =>
    future.then<Object>((value) => value, onError: (Object error, StackTrace _) => error);

Future<void> _until(bool Function() condition) async {
  for (var i = 0; i < 100 && !condition(); i++) {
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

void main() {
  late Directory cache;
  late _Rig rig;

  setUp(() {
    cache = Directory.systemTemp.createTempSync('artifact-resume');
    rig = _Rig(cache);
    addTearDown(() {
      rig.container.dispose();
      cache.deleteSync(recursive: true);
    });
  });

  test('网络失败留下分片,重试从分片长度续传', () async {
    final first = _observed(rig.files.materialize('s', _artifact));
    await rig.carrier.waited(4); // 第一次尝试:4 窗预发
    rig.carrier.succeed(0, bytes: rig.windowBytes, eof: false); // 8 字节短窗交付
    rig.carrier.settleSpeculative(1); // 排干预发窗,顺序兜底接着读
    await rig.carrier.waited(5);
    rig.carrier.closeWindow(4); // 兜底请求断开 → 第一次尝试失败
    expect(await first, isA<DshClosedException>());

    expect(rig.part.existsSync(), isTrue, reason: '失败保留分片');
    expect(rig.part.lengthSync(), 8, reason: '第一个窗口的 8 字节留在分片里');
    expect(rig.partVersion.readAsStringSync(), 'v1');
    expect(rig.carrier.offsets.first, 0, reason: '第一次尝试从 0 起');
    expect(rig.carrier.offsets[4], 8, reason: '兜底循环从已交付的 8 字节处继续');

    final retry = rig.files.materialize('s', _artifact);
    await rig.carrier.waited(9); // 第二次尝试:4 窗预发(requests 5..8)
    rig.carrier.succeed(5, bytes: [9, 10, 11, 12, 13, 14, 15, 16]);
    rig.carrier.settleSpeculative(6);
    final file = await retry;
    expect(file.path, rig.target.path);
    expect(rig.carrier.offsets[5], 8, reason: '第二次尝试从分片长度 8 续传');
    expect(rig.carrier.offsets, hasLength(9), reason: '两次尝试:5+4 窗,没有重复请求已交付字节');

    expect(rig.target.readAsBytesSync(), [1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16]);
    expect(rig.part.existsSync(), isFalse, reason: '发布后分片改名,不再存在');
    expect(rig.partVersion.existsSync(), isFalse);
    expect(rig.keyDir.listSync().whereType<Directory>(), isEmpty, reason: '无遗留随机分片目录');
  });

  test('取消保留分片:横条取消后任务出列,重试续传完整文件', () async {
    final downloading = rig.files.materialize('s', _artifact, taskLabel: 'a.png');
    await rig.carrier.waited(4); // 4 窗预发
    rig.carrier.succeed(0, bytes: rig.windowBytes, eof: false); // 8 字节短窗交付
    rig.carrier.settleSpeculative(1); // 排干预发窗,顺序兜底接着读
    await rig.carrier.waited(5); // 兜底窗扣住不 settle,相当于旧脚本里的 hold
    await _until(() => rig.part.existsSync() && rig.part.lengthSync() == 8);

    expect(rig.container.read(downloadTasksProvider), hasLength(1));
    rig.container.read(downloadTasksProvider).single.cancel();
    rig.carrier.succeed(4, bytes: [5, 6, 7, 8], eof: false); // 应答到达,onChunk 检查取消
    expect(await _observed(downloading), isA<ArtifactCancelled>());
    expect(rig.container.read(downloadTasksProvider), isEmpty, reason: '取消的任务出列');
    expect(rig.part.lengthSync(), 8, reason: '取消同样保留分片');

    final resumed = rig.files.materialize('s', _artifact);
    await rig.carrier.waited(9); // 续传 attempt:4 窗预发(requests 5..8)
    rig.carrier.succeed(5, bytes: [9, 10, 11, 12, 13, 14, 15, 16]);
    rig.carrier.settleSpeculative(6);
    final file = await resumed;
    expect(file.path, rig.target.path);
    expect(rig.carrier.offsets.first, 0, reason: '第一次尝试从 0 起');
    expect(rig.carrier.offsets[4], 8, reason: '兜底从已交付的 8 字节处继续');
    expect(rig.carrier.offsets[5], 8, reason: '续传:重试从分片长度 8 开始');
    expect(rig.carrier.offsets, hasLength(9), reason: '两次尝试:5+4 窗');
    expect(rig.target.lengthSync(), 16);
    expect(rig.part.existsSync(), isFalse);
  });

  testWidgets('下载中:面板显示任务名与百分比,取消即出列', (tester) async {
    final task = rig.tasks.begin(
      key: 'k1',
      label: 'a.png',
      path: '/home/me/a.png',
      host: HostRef.ssh('box'),
      sessionId: 's',
      total: 16,
    );
    task.updateReceived(8); // 8/16 = 50%

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: rig.container,
        child: const MaterialApp(
          home: Scaffold(
            body: DownloadTasksPanel(
              onOpen: _noopOpen,
            ),
          ),
        ),
      ),
    );
    expect(find.text('a.png'), findsOneWidget);
    expect(find.text('50%'), findsOneWidget);
    expect(find.byType(LinearProgressIndicator), findsOneWidget);

    await tester.tap(find.byTooltip(appL10n.updateCancelDownload));
    expect(task.cancelled, isTrue, reason: '取消沿任务传导到下载循环');
    expect(rig.container.read(downloadTasksProvider), isEmpty);
  });

  test('同一文件的并发调用只跑一份,后来者等缓存', () async {
    final first = rig.files.materialize('s', _artifact);
    final second = rig.files.materialize('s', _artifact);
    await rig.carrier.waited(4); // 一次 attempt:4 窗预发
    rig.carrier.succeed(0, bytes: rig.windowBytes, eof: false);
    rig.carrier.settleSpeculative(1);
    await rig.carrier.waited(5);
    rig.carrier.succeed(4, bytes: [5, 6, 7, 8]);
    final a = await first;
    final b = await second;
    expect(a.path, b.path);
    expect(rig.carrier.offsets.first, 0, reason: '从 0 起');
    expect(rig.carrier.offsets, hasLength(5), reason: '只发生一轮 attempt:4 窗预发 + 1 窗兜底');
  });

  test('Host 端文件版本变更后,旧分片作废从头再来', () async {
    final first = _observed(rig.files.materialize('s', _artifact));
    await rig.carrier.waited(4); // 第一次尝试:4 窗预发
    rig.carrier.succeed(0, bytes: rig.windowBytes, eof: false);
    rig.carrier.settleSpeculative(1);
    await rig.carrier.waited(5);
    rig.carrier.closeWindow(4); // 兜底请求断开 → 第一次尝试失败

    expect(await first, isA<DshClosedException>());
    expect(rig.part.existsSync(), isTrue);
    expect(rig.partVersion.readAsStringSync(), 'v1');

    // 第二次 attempt 之前:Host 报告了新版本(内容也变了、变短了)。
    rig.carrier.version = 'v2';
    rig.carrier.size = 8;
    final retry = rig.files.materialize('s', _artifact);
    await rig.carrier.waited(9); // 第二次尝试:4 窗预发(requests 5..8)
    rig.carrier.succeed(5, bytes: [21, 22, 23, 24, 25, 26, 27, 28], responseVersion: 'v2');
    rig.carrier.settleSpeculative(6);

    final file = await retry;
    expect(file.path, rig.target.path);
    expect(rig.carrier.offsets.first, 0, reason: '第一次尝试从 0 起');
    expect(rig.carrier.offsets[4], 8, reason: '兜底从已交付的 8 字节处继续');
    expect(rig.carrier.offsets[5], 0, reason: '版本对不上:分片作废,从 0 重来');
    expect(rig.target.readAsBytesSync(), [21, 22, 23, 24, 25, 26, 27, 28]);
    expect(rig.part.existsSync(), isFalse);
  });
}
