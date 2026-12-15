import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dsh_client/dsh_client.dart';
import 'package:test/test.dart';

Matcher get changed => isA<DshRemoteException>().having((error) => error.code, 'code', 'workspace-file/changed').having(
  (error) => error.details,
  'details',
  {'path': 'big.bin'},
);

/// Real loopback HTTP answering window [index] after [delayFor]'s delay,
/// concurrently — bursty links (mostly fast, periodic stalls) for decay
/// regression. Tracks the server-side maximum of outstanding requests, in
/// whole and in the late phase (answers past [lateFrom] windows served): a
/// throughput estimate that decays across reaims drags the late phase to the
/// two-window floor and shows up here.
class _BurstHost {
  _BurstHost._(this._server, this.content, this.delayFor, this.lateFrom) {
    _server.listen((request) async {
      try {
        final envelope = jsonDecode(await utf8.decoder.bind(request).join()) as Map;
        if (request.uri.path == '/api/workspaceFiles/stat') {
          await _answer(request, envelope['rpcId'], {'absolutePath': '/w/big.bin', 'bytes': content.length, 'version': 'v1'});
          return;
        }
        final range = ((envelope['payload'] as Map)['args'] as Map)['options']['range'] as Map;
        final offset = range['offset'] as int;
        outstanding += 1;
        if (outstanding > maxConcurrent) maxConcurrent = outstanding;
        await Future<void>.delayed(delayFor(offset ~/ fileWindowBytes));
        outstanding -= 1;
        final gapUs = _servedClock.elapsedMicroseconds;
        if (served > 0 && gapUs > maxServedGapMs * 1000) maxServedGapMs = gapUs ~/ 1000;
        _servedClock
          ..reset()
          ..start();
        served += 1;
        if (served >= lateFrom && outstanding > maxConcurrentLate) maxConcurrentLate = outstanding;
        // 越界的投机窗(网格探到 eof 之外)照 _PipelinedHost 答空数据+eof。
        final start = offset.clamp(0, content.length);
        final end = (start + fileWindowBytes).clamp(0, content.length);
        await _answer(request, envelope['rpcId'], {
          'absolutePath': '/w/big.bin',
          'bytes': content.length,
          'offset': start,
          'data': base64Encode(content.sublist(start, end)),
          'eof': end >= content.length,
          'version': 'v1',
        });
      } catch (error) {
        errors.add(error);
        request.response.statusCode = 500;
        await request.response.close();
      }
    });
  }

  static Future<_BurstHost> start({
    required Uint8List content,
    required Duration Function(int index) delayFor,
    int lateFrom = 0,
  }) async => _BurstHost._(await HttpServer.bind(InternetAddress.loopbackIPv4, 0), content, delayFor, lateFrom);

  final HttpServer _server;
  final Uint8List content;
  final Duration Function(int index) delayFor;

  /// Late-phase boundary in served windows; [maxConcurrentLate] observes
  /// outstanding only past it.
  final int lateFrom;

  int outstanding = 0;
  int served = 0;
  int maxConcurrent = 0;
  int maxConcurrentLate = 0;

  int maxServedGapMs = 0;
  final _servedClock = Stopwatch()..start();
  final errors = <Object>[];

  late final client = DshClient(DshConnection(Uri.parse('http://127.0.0.1:${_server.port}')));

  Future<void> close() async {
    await client.close();
    await _server.close(force: true);
  }

  Future<void> _answer(HttpRequest request, Object? rpcId, Map<String, Object?> value) async {
    request.response.headers.contentType = ContentType.json;
    request.response.write(
      jsonEncode({'type': 'server-response', 'rpcId': rpcId, 'result': {'ok': true, 'value': value}}),
    );
    await request.response.close();
  }
}

/// Real loopback HTTP answering every window after a fixed delay,
/// concurrently — a fat pipe with real propagation latency. Tracks the
/// server-side maximum of outstanding requests: the in-flight window count
/// as the pipeline's own estimator should see it.
class _DelayedHost {
  _DelayedHost._(this._server, this.content, this.delay) {
    _server.listen((request) async {
      try {
        final envelope = jsonDecode(await utf8.decoder.bind(request).join()) as Map;
        if (request.uri.path == '/api/workspaceFiles/stat') {
          await _answer(request, envelope['rpcId'], {'absolutePath': '/w/big.bin', 'bytes': content.length, 'version': 'v1'});
          return;
        }
        final range = ((envelope['payload'] as Map)['args'] as Map)['options']['range'] as Map;
        final offset = range['offset'] as int;
        outstanding += 1;
        if (outstanding > maxConcurrent) maxConcurrent = outstanding;
        await Future<void>.delayed(delay);
        outstanding -= 1;
        final start = offset.clamp(0, content.length);
        final end = (offset + fileWindowBytes).clamp(0, content.length);
        await _answer(request, envelope['rpcId'], {
          'absolutePath': '/w/big.bin',
          'bytes': content.length,
          'offset': offset,
          'data': base64Encode(content.sublist(start, end)),
          'eof': end >= content.length,
          'version': 'v1',
        });
      } catch (error) {
        errors.add(error);
        request.response.statusCode = 500;
        await request.response.close();
      }
    });
  }

  static Future<_DelayedHost> start({required Uint8List content, required Duration delay}) async =>
      _DelayedHost._(await HttpServer.bind(InternetAddress.loopbackIPv4, 0), content, delay);

  final HttpServer _server;
  final Uint8List content;
  final Duration delay;

  /// Server-side wall-clock maximum of simultaneously outstanding requests.
  int outstanding = 0;
  int maxConcurrent = 0;
  final errors = <Object>[];

  late final client = DshClient(DshConnection(Uri.parse('http://127.0.0.1:${_server.port}')));

  Future<void> close() async {
    await client.close();
    await _server.close(force: true);
  }

  Future<void> _answer(HttpRequest request, Object? rpcId, Map<String, Object?> value) async {
    request.response.headers.contentType = ContentType.json;
    request.response.write(
      jsonEncode({'type': 'server-response', 'rpcId': rpcId, 'result': {'ok': true, 'value': value}}),
    );
    await request.response.close();
  }
}

/// Real loopback HTTP with real-Host window semantics and deterministic
/// answer pacing. Gates key the answers to the requests the server has seen,
/// so in-flight pipelining — not just the delivered bytes — is proven by
/// causality instead of by timing:
///
/// * the first window's answer waits until all `filePipelineWindows` grid
///   requests have arrived, so any later request (the refill) is issued
///   strictly after a full grid reached the server;
/// * the third and fourth windows' answers wait until one more request has
///   arrived past that grid — at that moment at least two requests
///   (`2×W` and `3×W`) are unanswered while a new one is being issued.
class _PipelinedHost {
  /// [gated] false answers every window immediately: by the time a later
  /// window's chunk is delivered, every readBytes stream has already ended —
  /// the instant where the pipeline used to look idle to the keepalive.
  _PipelinedHost._(this._server, this.content, this.versions, {required bool gated}) : _gated = gated {
    _server.listen((request) async {
      try {
        final envelope = jsonDecode(await utf8.decoder.bind(request).join()) as Map;
        if (request.uri.path == '/api/workspaceFiles/stat') {
          await _answer(request, envelope['rpcId'], {'absolutePath': '/w/big.bin', 'bytes': content.length, 'version': 'v1'});
        } else if (request.uri.path == '/api/workspaceFiles/readBytes') {
          final range = ((envelope['payload'] as Map)['args'] as Map)['options']['range'] as Map;
          final offset = range['offset'] as int;
          events.add(('request', offset));
          received += 1;
          if (received >= filePipelineWindows && !gridSeen.isCompleted) gridSeen.complete();
          if (received >= filePipelineWindows + 1 && !refillSeen.isCompleted) refillSeen.complete();
          // Reads past the end (speculative grid probes) answer empty.
          final start = offset.clamp(0, content.length);
          final end = (offset + fileWindowBytes).clamp(0, content.length);
          final page = (offset ~/ fileWindowBytes).clamp(0, versions.length - 1);
          if (_gated && offset == 0) await gridSeen.future;
          if (_gated && (offset == 2 * fileWindowBytes || offset == 3 * fileWindowBytes)) await refillSeen.future;
          events.add(('answer', offset));
          await _answer(request, envelope['rpcId'], {
            'absolutePath': '/w/big.bin',
            'bytes': content.length,
            'offset': offset,
            'data': base64Encode(content.sublist(start, end)),
            'eof': end >= content.length,
            'version': versions[page],
          });
        } else {
          throw StateError('Unexpected route ${request.uri.path}');
        }
      } catch (error) {
        errors.add(error);
        request.response.statusCode = 500;
        await request.response.close();
      }
    });
  }

  static Future<_PipelinedHost> start({
    required Uint8List content,
    List<String> versions = const ['v1'],
    bool gated = true,
  }) async => _PipelinedHost._(await HttpServer.bind(InternetAddress.loopbackIPv4, 0), content, versions, gated: gated);

  final HttpServer _server;
  final Uint8List content;
  final List<String> versions;
  final bool _gated;

  /// Server-side wall-clock order of requests and answers.
  final events = <(String, int)>[];
  final errors = <Object>[];
  final gridSeen = Completer<void>();
  final refillSeen = Completer<void>();
  int received = 0;

  late final client = DshClient(DshConnection(Uri.parse('http://127.0.0.1:${_server.port}')));

  List<int> get requestedOffsets => [for (final (kind, offset) in events) if (kind == 'request') offset];

  Future<void> close() async {
    await client.close();
    await _server.close(force: true);
  }

  Future<void> _answer(HttpRequest request, Object? rpcId, Map<String, Object?> value) async {
    request.response.headers.contentType = ContentType.json;
    request.response.write(
      jsonEncode({'type': 'server-response', 'rpcId': rpcId, 'result': {'ok': true, 'value': value}}),
    );
    await request.response.close();
  }
}

void main() {
  // Five windows: four full 2 MiB windows plus a 321-byte tail.
  final content = Uint8List.fromList(List.generate(4 * fileWindowBytes + 321, (i) => i % 251));

  test('five windows stay pipelined: the refill fires while two answers are still held', () async {
    final host = await _PipelinedHost.start(content: content);
    addTearDown(host.close);
    final chunks = <Uint8List>[], progress = <int>[];
    final total = await host.client.readFile(
      's',
      'big.bin',
      onChunk: chunks.add,
      onProgress: (received, _) => progress.add(received),
    );
    expect(total, content.length);
    // In offset order, no gap, no repeat: four full windows, then the tail.
    expect(chunks, [
      content.sublist(0, fileWindowBytes),
      content.sublist(fileWindowBytes, 2 * fileWindowBytes),
      content.sublist(2 * fileWindowBytes, 3 * fileWindowBytes),
      content.sublist(3 * fileWindowBytes, 4 * fileWindowBytes),
      content.sublist(4 * fileWindowBytes),
    ]);
    expect(progress, [
      0,
      fileWindowBytes,
      2 * fileWindowBytes,
      3 * fileWindowBytes,
      4 * fileWindowBytes,
      content.length,
    ]);
    // Every window offset was requested exactly once, and the read kept
    // going past the first grid: a request for 4×W exists.
    final counts = <int, int>{};
    for (final offset in host.requestedOffsets) {
      counts[offset] = (counts[offset] ?? 0) + 1;
    }
    expect(counts[4 * fileWindowBytes], 1, reason: 'the read refilled past the first grid');
    expect(counts.values.every((count) => count == 1), isTrue);
    // The refill request arrived after a full grid (four requests) but while
    // the third and fourth windows' answers were still held: at least two
    // readBytes requests were unanswered when a new one was issued — the
    // pipeline, not stop-and-wait.
    final refill = host.events.indexWhere((event) => event == ('request', 4 * fileWindowBytes));
    expect(refill, isNot(-1));
    final requestsBefore = host.events.take(refill).where((event) => event.$1 == 'request').length;
    final answersBefore = host.events.take(refill).where((event) => event.$1 == 'answer').length;
    expect(requestsBefore, filePipelineWindows);
    expect(answersBefore, 2, reason: 'two grid answers were still outstanding');
    expect(host.errors, isEmpty);
  });

  // 2026-12-15 下载保活修复:尾窗(321 字节)按 offset 顺序交付时,前四窗的
  // readBytes 流早已 end、mux 流表为空——旧实现此刻误报空闲
  // (hasInFlightWork=false):SSH 保活恢复计 miss、WS ping 弹回 15s,排空期
  // 被误杀。交付背压期(直到 readFile 返回)必须保持在途口径。
  test('delivery backpressure keeps the link busy until the read returns', () async {
    final host = await _PipelinedHost.start(content: content, gated: false);
    addTearDown(host.close);
    final busyInTail = <bool>[];
    var tails = 0;
    final total = await host.client.readFile('s', 'big.bin', onChunk: (chunk) async {
      if (chunk.length < fileWindowBytes) {
        tails += 1;
        busyInTail.add(host.client.mux.hasInFlightWork);
      }
    });
    expect(total, content.length);
    expect(tails, 1, reason: 'only the 321-byte tail window is short');
    expect(busyInTail, [isTrue], reason: '交付背压期必须算在途,不得回落空闲口径');
    expect(host.client.mux.hasInFlightWork, isFalse, reason: '读结束归还预留,口径回到空闲');
    expect(host.errors, isEmpty);
  });

  // ── 自适应在途(2026-12-15 第三轮) ──
  // 慢链路(吞吐 1MB/s × RTT 50ms,BDP 远小于一窗):目标收到下限 2。
  test('estimator: a slow link aims at the floor of two windows', () {
    expect(
      adaptivePipelineWindows(thrBytesPerMs: 1000, rttMs: 50, windowBytes: fileWindowBytes),
      2,
      reason: 'BDP≈50KB×1.5 不足一窗,收下限 2 保并发重叠',
    );
  });

  // 胖管道(200MB/s × 50ms,BDP≈10MB):目标顶到 16 窗 = 4MiB 硬闸。
  test('estimator: a fat pipe aims at the sixteen-window cap', () {
    expect(
      adaptivePipelineWindows(thrBytesPerMs: 200000, rttMs: 50, windowBytes: fileWindowBytes),
      16,
      reason: 'BDP×1.5 远超 16 窗,顶帽;总在途恰好 = filePipelineMaxInFlightBytes',
    );
  });

  // 心跳硬闸独立于 16 生效:窗口取假想 1MiB 时,预算只放行 4 窗。
  test('estimator: the heartbeat budget caps before the 16-window ceiling', () {
    expect(
      adaptivePipelineWindows(thrBytesPerMs: 200000, rttMs: 50, windowBytes: 1 * 1024 * 1024),
      4,
      reason: '4MiB 预算 / 1MiB 窗 = 4 窗,预算闸比 16 上限更紧时以预算为准',
    );
  });

  // 排空闸(2026-12-15 现场锯齿的真根因):RTT 采样含排队,烂链路上 BDP 瞄准
  // 会爬向预算顶帽,但 4MiB@0.2MB/s 要 ~20s 排空,撞 15s 空闲 ping 线。吞吐
  // 低时在途必须收到 5s 内能排空的量——这才是心跳安全的真实条件。
  test('estimator: a slow link drains its backlog inside the heartbeat line', () {
    // 排空闸真正成为约束的场景:RTT 高让 BDP 瞄准很大(200×3000×1.5/256KiB≈3.5→4),
    // 但 0.2MB/s 下 5s 只能排 1MB = 3.9→3 窗。排空闸比 BDP 更紧 → 取 3。
    // 没有这道闸,这里会跟着 BDP 爬到 4 窗,4×256KiB@0.2MB/s = 5.2s 才勉强;
    // 更高的 RTT 会一路爬向 16 窗顶帽 = 20s 排空 = 撞线。
    expect(
      adaptivePipelineWindows(thrBytesPerMs: 200, rttMs: 3000, windowBytes: fileWindowBytes),
      3,
      reason: '排空闸 200B/ms×5000ms/256KiB=3.9→3 窗,比 BDP 瞄准的 4 窗更紧',
    );
    // 排空闸极紧时仍保下限 2(并发重叠是 ed24ac497 的底线,不能收到 1 窗):
    // 0.05MB/s 下 5s 排空量 <1 窗 → drain=0 → 钳 floor;此时 2×256KiB@50KB/s
    // = 10s 排空,仍在 15s 线内——下限 2 本身在最烂网上也是心跳安全的。
    expect(
      adaptivePipelineWindows(thrBytesPerMs: 50, rttMs: 500, windowBytes: fileWindowBytes),
      2,
      reason: '排空闸 <1 窗钳到下限 2;2 窗@0.05MB/s 排空 10s 仍 <15s',
    );
    // 健康链路:10 MB/s 排空闸放到 5000MB/5s 不构成约束,BDP 瞄准说了算。
    expect(
      adaptivePipelineWindows(thrBytesPerMs: 10000, rttMs: 50, windowBytes: fileWindowBytes),
      3,
      reason: '排空闸不约束;BDP 10000×50×1.5/256KiB≈2.9→3 窗',
    );
  });

  // 缺样本(零值)回落暖身格,不猜测。
  test('estimator: without samples it keeps the warmup grid', () {
    expect(adaptivePipelineWindows(thrBytesPerMs: 0, rttMs: 50, windowBytes: fileWindowBytes), filePipelineWindows);
    expect(adaptivePipelineWindows(thrBytesPerMs: 1000, rttMs: 0, windowBytes: fileWindowBytes), filePipelineWindows);
  });

  // 防抖:目标在 ±1 内是噪声,窗口不动;跳变才重瞄。RTT 抖动不得抖窗口。
  test('estimator: hysteresis keeps ±1 jitter from moving the window count', () {
    var current = 5;
    for (final target in [6, 5, 4, 6, 4]) {
      current = adjustPipelineWindows(current, target);
    }
    expect(current, 5, reason: '±1 抖动序列后仍在原地');
    current = adjustPipelineWindows(current, 8);
    expect(current, 8, reason: '跳变 ≥2 才重瞄');
    current = adjustPipelineWindows(current, 7);
    expect(current, 8, reason: '回落 ±1 同样不抖');
  });

  // 集成:固定延迟并发应答的胖管道,窗口数应爬过暖身格(4)并停在 16 的顶帽;
  // 服务端视角的最大并发就是在途窗口数的实锤。
  test('estimator climbs past the warmup grid and stops at the cap on a fat pipe', () async {
    // 80 窗(20MiB):给爬升留足轮次(4→6→9→13→16)。
    final content = Uint8List.fromList(List.generate(80 * fileWindowBytes, (i) => i % 251));
    final host = await _DelayedHost.start(content: content, delay: const Duration(milliseconds: 40));
    addTearDown(host.close);
    final chunks = <Uint8List>[];
    final total = await host.client.readFile('s', 'big.bin', onChunk: chunks.add);
    expect(total, content.length);
    expect(host.maxConcurrent, lessThanOrEqualTo(16), reason: '窗口顶帽 16,总在途 ≤4MiB 心跳预算');
    expect(host.maxConcurrent, greaterThanOrEqualTo(10), reason: '固定延迟并发管道上,估计器必须爬过暖身格 4 爬向 16');
    expect(host.errors, isEmpty);
  });

  // ── 第四轮(2026-12-15 真机铁证:速率 0.44→0.26MB/s 持续下坠) ──
  // Bug 1:吞吐分母含排空等待 → 系统性低估 → drain 闸收 2 窗停等 → 更低估,
  // 锁死低速。回归:爆发式停顿(每 4 窗一次 120ms 停顿)持续供数下,窗口必须
  // 爬升且后程维持——busy-span 分母(首末交付之间)不把停顿算进吞吐。
  test('sustained feed with bursts climbs and never locks at the floor', () async {
    // 第五轮定案回归(2026-12-16 真机日志:rtt EMA 1.7→7.6s 含排队膨胀,窗口
    // 4↔16 锯齿,gap 2-7s 零传输)。大 BDP 宿主:40ms 基速 + 每 16 窗一次
    // 120ms 突刺 ×120 窗(停顿密度对齐真机:稀疏突刺 vs 高频 reaim)。min-RTT
    // 不含排队 → aim 稳定 → 爬到顶帽后稳住;EMA 版会周期性塌陷。
    final content = Uint8List.fromList(List.generate(120 * fileWindowBytes, (i) => i % 251));
    final host = await _BurstHost.start(
      content: content,
      delayFor: (index) => index % 16 == 15 ? const Duration(milliseconds: 120) : const Duration(milliseconds: 40),
      lateFrom: 60,
    );
    addTearDown(host.close);
    final chunks = <Uint8List>[];
    final total = await host.client.readFile('s', 'big.bin', onChunk: chunks.add);
    expect(total, content.length);
    expect(host.maxConcurrent, lessThanOrEqualTo(16), reason: '硬闸口径不变');
    expect(host.maxConcurrent, greaterThanOrEqualTo(14), reason: '大 BDP 管道必须爬到顶帽附近');
    // 塌陷判据:后程(served≥60 之后)峰值并发。EMA 版(真机锯齿形态)窗口周期
    // 性塌 16→3,后程峰值只剩暖身格量级(~4);min-RTT 版窗口钉在顶帽,后程
    // 峰值=顶帽。服务端批间低谷是客户端逐窗解码 refill 斜坡,非窗口塌陷。
    expect(host.maxConcurrentLate, greaterThanOrEqualTo(12), reason: '后程峰值必须仍在顶帽量级——EMA 版周期性塌 16→3 时后程峰值≈4,在此红');
    expect(host.maxServedGapMs, lessThan(1000), reason: '不得出现 >1s 零传输间隔');
    expect(host.errors, isEmpty);
  });

  // Bug 2 守卫:thrWatch 归零后 elapsed≈0 曾让 reaim 直接 return 不重算。
  // 回归:重查窗密集到达(交付极快)时窗口数仍能上调——慢启动格 4 必须能离开。
  test('rapid deliveries still re-aim (guard uses samples, not elapsed clock)', () async {
    // 零延迟批到达 ×40 窗:reaim 间隔整毫秒数为 0,旧守卫 elapsed<=0 直接
    // return(窗口永远停在暖身格 4,后程并发=4);新守卫只在真无样本时让路
    // (busyMs=max(span,1) 防除零),快管道 BDP 小,aim 落下限 2——后程并发
    // ≤3 与旧代码的 4 判然有别。
    final content = Uint8List.fromList(List.generate(40 * fileWindowBytes, (i) => i % 251));
    final host = await _BurstHost.start(content: content, delayFor: (_) => Duration.zero, lateFrom: 12);
    addTearDown(host.close);
    final chunks = <Uint8List>[];
    final total = await host.client.readFile('s', 'big.bin', onChunk: chunks.add);
    expect(total, content.length);
    // 判别核心:旧守卫把窗口钉死在暖身格 4(后程并发恒 =4);新守卫下 reaim
    // 真执行,快管道的解码抖动会让目标离开 4(本机实测后程并发 ~8)。两端都
    // 不写死数字,只断言「离开了 4」。
    expect(host.maxConcurrentLate == 4, isFalse, reason: 'reaim 必须执行:窗口数不得被 elapsed≈0 守卫钉死在暖身格 4');
    expect(host.maxConcurrentLate, lessThanOrEqualTo(16), reason: '硬闸口径不变');
    expect(host.errors, isEmpty);
  });

  // 2026-12-15 用户现场实锤:8MiB 在途在弱网 TCP 重传期排空可达数十秒,同一
  // 条 SSH 隧道上的 WS pong / SSH keepalive reply 排在字节队尾被真饿死,对端
  // 按 ping 无 pong 判死关链——「一波下载→停一阵→下一波」的锯齿。第三轮改自
  // 适应在途(2..16 窗),硬闸 = 总在途 ≤4MiB(烂网 ~2s 排空完,心跳线饿不死)。
  // 本用例钉住硬闸口径:窗口数上限×窗大小必须装得进预算,谁调大谁先红。
  test('the in-flight byte budget stays inside the heartbeat drain bound', () {
    expect(filePipelineMaxInFlightBytes, 4 * 1024 * 1024, reason: '心跳预算硬闸:烂网 ~2s 排空,远低于 15s/45s 心跳线');
    expect(
      fileWindowBytes * 16,
      lessThanOrEqualTo(filePipelineMaxInFlightBytes),
      reason: '估计器窗口上限 16 × 窗大小必须装进 4MiB 硬闸(上限 16 的成立前提)',
    );
    expect(
      fileWindowBytes * 2,
      lessThanOrEqualTo(filePipelineMaxInFlightBytes),
      reason: '下限 2 窗也要在预算内且远高于局域网 BDP(≈100KB),带宽用满不受影响',
    );
  });

  test('a changed version aborts at its offset while later in-flight answers are discarded', () async {
    final host = await _PipelinedHost.start(content: content, versions: const ['v1', 'v1', 'v2', 'v2']);
    addTearDown(host.close);
    final chunks = <Uint8List>[], progress = <int>[];
    final read = host.client.readFile(
      's',
      'big.bin',
      onChunk: chunks.add,
      onProgress: (received, _) => progress.add(received),
    );
    await expectLater(read, throwsA(changed));
    // Windows zero and one delivered in order; the changed third window is
    // dropped before delivery and nothing past it is handed out.
    expect(chunks, [
      content.sublist(0, fileWindowBytes),
      content.sublist(fileWindowBytes, 2 * fileWindowBytes),
    ]);
    expect(progress, [0, fileWindowBytes, 2 * fileWindowBytes]);
    expect(host.requestedOffsets.toSet(), contains(2 * fileWindowBytes));
    final counts = <int, int>{};
    for (final offset in host.requestedOffsets) {
      counts[offset] = (counts[offset] ?? 0) + 1;
    }
    expect(counts.values.every((count) => count == 1), isTrue);
    expect(host.errors, isEmpty);
  });
}
