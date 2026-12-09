import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:dsh_app/media/video_stream_server.dart';
import 'package:flutter_test/flutter_test.dart';

class _CountingSource implements VideoByteSource {
  _CountingSource(this._data, {this.type = 'video/mp4', this.delay = Duration.zero});

  final Uint8List _data;
  final String type;
  final Duration delay;
  final List<(int, int)> calls = [];

  @override
  String get contentType => type;

  @override
  String get displayName => 'movie.mp4';

  @override
  Future<int> totalBytes() async => _data.length;

  @override
  Future<Uint8List> window(int offset, int length) async {
    final end = min(offset + length, _data.length);
    calls.add((offset, end));
    if (delay > Duration.zero) await Future<void>.delayed(delay);
    return Uint8List.sublistView(_data, offset, end);
  }

  Uint8List slice(int start, int end) => Uint8List.sublistView(_data, start, end);
}

/// A source whose windows can be held mid-flight until released (gates) or
/// made to fail, so the tests can prove the prefetch pipeline really has
/// several round-trips in the air at once and really stops at a failed
/// window instead of stepping over the hole.
class _GatedSource implements VideoByteSource {
  _GatedSource(this._data, {Set<int> hang = const {}, Set<int> fail = const {}})
      : _hang = Set<int>.of(hang),
        _fail = Set<int>.of(fail);

  final Uint8List _data;
  final Set<int> _hang; // 窗号:抓在闸门后,直到 release 才回答。
  final Set<int> _fail; // 窗号:直接以错误作答。
  final List<int> requested = []; // 到达顺序记录的窗号。
  final Map<int, Completer<void>> _gates = {};

  @override
  String get contentType => 'video/mp4';

  @override
  String get displayName => 'gated.mp4';

  @override
  Future<int> totalBytes() async => _data.length;

  int count(int window) => requested.where((index) => index == window).length;

  /// Lets a held window's fetch answer; a no-op when it is not held.
  void release(int window) => _gates.remove(window)?.complete();

  /// Test-teardown safety net: no gate left holding a fetch forever.
  void releaseAll() {
    for (final gate in _gates.values) {
      gate.complete();
    }
    _gates.clear();
  }

  void clearFail(int window) => _fail.remove(window);

  @override
  Future<Uint8List> window(int offset, int length) async {
    final index = offset ~/ videoStreamWindowBytes;
    requested.add(index);
    if (_hang.contains(index)) {
      final gate = Completer<void>();
      _gates[index] = gate;
      await gate.future;
      _gates.remove(index);
    }
    if (_fail.contains(index)) throw StateError('window $index unavailable');
    final end = min(offset + length, _data.length);
    return Uint8List.sublistView(_data, offset, end);
  }
}

void main() {
  final data = Uint8List.fromList([
    for (var i = 0; i < 2 * 1024 * 1024 + 17; i++) i % 251,
  ]);
  late VideoStreamServer server;
  late VideoStreamSession session;
  _GatedSource? gated;

  setUp(() async {
    server = VideoStreamServer();
    session = await server.openStream(source: _CountingSource(data));
    expect(session.url.host, '127.0.0.1');
    expect(session.url.pathSegments.first, 'v');
  });

  tearDown(() async {
    gated?.releaseAll();
    gated = null;
    await server.shutdown();
  });

  Future<HttpClientResponse> get(Uri url, {String? range}) async {
    final client = HttpClient();
    final request = await client.getUrl(url);
    if (range != null) request.headers.set(HttpHeaders.rangeHeader, range);
    final response = await request.close();
    client.close();
    return response;
  }

  Future<Uint8List> drain(HttpClientResponse response) async {
    final builder = BytesBuilder(copy: false);
    await for (final chunk in response) {
      builder.add(chunk);
    }
    return builder.takeBytes();
  }

  test('a loopback URL is served for the registered session only', () async {
    final foreign = Uri.parse(session.url.toString().replaceFirst('/v/', '/v/deadbeef'));
    final response = await get(foreign);
    expect(response.statusCode, 404);
    final missing = Uri.parse('http://${session.url.host}:${session.url.port}/nowhere');
    expect((await get(missing)).statusCode, 404);
  });

  test('an open-ended range streams the full remainder in one response', () async {
    final response = await get(session.url, range: 'bytes=0-');
    expect(response.statusCode, 206);
    expect(response.headers.value(HttpHeaders.acceptRangesHeader), 'bytes');
    expect(response.headers.value(HttpHeaders.contentRangeHeader), 'bytes 0-${data.length - 1}/${data.length}');
    final body = await drain(response);
    expect(body.length, data.length);
    expect(body, data);
  });

  test('a request without a range header behaves like bytes=0-', () async {
    final response = await get(session.url);
    expect(response.statusCode, 206);
    expect(response.headers.value(HttpHeaders.contentRangeHeader), 'bytes 0-${data.length - 1}/${data.length}');
    expect(await drain(response), data);
  });

  test('an explicit range straddling window boundaries is exact', () async {
    const start = 1024 * 1024 - 6;
    const end = 1024 * 1024 + 6;
    final response = await get(session.url, range: 'bytes=$start-$end');
    expect(response.statusCode, 206);
    expect(response.headers.value(HttpHeaders.contentRangeHeader), 'bytes $start-$end/${data.length}');
    final body = await drain(response);
    expect(body.length, end - start + 1);
    expect(body, data.sublist(start, end + 1));
  });

  test('a suffix range reads the tail', () async {
    final response = await get(session.url, range: 'bytes=-5');
    expect(response.statusCode, 206);
    expect(response.headers.value(HttpHeaders.contentRangeHeader), 'bytes ${data.length - 5}-${data.length - 1}/${data.length}');
    expect(await drain(response), data.sublist(data.length - 5));
  });

  test('an end past EOF clamps to the file', () async {
    final response = await get(session.url, range: 'bytes=${data.length - 10}-999999999');
    expect(response.statusCode, 206);
    expect(response.headers.value(HttpHeaders.contentRangeHeader), 'bytes ${data.length - 10}-${data.length - 1}/${data.length}');
    final body = await drain(response);
    expect(body.length, 10);
    expect(body, data.sublist(data.length - 10));
  });

  test('unsatisfiable and foreign ranges answer 416 with the real extent', () async {
    final response = await get(session.url, range: 'bytes=${data.length}-');
    expect(response.statusCode, 416);
    expect(response.headers.value(HttpHeaders.contentRangeHeader), 'bytes */${data.length}');
    expect((await get(session.url, range: 'bytes=-0')).statusCode, 416);
  });

  test('cached windows serve repeat ranges without new source reads', () async {
    final source = _CountingSource(data);
    final local = await server.openStream(source: source);
    await drain(await get(local.url, range: 'bytes=0-999'));
    await drain(await get(local.url, range: 'bytes=0-999'));
    expect(source.calls.where((call) => call.$1 == 0).length, 1, reason: 'window 0 was fetched exactly once');
  });

  test('serving prefetches ahead so sequential playback stays warm', () async {
    final big = Uint8List.fromList([
      for (var i = 0; i < 8 * 1024 * 1024; i++) i % 251,
    ]);
    final source = _CountingSource(big);
    final local = await server.openStream(source: source);
    await drain(await get(local.url, range: 'bytes=0-999999'));
    // The whole 8 MiB file fits inside the prefetch horizon (12 MiB ahead of
    // the served position): every window lands warm after the response.
    final deadline = DateTime.now().add(const Duration(seconds: 3));
    while (source.calls.length < 8 && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(source.calls.length, greaterThanOrEqualTo(8));
    final offsets = source.calls.map((call) => call.$1).toList();
    expect(offsets.take(2), [0, 1024 * 1024]);
  });

  test('closing the session releases its URL', () async {
    await session.close();
    expect((await get(session.url, range: 'bytes=0-1')).statusCode, 404);
  });

  test('a disposed session stops serving mid-response quietly', () async {
    final source = _CountingSource(data, delay: const Duration(milliseconds: 30));
    final local = await server.openStream(source: source);
    final client = HttpClient();
    final request = await client.getUrl(local.url);
    request.headers.set(HttpHeaders.rangeHeader, 'bytes=0-');
    final response = await request.close();
    await server.close(local.url);
    // 会话被丢弃:整段余量响应提前收线,客户端拿到半截内容是预期,服务端不崩。
    try {
      await drain(response);
    } on Object {
      // Client-side truncated response: expected after disposal.
    }
    client.close();
  });

  test('content type comes from the source', () async {
    final local = await server.openStream(source: _CountingSource(data, type: 'video/webm'));
    final response = await get(local.url, range: 'bytes=0-1');
    expect(response.headers.contentType?.mimeType, 'video/webm');
    await drain(response);
  });

  test('the buffer snapshot reports the fetched frontier', () async {
    final local = await server.openStream(source: _CountingSource(data));
    expect(server.bufferedSnapshot(local.url), isNull, reason: '第一次服务前连大小都未知');
    await drain(await get(local.url, range: 'bytes=0-999'));
    final snapshot = server.bufferedSnapshot(local.url);
    expect(snapshot, isNotNull);
    final (frontier, total) = snapshot!;
    expect(total, data.length);
    expect(frontier, greaterThanOrEqualTo(1000));
    expect(frontier, lessThanOrEqualTo(data.length));
    // 预取会把前沿推到整段文件(本夹具 2MiB+17 在 12MiB 预取窗内)。
    final deadline = DateTime.now().add(const Duration(seconds: 3));
    while ((server.bufferedSnapshot(local.url)?.$1 ?? 0) < data.length && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(server.bufferedSnapshot(local.url)?.$1, data.length, reason: '前沿不因缓存淘汰而回缩');
    await local.close();
    expect(server.bufferedSnapshot(local.url), isNull, reason: '会话收线后不再报缓冲');
  });

  test('prefetch keeps several windows in flight at once', () async {
    final big = Uint8List.fromList([
      for (var i = 0; i < 8 * 1024 * 1024; i++) i % 251,
    ]);
    final source = _GatedSource(big, hang: {1});
    gated = source;
    final local = await server.openStream(source: source);
    final client = HttpClient();
    final request = await client.getUrl(local.url);
    request.headers.set(HttpHeaders.rangeHeader, 'bytes=0-0');
    final response = await request.close();
    // 服务路径先答窗 0(不设闸),预取批把窗 1..3 一起放上线,窗 1 抓在闸门后。
    await until(
      () => source.count(1) == 1,
      reason: '预取批已发出窗 1 的请求',
    );
    // 串行实现里窗 1 不回答就永远不会发窗 2/3;此刻它们已在途,证明批内并发。
    expect(source.count(2), 1, reason: '窗 1 未回答时窗 2 的请求已在途');
    expect(source.count(3), 1, reason: '窗 1 未回答时窗 3 的请求已在途');
    source.release(1);
    await until(
      () => (server.bufferedSnapshot(local.url)?.$1 ?? 0) >= 3 * 1024 * 1024,
      reason: '放行后窗 2/3 的数据落进缓存,前沿过 3MiB',
    );
    expect((await drain(response)).length, 1);
    client.close();
    await local.close();
  });

  test('a failed window stops prefetch short and is retried by the next pass', () async {
    final big = Uint8List.fromList([
      for (var i = 0; i < 5 * 1024 * 1024 + 512 * 1024; i++) i % 251,
    ]);
    final source = _GatedSource(big, fail: {2});
    final local = await server.openStream(source: source);
    // 第一轮:窗 2 失败。同批窗 3 照样落缓存(前沿跟着缓存走,不卡在推进点)。
    await drain(await get(local.url, range: 'bytes=0-0'));
    await until(
      () => source.count(3) == 1,
      reason: '失败的窗 2 不拖累同批窗 3 一起在途',
    );
    final firstAttempts = source.count(2);
    expect(firstAttempts, greaterThanOrEqualTo(1), reason: '窗 2 首攻失败(并发预取调用会各发一次,安静停住)');
    await until(
      () => (server.bufferedSnapshot(local.url)?.$1 ?? 0) >= 4 * 1024 * 1024,
      reason: '前沿跟着缓存走:窗 3 成功落缓存后过 4MiB',
    );
    // 第二轮:预取从失败窗重新开始。若推进点错误越过了窗 2,新一轮就从
    // 它之后起步,窗 2 永不再被请求——计数不再增长,下面的 until 会超时。
    await drain(await get(local.url, range: 'bytes=0-0'));
    await until(
      () => source.count(2) > firstAttempts,
      reason: '下一轮预取重试了失败窗:推进点没有越过它',
    );
    // 第三轮:修好窗 2,预取一路推到文件尾。
    source.clearFail(2);
    await drain(await get(local.url, range: 'bytes=0-0'));
    await until(
      () => (server.bufferedSnapshot(local.url)?.$1 ?? 0) >= big.length,
      reason: '窗 2 修好后预取推到文件尾',
    );
    expect(source.count(0), 1, reason: '已缓存的窗不重复拉');
    expect(source.count(1), 1, reason: '已缓存的窗不重复拉');
    expect(server.bufferedSnapshot(local.url)?.$1, big.length, reason: '全文件就位');
    await local.close();
  });
}

/// Polls until [ready] holds, failing the test with [reason] past [limit].
Future<void> until(bool Function() ready, {String? reason, Duration limit = const Duration(seconds: 3)}) async {
  final deadline = DateTime.now().add(limit);
  while (!ready() && DateTime.now().isBefore(deadline)) {
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
  expect(ready(), isTrue, reason: reason);
}
