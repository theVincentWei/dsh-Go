/// Reading a file the Session's filesystem can see (deliverables, generated
/// images), wherever the Host runs.
///
/// * `workspaceFiles/stat` (JSON) names the file and its size on every
///   carrier.
/// * Bytes: `workspaceFiles/readBytes` byte windows on every carrier (over
///   HTTP the result is multipart, see binary_response.dart; the remote
///   tunnel delivers it as base64). Should a Host's HTTP answer not decode,
///   the HTTP carrier falls back to the authenticated
///   `GET /api/file?path=<absolute>` route (whole file, capped by the Host's
///   image byte limit, 20 MiB by default).
/// * `officeToPdf/render`: the official Web client's Office preview (the Host
///   converts DOC/DOCX/XLS/XLSX/PPT/PPTX with LibreOffice).
library;

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'carrier.dart';
import 'errors.dart';
import 'json.dart';
import 'perf_probe.dart';
import 'session_api.dart';

/// One regular file as the Host sees it (`workspaceFiles/stat`).
class DshFileStat {
  const DshFileStat({required this.absolutePath, required this.version, this.bytes});

  factory DshFileStat.fromJson(Object? json) {
    final map = asMapOrEmpty(json);
    return DshFileStat(
      absolutePath: asString(map['absolutePath']) ?? '',
      version: asString(map['version']) ?? '',
      bytes: asInt(map['bytes']),
    );
  }

  /// Symlinks resolved, in the Host's execution world.
  final String absolutePath;

  /// Opaque freshness token.
  final String version;

  /// Size, when the backend reports it.
  final int? bytes;
}

/// One `workspaceFiles/readBytes` window answer.
class DshFileWindow {
  const DshFileWindow({required this.data, this.version, this.eof = false});

  /// The bytes at the requested range, fewer only at the end of the file.
  final Uint8List data;

  /// Freshness token observed while reading; null when the Host omits it.
  final String? version;

  /// Whether the Host reported the end of the file inside this window.
  final bool eof;
}

/// Byte window size for paged reads (the Host caps one window at 2 MiB; a
/// smaller ask is always legal).
///
/// 256 KiB on purpose. The pipeline keeps `windows × fileWindowBytes` bytes
/// on the wire and self-tunes `windows` (see [adaptivePipelineWindows]);
/// small windows make that dial turn finely: the estimator's floor of 2
/// windows is 512 KiB — still far above a LAN's ~100 KB bandwidth-delay
/// product — and its heartbeat budget ceiling is 16 windows = exactly
/// [filePipelineMaxInFlightBytes]. At the Host's 2 MiB maximum the same
/// machinery would degenerate (the 4 MiB budget admits just 2 windows, so
/// nothing could ever adapt).
///
/// Small windows are also what killed the 2026-12-15 field sawtooth: the
/// original 2 MiB×4 grid put 8 MiB on the wire, and on a lossy link that
/// backlog drains for tens of seconds — WS pongs and SSH keepalive replies
/// queue behind the window bytes and the peer closes a link that is merely
/// slow ("since the 2 MiB×4 pipeline, downloads keep dropping; before it,
/// they always ran through").
const int fileWindowBytes = 256 * 1024;

/// Warmup grid, in flight until the estimator has samples (ed24ac497's
/// shape: four windows overlap one round trip of latency).
const int filePipelineWindows = 4;

/// Hard ceiling on a pipeline's total in-flight bytes
/// (`windows × fileWindowBytes`): even a bad link drains 4 MiB in ~2 s, far
/// under the 15 s/45 s heartbeat lines, so tunnel heartbeats cannot starve
/// behind the backlog. The 2026-12-15 field sawtooth was 8 MiB in flight
/// doing exactly that — a real disconnect, not a false one.
const int filePipelineMaxInFlightBytes = 4 * 1024 * 1024;

/// The estimator re-aims once per this many delivered windows.
const int _budgetRecheckWindows = 4;

/// 2026-12-16 第五轮观测:每次 reaim 输出一行结构化诊断(tag `[pipeline]`:
/// windows prev→next / rtt / thr / aim / drain / budget / inFlight / 已交付 /
/// 距上次 reaim 的墙钟间隔),窗口计数变化另起一行。纯观测,不动估计器逻辑。
/// print 在 Android 由 Flutter 引擎重定向进 logcat(release 也可 grep),观察
/// 结束由调用方置 false 关掉。
bool filePipelineDiag = true;

void _pipelineDiag(String message) {
  if (filePipelineDiag) print('[pipeline] $message');
}

/// The in-flight window count a read pipeline aims at: the bandwidth-delay
/// product of the observed throughput × RTT with a 1.5× headroom, expressed
/// in windows. Two windows keep ed24ac497's overlap alive on the slowest
/// link; the ceiling is 16 windows and, tighter, the heartbeat byte budget
/// ([filePipelineMaxInFlightBytes] / [windowBytes]) — whatever the network
/// does, the backlog stays inside the budget heartbeats survive.
///
/// The byte budget alone is not enough on a slow link: the RTT sample includes
/// queueing, so BDP-aiming drifts up to the ceiling there too (4 MiB at
/// 0.2 MB/s takes ~20 s to drain). [filePipelineDrainMs] is the real heartbeat
/// safety line: in-flight bytes must drain in at most that long at the observed
/// throughput, so a slow link keeps only the backlog it can clear in time.
/// [adaptivePipelineWindows] 的全量判定:(picked, aim, drainWindows,
/// budgetWindows)。决策逻辑只有这一份,薄壳只取首元——日志与判定不会漂移。
(int, int, int, int) _pipelineWindowsDetailed({
  required double thrBytesPerMs,
  required double rttMs,
  required int windowBytes,
}) {
  if (thrBytesPerMs <= 0 || rttMs <= 0 || windowBytes <= 0) return (filePipelineWindows, 0, 0, 0);
  final aim = (thrBytesPerMs * rttMs * 1.5 / windowBytes).ceil();
  final budgetWindows = filePipelineMaxInFlightBytes ~/ windowBytes;
  final drainWindows = (thrBytesPerMs * filePipelineDrainMs / windowBytes).floor();
  var ceiling = budgetWindows < 16 ? budgetWindows : 16;
  if (drainWindows < ceiling) ceiling = drainWindows;
  const floor = 2;
  if (aim < floor) return (floor, aim, drainWindows, budgetWindows);
  if (aim > ceiling) return (ceiling, aim, drainWindows, budgetWindows);
  return (aim, aim, drainWindows, budgetWindows);
}

int adaptivePipelineWindows({
  required double thrBytesPerMs,
  required double rttMs,
  required int windowBytes,
}) {
  final (picked, _, _, _) = _pipelineWindowsDetailed(
    thrBytesPerMs: thrBytesPerMs,
    rttMs: rttMs,
    windowBytes: windowBytes,
  );
  return picked;
}

/// Longest a pipeline's in-flight backlog may take to drain at the observed
/// throughput before the next window is issued: the tunnel's own idle ping
/// closes a link whose pong is 15 s late, so the backlog is kept well under
/// that (a third), leaving the queued heartbeat reply room to get through.
const int filePipelineDrainMs = 5000;

/// Hysteresis for the estimator: a target within ±1 of [current] is noise —
/// keep the current count; only a bigger swing re-aims. Without this, RTT
/// jitter thrashes the window count every recheck.
int adjustPipelineWindows(int current, int target) {
  if ((target - current).abs() <= 1) return current;
  return target;
}

extension DshFilesApi on DshClient {
  /// `workspaceFiles/stat`: [path] absolute or relative to the Session's
  /// working directory; files outside the workspace are allowed.
  Future<DshFileStat> statFile(String sessionId, String path) async {
    final value = await rpc.call('workspaceFiles/stat', {'workspaceFileScopeId': sessionId, 'path': path});
    return DshFileStat.fromJson(value);
  }

  /// Whether [url] is served by this client's own engine, over HTTP.
  bool isEngineUrl(String url) {
    final carrier = this.carrier;
    return carrier is DshHttpCarrier && carrier.connection.ownUri(url) != null;
  }

  /// The bytes at [url], which [isEngineUrl] accepted, read with the session's
  /// credentials: no redirects, at most [maxBytes].
  Future<Uint8List> readEngineUrl(String url, {required int maxBytes}) async {
    final carrier = this.carrier;
    if (carrier is! DshHttpCarrier) throw ArgumentError.value(url, 'url', 'not this engine');
    final response = await carrier.connection.getBoundedOwn(url, maxBytes: maxBytes, autoUncompress: true);
    if (response.statusCode == 200) return response.body;
    throw DshHttpException(response.statusCode, 'GET ${Uri.parse(url).path}: HTTP ${response.statusCode}');
  }

  /// Whether this client can read raw file bytes at all.
  bool get canReadFileBytes => carrier is DshHttpCarrier || supportsEndpoint('workspaceFiles/readBytes');

  /// Streams a file's bytes to [onChunk], in order; returns the byte count.
  /// Up to [filePipelineWindows] windows are in flight at a time, but chunks
  /// stay strictly ordered: each is consumed, and its progress reported,
  /// before the next is delivered. An asynchronous [onChunk] is awaited; its
  /// failure stops the read.
  ///
  /// [offset] resumes a read from a previously fetched prefix (a persisted
  /// `.part` of the same file version): windows are requested from there and
  /// [onProgress] reports absolute bytes. A resumed read never falls back to
  /// the whole-file route.
  ///
  /// [maxBytes] refuses larger files up front (`workspace-file/too-large`)
  /// when the size is known. [onProgress] gets (received, total?) with
  /// received counted from zero. Failures are [DshRemoteException]s with
  /// `workspace-file/*` codes (`not-found`, `not-allowed`, `too-large`,
  /// `unsupported`), or the carrier's transport errors. A changed non-empty
  /// window version fails locally with `workspace-file/changed` before
  /// delivering that window. Missing versions remain compatible; this check
  /// does not provide an atomic file snapshot.
  Future<int> readFile(
    String sessionId,
    String path, {
    required FutureOr<void> Function(Uint8List chunk) onChunk,
    void Function(int received, int? total)? onProgress,
    int? maxBytes,
    int offset = 0,
  }) async {
    final stat = await statFile(sessionId, path);
    final total = stat.bytes;
    if (maxBytes != null && total != null && total > maxBytes) {
      throw DshRemoteException('workspace-file/too-large', '"$path" is $total bytes (limit $maxBytes)', {
        'path': path,
        'limit': maxBytes,
      });
    }
    onProgress?.call(offset, total);
    if (!supportsEndpoint('workspaceFiles/readBytes')) {
      throw DshRemoteException('workspace-file/unsupported', 'this connection cannot read file bytes', {'path': path});
    }
    var delivered = offset;
    Future<void> sink(Uint8List chunk) async {
      delivered += chunk.length;
      await onChunk(chunk);
    }

    try {
      return await _readWindows(
        sessionId,
        path,
        sink,
        onProgress,
        maxBytes,
        total,
        stat.version.isEmpty ? null : stat.version,
        startOffset: offset,
      );
    } on DshProtocolException {
      // An HTTP answer this client cannot decode: the plain file route, if
      // nothing has been handed out yet. A resumed read has always handed out
      // its prefix, so it never falls back to a whole-file refetch.
      final carrier = this.carrier;
      if (carrier is! DshHttpCarrier || delivered > 0) rethrow;
      final bytes = await _readWhole(carrier, stat.absolutePath.isEmpty ? path : stat.absolutePath, path, maxBytes);
      await onChunk(bytes);
      onProgress?.call(bytes.length, total ?? bytes.length);
      return bytes.length;
    }
  }

  /// `GET /api/file?path=<absolute>` (HTTP carrier only).
  Future<Uint8List> _readWhole(DshHttpCarrier carrier, String absolute, String path, int? maxBytes) async {
    final response = maxBytes == null
        ? await carrier.connection.get('/api/file', query: {'path': absolute}, timeout: const Duration(minutes: 5))
        : await carrier.connection.getBounded(
            '/api/file',
            query: {'path': absolute},
            maxBytes: maxBytes,
            timeout: const Duration(minutes: 5),
          );
    if (response.statusCode == 200) return response.body;
    throw DshRemoteException(
      switch (response.statusCode) {
        404 => 'workspace-file/not-found',
        403 => 'workspace-file/not-allowed',
        413 => 'workspace-file/too-large',
        _ => 'workspace-file/http-${response.statusCode}',
      },
      '/api/file: HTTP ${response.statusCode} ${response.text}'.trim(),
      {'path': path},
    );
  }

  /// Reads a file's windows from [startOffset] with [filePipelineWindows]
  /// readBytes requests in flight: window i asks for
  /// `startOffset + i×fileWindowBytes` (the request grid), while answers are
  /// delivered strictly in offset order — each chunk is awaited before the
  /// next is handed out, and a full-length delivery frees its slot for one
  /// more grid window. An eof or empty answer stops new requests and drains
  /// what is still outstanding. A short answer without eof (a Host paging
  /// smaller windows) breaks the grid strides: the speculative answers no
  /// longer line up with the delivered prefix, so they are dropped unread and
  /// a plain sequential loop finishes the file from the delivered offset —
  /// under any answer pattern no byte is lost or repeated. Version pinning,
  /// the [maxBytes] guard and progress match the sequential loop this
  /// replaces; the first failure in offset order aborts the whole read and is
  /// rethrown, with the remaining in-flight answers discarded, not delivered.
  Future<int> _readWindows(
    String sessionId,
    String path,
    FutureOr<void> Function(Uint8List chunk) onChunk,
    void Function(int received, int? total)? onProgress,
    int? maxBytes,
    int? total,
    String? expectedVersion, {
    int startOffset = 0,
  }) async {
    // 从发窗到交付背压全程占住链路(2026-12-15):应答早已绪、按 offset 交付
    // 在途时流表会瞬时清空,若此时算作空闲,SSH 保活恢复计 miss、WS ping 弹
    // 回 15s——排空期误杀的口子。finally 归还,abort/取消/降级一并覆盖。
    mux.reserveWork();
    try {
      return await _readWindowsLoop(sessionId, path, onChunk, onProgress, maxBytes, total, expectedVersion, startOffset: startOffset);
    } finally {
      mux.releaseWork();
    }
  }

  Future<int> _readWindowsLoop(
    String sessionId,
    String path,
    FutureOr<void> Function(Uint8List chunk) onChunk,
    void Function(int received, int? total)? onProgress,
    int? maxBytes,
    int? total,
    String? expectedVersion, {
    int startOffset = 0,
  }) async {
    var expected = expectedVersion;
    var delivered = startOffset;
    // In-flight answers by grid index; the window at index i asks for
    // startOffset + i×fileWindowBytes and is delivered when its turn comes.
    final inFlight = <int, Future<Object?>>{};
    var issued = 0;
    var delivering = 0;
    // 自适应在途(2026-12-15 第三轮):每个请求天然是一次 RTT 探针(发出→应答
    // 返回),每次交付喂吞吐平均;每 [_budgetRecheckWindows] 窗重算一次窗口数
    // (EMA α=0.3,滞后 ±1 不动),任何网络下总在途都被
    // [filePipelineMaxInFlightBytes] 闸住——带宽用满与心跳不饿死同时成立。
    final issuedAt = <int, Stopwatch>{};
    var windows = filePipelineWindows;
    var rttMs = 0.0;
    // BBR 式 min-RTT(2026-12-16 第五轮真机定案):EMA 把排空期排队算进 RTT
    // (真机 1.7→7.6s,膨胀 100 倍),aim=thr×rtt 变垃圾,窗口 4↔16 锯齿。链路
    // BDP 只认不含排队的最快样本:rttMin = min(样本, rttMin×1.01+1ms),暖身
    // 低并发期样本(≤4 在途,基本不含排队)天然作锚;上漂应对链路真变慢。
    var rttMinMs = 0.0;
    // 吞吐同理:busy-span 单轮样本 300 倍波动(8ms↔2764ms),取最近 5 轮中位数
    // 喂估计器(BDP 与 drain 闸共用),抗离群。
    final thrHistory = <double>[];
    // 吞吐只量「busy span」:本轮第一次交付到最近一次交付之间的实际时长
    // (2026-12-15 第四轮真机修正:旧分母是重置以来的墙钟,把排空等待也算进
    // 去——吞吐被系统性低估,drain 闸随之收 2 窗停等,吞吐更低再收=速率
    // 一路下坠锁死在低速)。thrWatch 只是区间的单调钟,永不在测量中途归零。
    final thrWatch = Stopwatch()..start();
    var thrBytes = 0;
    int? thrFirstUs;
    int? thrLastUs;

    Future<Object?> requestWindow(int index) {
      issuedAt[index] = Stopwatch()..start();
      return rpc.call('workspaceFiles/readBytes', {
        'workspaceFileScopeId': sessionId,
        'path': path,
        'options': {
          'range': {'offset': startOffset + index * fileWindowBytes, 'length': fileWindowBytes},
        },
      });
    }

    /// Re-aims [windows] from the samples gathered since the last aim.
    /// Keeps the current count until both estimators have data, and moves
    /// only when the target differs by more than ±1 (RTT jitter must not
    /// thrash the window count).
    var lastReaimUs = 0;

    void reaimWindows() {
      // 只在真正无样本时让路(Bug 2):时间分母 max(…,1) 防除零;分子分母
      // 同窗口——都是首末交付之间的量。
      final first = thrFirstUs;
      final last = thrLastUs;
      if (rttMs <= 0 || first == null || last == null) return;
      final nowUs = thrWatch.elapsedMicroseconds;
      final gapMs = ((nowUs - lastReaimUs) / 1000.0).toStringAsFixed(0);
      final busyMs = ((last - first) / 1000.0).clamp(1.0, double.infinity);
      final thrBytesPerMs = thrBytes / busyMs;
      thrHistory.add(thrBytesPerMs);
      if (thrHistory.length > 5) thrHistory.removeAt(0);
      final thrMedian = [...thrHistory]..sort();
      final thrMed = thrMedian[thrMedian.length ~/ 2];
      final (picked, aim, drainWindows, budgetWindows) = _pipelineWindowsDetailed(
        thrBytesPerMs: thrMed,
        // BDP 只认不含排队的最快样本(第五轮定案):EMA 仅留作观测对照。
        rttMs: rttMinMs,
        windowBytes: fileWindowBytes,
      );
      thrBytes = 0;
      thrFirstUs = null;
      thrLastUs = null;
      final prev = windows;
      windows = adjustPipelineWindows(prev, picked);
      if (filePipelineDiag) {
        // 纯观测行:rtt 含排队(EMA,仅对照),rttMin 为判定输入;thr 为本轮
        // busy-span 原值(仅对照),thrMed 为 5 轮中位数(判定输入);gap 是距上
        // 次 reaim 的墙钟间隔——停顿期无交付无 reaim,gap 即停顿时长。
        _pipelineDiag(
          'reaim w=$prev→$windows aim=$aim drain=$drainWindows budget=$budgetWindows '
          'rtt=${rttMs.toStringAsFixed(1)}ms rttMin=${rttMinMs.toStringAsFixed(1)}ms '
          'thr=${thrBytesPerMs.toStringAsFixed(0)}B/ms thrMed=${thrMed.toStringAsFixed(0)}B/ms '
          'busy=${busyMs.toStringAsFixed(1)}ms gap=${gapMs}ms inFlight=${inFlight.length} delivered=$delivered',
        );
        if (windows != prev) {
          _pipelineDiag('windows $prev→$windows (aim=$aim drain=$drainWindows budget=$budgetWindows gap=${gapMs}ms)');
        }
      }
      lastReaimUs = nowUs;
    }

    /// Settles every answer still in flight from [from] on, without
    /// delivering it: a dropped speculative window's failure is not this
    /// read's failure.
    Future<void> drainInFlight(int from) async {
      final dropped = [
        for (final MapEntry(:key, :value) in inFlight.entries)
          if (key >= from) value,
      ];
      inFlight.removeWhere((index, _) => index >= from);
      issuedAt.removeWhere((index, _) => index >= from);
      for (final future in dropped) {
        try {
          await future;
        } on Object {
          // Discarded together with its answer.
        }
      }
    }

    /// Detaches the answers still in flight from [from] on: an abort rethrows
    /// immediately instead of waiting on dropped speculative windows.
    void dropInFlight(int from) {
      for (final MapEntry(:key, :value) in inFlight.entries) {
        if (key >= from) value.ignore();
      }
      inFlight.removeWhere((index, _) => index >= from);
      issuedAt.removeWhere((index, _) => index >= from);
    }

    try {
      // Fill the pipeline: the first grid is pre-issued before any answer.
      while (inFlight.length < filePipelineWindows) {
        inFlight[issued] = requestWindow(issued);
        issued += 1;
      }
      while (true) {
        final value = asMapOrEmpty(await inFlight.remove(delivering)!);
        final rttSample = issuedAt.remove(delivering);
        delivering += 1;
        final version = asString(value['version']);
        if (version != null && version.isNotEmpty) {
          if (expected != null && version != expected) {
            throw DshRemoteException('workspace-file/changed', '"$path" changed while reading', {'path': path});
          }
          expected ??= version;
        }
        final data = _bytesOf(value['data']);
        final end = delivered + data.length;
        if (maxBytes != null && end > maxBytes) {
          throw DshRemoteException('workspace-file/too-large', '"$path" exceeds $maxBytes bytes', {
            'path': path,
            'limit': maxBytes,
          });
        }
        if (data.isNotEmpty) await onChunk(data);
        delivered = end;
        // 刚走完一次「发出→应答」往返:喂两个估计器。
        if (rttSample != null) {
          final sample = rttSample.elapsedMicroseconds / 1000.0;
          rttMs = rttMs <= 0 ? sample : rttMs * 0.7 + sample * 0.3;
          final drifted = rttMinMs * 1.01 + 1.0;
          rttMinMs = rttMinMs <= 0 ? sample : (sample < drifted ? sample : drifted);
        }
        thrBytes += data.length;
        // 交付即喂时钟:本轮首末交付之间才是吞吐的真实分母(Bug 1)。
        final nowUs = thrWatch.elapsedMicroseconds;
        thrFirstUs ??= nowUs;
        thrLastUs = nowUs;
        onProgress?.call(delivered, asInt(value['bytes']) ?? total);
        if (value['eof'] == true || data.isEmpty) {
          await drainInFlight(delivering);
          return delivered;
        }
        if (data.length < fileWindowBytes) {
          await drainInFlight(delivering);
          break;
        }
        // 每轮重查窗后把在途补到当前目标数(交付减一、补位回满,目标上调时
        // 一次补足——只补一的会在批次到达节奏下永远爬不上去)。
        if (delivering % _budgetRecheckWindows == 0) reaimWindows();
        while (inFlight.length < windows) {
          inFlight[issued] = requestWindow(issued);
          issued += 1;
        }
      }
    } on Object {
      dropInFlight(delivering);
      rethrow;
    }

    // The grid strides broke (a short window mid-file): finish sequentially.
    var offset = delivered;
    while (true) {
      final value = asMapOrEmpty(
        await rpc.call('workspaceFiles/readBytes', {
          'workspaceFileScopeId': sessionId,
          'path': path,
          'options': {
            'range': {'offset': offset, 'length': fileWindowBytes},
          },
        }),
      );
      final version = asString(value['version']);
      if (version != null && version.isNotEmpty) {
        if (expected != null && version != expected) {
          throw DshRemoteException('workspace-file/changed', '"$path" changed while reading', {'path': path});
        }
        expected ??= version;
      }
      final data = _bytesOf(value['data']);
      offset += data.length;
      if (maxBytes != null && offset > maxBytes) {
        throw DshRemoteException('workspace-file/too-large', '"$path" exceeds $maxBytes bytes', {
          'path': path,
          'limit': maxBytes,
        });
      }
      if (data.isNotEmpty) await onChunk(data);
      onProgress?.call(offset, asInt(value['bytes']) ?? total);
      if (value['eof'] == true || data.isEmpty) return offset;
    }
  }

  /// `officeToPdf/render`: the Host converts an Office file
  /// (DOC/DOCX/XLS/XLSX/PPT/PPTX) to PDF for a foreground preview; returns
  /// the PDF and the fonts the document wanted but the Host lacks.
  Future<({Uint8List pdf, List<String> missingFonts})> renderOfficePdf(String sessionId, String path) async {
    if (!supportsEndpoint('officeToPdf/render')) {
      throw DshRemoteException('workspace-file/unsupported', 'this connection cannot convert Office files', {
        'path': path,
      });
    }
    final value = asMapOrEmpty(
      await rpc.call('officeToPdf/render', {
        'workspaceFileScopeId': sessionId,
        'path': path,
        'priority': 'foreground',
      }, const Duration(minutes: 3)),
    );
    return (
      pdf: _bytesOf(value['data']),
      missingFonts: [for (final font in asListOrEmpty(value['missingFonts'])) ?asString(font)],
    );
  }

  /// The whole file in memory (small files: thumbnails, previews).
  Future<Uint8List> readFileBytes(String sessionId, String path, {int? maxBytes}) async {
    final builder = BytesBuilder(copy: false);
    await readFile(sessionId, path, onChunk: builder.add, maxBytes: maxBytes);
    return builder.takeBytes();
  }

  /// One byte window (`workspaceFiles/readBytes`): exactly the bytes at
  /// [offset]…+[length], fewer only at the end of the file. Unlike [readFile]
  /// this neither loops to the end nor follows the file's version; a caller
  /// that spans several windows checks [DshFileWindow.version] itself.
  Future<DshFileWindow> readWindow(
    String sessionId,
    String path, {
    required int offset,
    required int length,
  }) async {
    final value = asMapOrEmpty(
      await rpc.call('workspaceFiles/readBytes', {
        'workspaceFileScopeId': sessionId,
        'path': path,
        'options': {
          'range': {'offset': offset, 'length': length},
        },
      }),
    );
    return DshFileWindow(data: _bytesOf(value['data']), version: asString(value['version']), eof: value['eof'] == true);
  }
}

/// Binary `data`: bytes over HTTP (multipart), base64 over the remote
/// tunnel, a JSON byte array from a test double.
Uint8List _bytesOf(Object? data) {
  if (data is Uint8List) return data;
  if (data is String) {
    if (perfProbe) {
      final stopwatch = Stopwatch()..start();
      final bytes = base64Decode(data);
      stopwatch.stop();
      ClientPerfProbe.noteBase64(stopwatch.elapsedMicroseconds, data.length);
      return bytes;
    }
    return base64Decode(data);
  }
  if (data is List) return Uint8List.fromList([for (final b in data) asInt(b) ?? 0]);
  return Uint8List(0);
}
