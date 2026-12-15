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

  // 2026-12-15 用户现场实锤:2MiB×4=8MiB 在途在弱网 TCP 重传期排空可达数十秒,
  // 同一条 SSH 隧道上的 WS pong / SSH keepalive reply 排在字节队尾被真饿死,
  // 对端按 ping 无 pong 判死关链——「一波下载→停一阵→下一波」的锯齿。窗口
  // 收紧到 256KiB 后总在途 1MiB,好网 ~0.05s / 烂网 ~2s 排空完,任何心跳线
  // (15s/45s)都饿不死。本用例钉住总在途预算:谁把窗口/深度调回去,这条先红。
  test('the in-flight byte budget stays inside the heartbeat drain bound', () {
    expect(
      fileWindowBytes * filePipelineWindows,
      lessThanOrEqualTo(1 * 1024 * 1024),
      reason: '总在途 ≤1MiB:弱网排空 ≤~2s,心跳回复排在字节队尾不可能饿死过 15s/45s 心跳线'
          '(2026-12-15 现场:8MiB 在途饿死心跳=真断连锯齿;局域网 BDP≈100KB,1MiB 在途吞吐零损失)',
    );
    expect(
      fileWindowBytes,
      lessThanOrEqualTo(2 * 1024 * 1024),
      reason: 'Host 单窗上限 2MiB,256KiB 合法',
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
