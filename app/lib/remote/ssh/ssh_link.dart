import 'dart:async';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;

import '../../l10n/l10n.dart';
import '../../notify/apphub_base.dart' show kAppHubRemotePort, resetAppHubBase;
import '../link_status.dart';
import 'remote_bootstrap.dart';
import 'remote_shell.dart';
import 'ssh_host_config.dart';
import 'ssh_transport.dart';
import 'ssh_tunnel.dart';

/// What the person is asked on first contact with a host.
class HostKeyPrompt {
  const HostKeyPrompt({required this.hostName, required this.address, required this.key});

  final String hostName;
  final String address;
  final PresentedHostKey key;
}

/// Shows the "trust this host?" question; true to pin and continue.
typedef HostKeyPrompter = Future<bool> Function(HostKeyPrompt prompt);

/// Persists a newly trusted key for the host.
typedef HostKeyPinner = Future<void> Function(PresentedHostKey key);

/// Logs in to the `dsh web` behind the tunnel.
typedef DshClientConnector = Future<DshClient> Function({
  required Uri baseUri,
  required String token,
  required String hostHeader,
});

Future<DshClient> _defaultConnector({required Uri baseUri, required String token, required String hostHeader}) =>
    DshClient.connect(baseUri: baseUri, token: token, hostHeader: hostHeader);

/// Waits for the `dsh web` behind the tunnel to actually answer HTTP.
typedef DshReadyWait = Future<void> Function(Uri baseUri, String hostHeader);

/// The bootstrap reads a pid and a log line, and the tunnel probe only opens
/// a TCP connection — none of that means the remote app is ready to answer
/// requests. The first `login` GET would otherwise sit in that gap until the
/// 120 s request timeout while the progress card stays on 「登录」 ("stuck at
/// the last step"). Poll the health door first; `unauthorized` passes through,
/// because a rejected token is exactly what the login step (and its
/// restart-on-401 path) exists to handle.
Future<void> waitForRemoteDshReady(
  DshConnection connection, {
  Duration budget = const Duration(seconds: 30),
  Duration probeTimeout = const Duration(seconds: 5),
  Duration interval = const Duration(milliseconds: 800),
}) async {
  final deadline = DateTime.now().add(budget);
  while (true) {
    final health = await connection.checkHealth(timeout: probeTimeout);
    if (health != DshHealth.unreachable) return;
    if (DateTime.now().isAfter(deadline)) {
      throw HostLinkError(
        HostLinkErrorKind.dshTimeout,
        appL10n.remoteErrDshStartTimeout,
        detail: 'GET / stayed unreachable for ${budget.inSeconds}s behind the tunnel',
        retryable: true,
      );
    }
    await Future<void>.delayed(interval);
  }
}

/// Production ready-wait. Opt-in at the call sites so the many orchestration
/// tests (fake connectors, no HTTP behind the tunnel) keep their step flow.
Future<void> remoteDshReadyWait(
  Uri baseUri,
  String hostHeader, {
  Duration budget = const Duration(seconds: 30),
  Duration probeTimeout = const Duration(seconds: 5),
}) {
  final connection = DshConnection(baseUri, hostHeader: hostHeader);
  return waitForRemoteDshReady(connection, budget: budget, probeTimeout: probeTimeout)
      .whenComplete(() => connection.close());
}

/// No-op for tests that inject a fake connector and have no HTTP behind the
/// tunnel.
Future<void> _noWaitReady(Uri baseUri, String hostHeader) async {}

/// Trust-on-first-use check against the pinned fingerprint.
enum HostKeyVerdict { trusted, unknown, mismatch }

HostKeyVerdict checkHostKey(SshHostConfig config, PresentedHostKey key) {
  final pinned = config.hostKeyFingerprint;
  if (pinned == null || pinned.isEmpty) return HostKeyVerdict.unknown;
  return pinned == key.fingerprint ? HostKeyVerdict.trusted : HostKeyVerdict.mismatch;
}

HostLinkError hostKeyMismatchError(SshHostConfig config, PresentedHostKey key) => HostLinkError(
  HostLinkErrorKind.hostKeyMismatch,
  appL10n.remoteErrFingerprintChanged,
  detail: appL10n.remoteHostKeyMismatchDetail(config.hostKeyFingerprint.toString(), key.fingerprint, key.shortType),
);

/// SSH remote host: connect → verify host key → start/reuse `dsh web` →
/// local forward → DshClient login; then keepalive and reconnect.
///
/// Mirrors dsh-tauri's SSH plugin flow (`bootstrap.utils.ts`, `transport.ts`):
/// the remote server binds 127.0.0.1 only, the token comes from its log, and
/// the client presents `Host: 127.0.0.1:<remote port>` so DSH's Host fence
/// accepts requests that arrive through the tunnel.
class SshHostLink implements HostLink {
  SshHostLink({
    required this._config,
    required this._loadSecrets,
    this.promptHostKey,
    this.pinHostKey,
    SshTunnel? tunnel,
    SshTransportFactory? transportFactory,
    DshClientConnector? connectClient,
    DshReadyWait? waitReady,
    Stream<void>? kicks,
    Backoff? backoff,
    this.remoteEnvironment = const {},
    this.keepAliveInterval = const Duration(seconds: 15),
    // 20s(原 10s):Wi-Fi 闪断下 keepalive 迟到几秒不再计入 miss,误杀需
    // 两次连续 ≥20s 完全无响应;真死最坏 ~45s,重连自动进行。
    this.keepAliveTimeout = const Duration(seconds: 20),
    this.tunnelProbeTimeout = const Duration(seconds: 10),
    this.appHubReprobeInterval = const Duration(seconds: 45),
    this.retryFirstOpen = true,
    int? appHubLocalPort,
  }) : _tunnel = tunnel ??
           // A caller that names a transport factory runs the tunnel engine
           // in-process (tests with a fake server); without one, production
           // gets the engine in its own isolate, off the UI thread.
           (transportFactory != null
               ? LocalSshTunnel(
                   SshTunnelEngine(transportFactory: transportFactory, probeTimeout: tunnelProbeTimeout),
                 )
               : IsolateSshTunnel()),
       _connectClient = connectClient ?? _defaultConnector,
       _waitReady = waitReady ?? _noWaitReady,
       // 退避不封顶(null = 永远重试,间隔 30s 封顶):主机卡死/离线一旦超过
       // 原 8 次预算(约 2-4 分钟),链路就永久躺平,只能杀 App 重连——主机
       // 恢复后永远等不到。非重试错误(密码/主机钥匙)仍走 _fail 停下等人。
       _backoff = backoff ?? Backoff(maxAttempts: null),
       // 小程序硬编码 127.0.0.1:7610(网关是后端唯一对外口),真机侧转发必须
       // 绑同一个固定口;测试注入别的口,免得占用真 7610。
       _appHubLocalPort = appHubLocalPort ?? kAppHubRemotePort {
    _kickSub = kicks?.listen((_) => kick());
    _lostSub = _tunnel.lost.listen((_) {
      if (_closed || _recovering) return;
      if (_status.phase != HostLinkPhase.connected) return;
      _lost(
        HostLinkError(
          HostLinkErrorKind.unreachable,
          appL10n.remoteErrSshDisconnected,
          retryable: true,
          // 上游同语义:transport 结束时上报诊断码(诊断包保留连接阶段历史);
          // 本地架构里 transport 结束 = tunnel 引擎的 lost 事件。
          diagnosticCode: HostLinkDiagnosticCode.sshTransportEnded,
        ),
      );
    });
  }

  SshHostConfig _config;
  final Future<SshSecrets> Function() _loadSecrets;
  final HostKeyPrompter? promptHostKey;
  final HostKeyPinner? pinHostKey;

  /// Where dartssh2 and the forward listener run. Production spawns them in
  /// their own isolate (SSH crypto must not compete with frame rendering);
  /// tests inject [LocalSshTunnel] with a fake transport factory.
  final SshTunnel _tunnel;
  final DshClientConnector _connectClient;
  final DshReadyWait _waitReady;
  final Backoff _backoff;

  /// 本地绑死的 AppHub 转发口(默认 = kAppHubRemotePort):小程序硬编码
  /// `http://127.0.0.1:7610`,与仿真器 adb reverse tcp:7610 同款语义。
  final int _appHubLocalPort;

  /// AppHub 周期补探间隔(默认 45s):建链探测只在链路建立那一刻跑一次,
  /// 「货架后起」的主机(新机冷启动:App 先连、`wanqi service start` 后到)
  /// 靠 keepalive tick 按此间隔补探把转发补上。补到即停;本地口被占即弃
  /// (首占为主,别家监听继续答),不无限撞墙。
  final Duration appHubReprobeInterval;
  bool _appHubForwardLive = false;
  bool _appHubForwardAbandoned = false;
  DateTime? _lastAppHubAttempt;
  final Map<String, String> remoteEnvironment;
  final Duration keepAliveInterval;
  final Duration keepAliveTimeout;

  /// Bounds the initial probe and subsequent forwarded channel opens.
  final Duration tunnelProbeTimeout;

  /// False for "测试连接": report the first failure instead of retrying.
  final bool retryFirstOpen;

  // 异步派发(默认):曾用 sync:true,_statuses.add 会在 RemoteConnectionController
  // 的 provider build 期间同步打断 StreamProvider<HostLinkStatus>,riverpod debug
  // 断言直接炸掉轮询/通知链路(仿真器冷启动必现)。异步派发把通知推迟到 microtask,
  // _status 同步字段不受影响(retry() 等读的是它)。
  final _statuses = StreamController<HostLinkStatus>.broadcast();
  final _clients = StreamController<DshClient>.broadcast();
  final _delay = InterruptibleDelay();
  StreamSubscription<void>? _kickSub;
  StreamSubscription<void>? _lostSub;
  StreamSubscription<DshConnectionState>? _muxSub;
  HostLinkStatus _status = HostLinkStatus.idle;

  RemoteDshEndpoint? _endpoint;
  DshClient? _client;
  Future<DshClient>? _opening;
  Timer? _keepAlive;
  int _missedPings = 0;
  bool _closed = false;
  bool _recovering = false;
  bool _needsRelogin = false;
  bool _forceRestart = false;

  SshHostConfig get config => _config;

  /// Takes a rename, a new working directory or a re-pinned key without
  /// touching the SSH session (a new address or login needs a new link).
  void updateConfig(SshHostConfig next) {
    _config = _config.copyWith(
      name: next.name,
      workingDirectory: () => next.workingDirectory,
      hostKeyType: () => next.hostKeyType,
      hostKeyFingerprint: () => next.hostKeyFingerprint,
    );
  }

  RemoteDshEndpoint? get endpoint => _endpoint;

  /// The local forward port (null before the first tunnel).
  int? get localPort => _tunnel.localPort;

  /// Configured working directory with `~` resolved on the remote.
  String? get resolvedWorkingDirectory => RemoteDshBootstrap.absolutePath(_config.workingDirectory, _endpoint?.home);

  @override
  HostLinkStatus get status => _status;

  @override
  DshClient? get currentClient => _status.isConnected ? _client : null;

  @override
  Stream<HostLinkStatus> get statuses => _statuses.stream;

  @override
  Stream<DshClient> get clients => _clients.stream;

  void _emit(HostLinkStatus next) {
    if (_closed && next.phase != HostLinkPhase.idle) return;
    _status = next;
    _statuses.add(next);
  }

  @override
  Future<DshClient> open() {
    if (_closed) return Future.error(StateError('link closed'));
    final client = _client;
    if (client != null && _status.isConnected) return Future.value(client);
    return _opening ??= _openFirst().whenComplete(() => _opening = null);
  }

  Future<DshClient> _openFirst() async {
    _backoff.reset();
    _emit(const HostLinkStatus(HostLinkPhase.connecting, step: HostLinkStep.connect));
    try {
      return await _connectOnce();
    } on HostLinkError catch (e) {
      if (!e.retryable || !retryFirstOpen) {
        _fail(e);
        rethrow;
      }
      return _recover(e);
    } catch (e) {
      final error = HostLinkError(
        HostLinkErrorKind.other,
        appL10n.commonConnectionFailed,
        detail: '$e',
        retryable: true,
      );
      if (!retryFirstOpen) {
        _fail(error);
        throw error;
      }
      return _recover(error);
    }
  }

  void _fail(HostLinkError error) {
    _teardownTransport();
    _emit(HostLinkStatus(HostLinkPhase.failed, step: _status.step, completed: _status.completed, error: error));
  }

  void _checkOpen() {
    if (_closed) throw StateError('link closed');
  }

  /// One full attempt. Reuses the forwarder and, when the remote endpoint is
  /// unchanged, the existing DshClient.
  Future<DshClient> _connectOnce() async {
    final restart = _forceRestart;
    _forceRestart = false; // One explicit action authorizes only this attempt, even if SSH fails.
    var step = _status.withStep(HostLinkStep.connect);
    void at(HostLinkStep s, {String? detail}) {
      step = step.withStep(s, detail: detail);
      _emit(step);
    }

    at(HostLinkStep.connect, detail: _config.address);
    final secrets = await _loadSecrets();
    _checkOpen();
    await _tunnel.connect(SshConnectParams.of(_config, secrets), (key) async {
      if (_closed) return false;
      at(HostLinkStep.verifyHostKey, detail: '${key.shortType} ${key.fingerprint}');
      switch (checkHostKey(_config, key)) {
        case HostKeyVerdict.trusted:
          return true;
        case HostKeyVerdict.mismatch:
          throw hostKeyMismatchError(_config, key);
        case HostKeyVerdict.unknown:
          final prompt = promptHostKey;
          if (prompt == null) {
            throw HostLinkError(
              HostLinkErrorKind.hostKeyUnverified,
              appL10n.remoteErrFingerprintUnconfirmed,
              detail: '${key.shortType} ${key.fingerprint}',
            );
          }
          final ok = await prompt(HostKeyPrompt(hostName: _config.name, address: _config.address, key: key));
          if (_closed) return false;
          if (!ok) {
            throw HostLinkError(HostLinkErrorKind.hostKeyRejected, appL10n.remoteHostTrustCancelled);
          }
          _config = _config.copyWith(hostKeyType: () => key.type, hostKeyFingerprint: () => key.fingerprint);
          await pinHostKey?.call(key);
          if (_closed) return false;
          return true;
      }
    });
    // Own the authenticated connection while bootstrap/probe are pending.
    at(HostLinkStep.startDsh, detail: appL10n.remoteCheckingDsh);
    try {
      final RemoteDshEndpoint endpoint;
      if (_config.dshMode == SshDshMode.attachOnly) {
        final token = secrets.attachToken?.trim();
        if (_config.remotePort < 1 || _config.remotePort > 65535 || token == null || token.isEmpty) {
          throw HostLinkError(HostLinkErrorKind.loginFailed, appL10n.remoteErrAttachSettings);
        }
        // Attach-only never executes a remote command or touches managed state.
        endpoint = RemoteDshEndpoint(port: _config.remotePort, token: token, reused: true);
      } else {
        endpoint = await RemoteDshBootstrap(
          _WorkerShell(_tunnel),
          launchCommand: _config.launchCommand,
          workingDirectory: _config.workingDirectory,
          environment: remoteEnvironment,
        ).ensureRunning(
          forceRestart: restart,
          onDetail: (d) => at(HostLinkStep.startDsh, detail: d),
        );
      }
      _checkOpen();

      at(HostLinkStep.tunnel, detail: '127.0.0.1:${endpoint.port}');
      final probe = await _tunnel.probeTunnel(endpoint.port, timeout: tunnelProbeTimeout);
      if (probe.refused || probe.error != null) {
        // A reused DSH whose port no longer answers: start a fresh one.
        if (endpoint.reused && probe.refused) _forceRestart = true;
        throw HostLinkError(
          HostLinkErrorKind.tunnelFailed,
          appL10n.remoteErrDshPort,
          detail: '${probe.error ?? probe.refused}',
          retryable: true,
          diagnosticCode: probe.refused
              ? HostLinkDiagnosticCode.sshTunnelRefused
              : probe.error is TimeoutException
              ? HostLinkDiagnosticCode.sshTunnelTimedOut
              : HostLinkDiagnosticCode.sshTunnelFailed,
        );
      }
      _checkOpen();
      final previous = _endpoint;
      _endpoint = endpoint;
      await _tunnel.setEndpoint(endpoint.port);
      // AppHub: when the host also runs the AppHub server, carry it on the
      // same SSH session as a second forward. Fire-and-forget — the engine
      // link proceeds regardless, and a host without AppHub keeps the
      // loopback default base.
      unawaited(_ensureAppHubForward());

      at(HostLinkStep.login, detail: appL10n.remoteWaitReady);
      // Port listening ≠ app ready: the health door must answer before the
      // login GET, or that GET sits out the full request timeout.
      await _waitReady(Uri(scheme: 'http', host: '127.0.0.1', port: _tunnel.localPort!), endpoint.authority);
      final client = await _ensureClient(endpoint, previous);
      _checkOpen();
      _emit(
        HostLinkStatus(
          HostLinkPhase.connected,
          completed: HostLinkStep.values.toSet(),
          detail: _config.dshMode == SshDshMode.attachOnly
              ? appL10n.remoteDshAttached
              : endpoint.reused ? appL10n.remoteDshReused : appL10n.remoteDshStarted,
        ),
      );
      _startKeepAlive();
      return client;
    } catch (e) {
      _tunnel.reset();
      // No live transport: point the AppHub base back at loopback so the
      // market fails fast instead of queueing on a dead forward listener.
      resetAppHubBase();
      rethrow;
    }
  }

  /// Carries the host's AppHub port ([kAppHubRemotePort]) as a second
  /// loopback forward pinned to the same port locally ([_appHubLocalPort]):
  /// mini programs hardcode `http://127.0.0.1:7610` — the AppHub gateway is
  /// the only door to mini-program backends (miniprogram-spec §7) — the same
  /// way `adb reverse tcp:7610` serves emulators, so the app's own market
  /// base stays the loopback default. Probe first: a host without AppHub
  /// keeps the default base — and, since the probe only runs at link time,
  /// a shelf that starts *after* the link came up is picked up by the
  /// periodic re-probe ([_maybeReprobeAppHub], every [appHubReprobeInterval])
  /// until it binds once. If the pinned local port is taken (another linked
  /// host bound it first) that existing listener keeps serving — first
  /// linked AppHub host wins, and re-probing gives up for good. Never
  /// throws into the connect path — AppHub is a passenger here, not the
  /// cargo.
  Future<void> _ensureAppHubForward() async {
    if (_closed || _appHubForwardLive || _appHubForwardAbandoned) return;
    _lastAppHubAttempt = DateTime.now();
    try {
      final probe = await _tunnel.probeTunnel(kAppHubRemotePort, timeout: tunnelProbeTimeout);
      if (_closed) return;
      if (probe.refused || probe.error != null) {
        // 主机还没起货架:base 保持默认,下一轮补探接着试。
        resetAppHubBase();
        return;
      }
      await _tunnel.setExtraEndpoint(kAppHubRemotePort, localPort: _appHubLocalPort);
      _appHubForwardLive = true;
    } on Object {
      // 本地口被占或绑定失败:已有监听继续答(首占为主),base 保持默认,
      // 补探永久放弃——不每轮 tick 都去撞一个绑不上的口。
      _appHubForwardAbandoned = true;
      resetAppHubBase();
    }
  }

  /// 建链探测错过「货架后起」的窗口时的自愈:keepalive tick 里按
  /// [appHubReprobeInterval] 节流补跑 [_ensureAppHubForward]。只在链路健康
  /// 且转发未定时补;成功/弃权后的重入都在 [_ensureAppHubForward] 处短路。
  void _maybeReprobeAppHub() {
    if (_closed || _appHubForwardLive || _appHubForwardAbandoned) return;
    if (_recovering || _status.phase != HostLinkPhase.connected) return;
    final DateTime? last = _lastAppHubAttempt;
    if (last != null && DateTime.now().difference(last) < appHubReprobeInterval) return;
    unawaited(_ensureAppHubForward());
  }

  Future<DshClient> _ensureClient(RemoteDshEndpoint endpoint, RemoteDshEndpoint? previous) async {
    final existing = _client;
    final sameServer = previous != null && previous.port == endpoint.port && previous.token == endpoint.token;
    if (existing != null && sameServer && !_needsRelogin) {
      // Same process behind the same port: the cookie still works and the mux
      // reconnects through the forwarder by itself. Skip its backoff.
      existing.mux.reconnect();
      return existing;
    }
    final DshClient client;
    try {
      client = await _connectClient(
        baseUri: Uri(scheme: 'http', host: '127.0.0.1', port: _tunnel.localPort!),
        token: endpoint.token,
        hostHeader: endpoint.authority,
      );
    } on DshHttpException catch (e) {
      throw HostLinkError(
        HostLinkErrorKind.loginFailed,
        e.statusCode == 401 ? appL10n.remoteErrDshTokenRejected : appL10n.remoteErrDshSignIn,
        detail: e.statusCode == 401 ? null : '$e',
        retryable: _config.dshMode == SshDshMode.managed && e.statusCode != 401,
      );
    } on DshException catch (e) {
      throw HostLinkError(
        HostLinkErrorKind.tunnelFailed, appL10n.remoteErrDshTunnel, detail: '$e',
        retryable: _config.dshMode == SshDshMode.managed,
      );
    }
    if (_closed) {
      await client.close().catchError((_) {});
      throw StateError('link closed');
    }
    _needsRelogin = false;
    _client = client;
    _watchMux(client);
    if (existing != null) {
      _clients.add(client);
      unawaited(existing.close().catchError((_) {}));
    }
    return client;
  }

  void _watchMux(DshClient client) {
    unawaited(_muxSub?.cancel());
    _muxSub = client.mux.states.listen((state) {
      if (state == DshConnectionState.unauthorized && identical(client, _client)) {
        _needsRelogin = true;
        _lost(HostLinkError(HostLinkErrorKind.loginFailed, appL10n.remoteErrDshSignInExpired, retryable: true));
      }
    });
  }

  /// SSH answers but the mux cannot get through: reconnect if the DSH port
  /// stops answering. Managed mode can replace a dead process; attach-only
  /// reconnects to the same endpoint without starting anything.
  Future<void> _probeDsh() async {
    final endpoint = _endpoint;
    if (endpoint == null || !_status.isConnected) return;
    final probe = await _tunnel.probeTunnel(endpoint.port, timeout: const Duration(seconds: 5));
    if (probe.refused || probe.error != null) {
      _backoff.reset();
      _lost(HostLinkError(HostLinkErrorKind.dshStartFailed, appL10n.remoteErrDshStopped, retryable: true));
    }
  }

  void _teardownTransport() {
    _keepAlive?.cancel();
    _keepAlive = null;
    _tunnel.reset();
    // The forward listeners stay bound across reconnects, but until a
    // transport is back the extra forward cannot serve anything: fail fast.
    resetAppHubBase();
  }

  void _startKeepAlive() {
    _keepAlive?.cancel();
    _missedPings = 0;
    _keepAlive = Timer.periodic(keepAliveInterval, (_) => unawaited(_keepAliveTick()));
  }

  Future<void> _keepAliveTick() async {
    if (!await _ping(keepAliveTimeout)) return;
    final mux = _client?.mux.state;
    if (mux == DshConnectionState.connecting || mux == DshConnectionState.reconnecting) await _probeDsh();
    _maybeReprobeAppHub();
  }

  Future<bool> _ping(Duration timeout) async {
    if (_closed) return false;
    final alive = await _tunnel.ping(timeout: timeout);
    if (alive) {
      _missedPings = 0;
      return true;
    }
    _missedPings++;
    // 4 路流水线(2026-12-10)后下载窗口全走 mux RPC:在途 8MiB 字节把 keepalive
    // 回复排在同一 SSH transport 队列尾,丢包降速期排队可达数十秒——ping 超时
    // ≠死链。mux 有在途工作时本次 miss 不累计,防误拆活链;真死仍由 transport
    // done(SshTunnelLost)与 mux WS 无 pong 判死兜底,不会漏判永久断链。
    if (_client?.mux.hasInFlightWork ?? false) {
      _missedPings = 0;
      return false;
    }
    if (_missedPings >= 2) {
      _lost(
        HostLinkError(
          HostLinkErrorKind.unreachable,
          appL10n.remoteErrSshUnresponsive,
          retryable: true,
          diagnosticCode: HostLinkDiagnosticCode.sshKeepaliveMissed,
        ),
      );
    }
    return false;
  }

  void _lost(HostLinkError reason, {bool immediateReconnect = false}) {
    if (_closed || _recovering || _status.phase == HostLinkPhase.failed) return;
    if (_status.phase != HostLinkPhase.connected) return;
    _teardownTransport();
    unawaited(
      _recover(reason, immediate: immediateReconnect).then((_) {}, onError: (_) {}),
    );
  }

  /// Reconnect loop with backoff. Resolves with the (possibly new) client.
  /// [immediate] skips the first backoff wait — the caller already confirmed
  /// the link is dead (kick probe failed), so sleeping before attempt #1 is
  /// pure added latency; backoff still applies from attempt #2 on.
  Future<DshClient> _recover(HostLinkError reason, {bool immediate = false}) async {
    _recovering = true;
    var last = reason;
    var skipFirstWait = immediate;
    try {
      while (!_closed) {
        if (_backoff.exhausted) {
          final error = HostLinkError(
            last.kind,
            last.message,
            detail: [if (last.detail != null) last.detail!, appL10n.remoteRetryCount(_backoff.attempt)].join('\n'),
            retryable: true,
            diagnosticCode: last.diagnosticCode,
          );
          _fail(error);
          throw error;
        }
        // 免等待只给第一跳,且照常计入 attempt:首连失败后第二轮起必须
        // 回到正常退避,否则会退化成零间隔的紧密重试循环。
        final delay = skipFirstWait ? Duration.zero : _backoff.next();
        if (skipFirstWait) {
          skipFirstWait = false;
          _backoff.attempt++;
        }
        _emit(
          HostLinkStatus(
            HostLinkPhase.reconnecting,
            attempt: _backoff.attempt,
            error: last,
            nextRetryAt: DateTime.now().add(delay),
          ),
        );
        await _delay.wait(delay);
        if (_closed) break;
        try {
          final client = await _connectOnce();
          _backoff.reset();
          return client;
        } on HostLinkError catch (e) {
          if (_closed) break;
          if (!e.retryable) {
            _fail(e);
            rethrow;
          }
          last = e;
        } catch (e) {
          if (_closed) break;
          last = HostLinkError(HostLinkErrorKind.other, appL10n.commonConnectionFailed, detail: '$e', retryable: true);
        }
      }
      throw StateError('link closed');
    } finally {
      _recovering = false;
    }
  }

  /// Explicitly replaces the managed process, after the UI has asked for consent.
  Future<DshClient> restartManaged() {
    if (_config.dshMode != SshDshMode.managed) {
      return Future.error(StateError('attach-only cannot restart DSH'));
    }
    if (_opening != null || _recovering) return Future.error(StateError('link is busy'));
    _forceRestart = true;
    _needsRelogin = true;
    _teardownTransport();
    _emit(HostLinkStatus.idle);
    return open();
  }

  /// The reconnect schedule (tests assert it never gives up).
  @visibleForTesting
  Backoff get debugBackoff => _backoff;

  /// Kills the current SSH connection as if the network dropped (live tests).
  void debugDropTransport() => _tunnel.debugDropTransport();

  /// Treats the current transport as killed by the environment and goes
  /// straight into the reconnect loop; the kick's fast path for links it
  /// already knows are dead. The death was just confirmed by a failed probe,
  /// so the first reconnect attempt skips the backoff wait entirely.
  void _kickReconnect() {
    _backoff.reset();
    _lost(
      HostLinkError(
        HostLinkErrorKind.unreachable,
        appL10n.remoteErrSshNetworkChanged,
        retryable: true,
        diagnosticCode: HostLinkDiagnosticCode.sshKickProbeFailed,
      ),
      immediateReconnect: true,
    );
  }

  @override
  void kick() {
    if (_closed) return;
    switch (_status.phase) {
      case HostLinkPhase.connected:
        // 探活优先,断连/没断连都快:活链路 ping 一个 RTT 就回,零打扰不
        // 重建(Android 真机后台 NAT 常几分钟内不掉,盲拆会白断一次);
        // 死链路要么立即报错(接口消失/RST),要么最多等 2s 超时,然后
        // 首跳零等待直连重连。旧「长后台必死」盲拆 + 过期 gap 已删——
        // 那条路在 Android 上把每次亮屏都变成断线。
        unawaited(() async {
          if (!await _ping(const Duration(seconds: 2))) _kickReconnect();
        }());
      case HostLinkPhase.reconnecting:
        _backoff.reset();
        _delay.skip();
      case HostLinkPhase.failed:
        if (_status.error?.retryable ?? false) retry();
      case HostLinkPhase.idle || HostLinkPhase.connecting:
        break;
    }
  }

  @override
  void retry() {
    if (_closed || _status.isBusy && _status.phase != HostLinkPhase.reconnecting) return;
    if (_status.phase == HostLinkPhase.reconnecting) {
      _backoff.reset();
      _delay.skip();
      return;
    }
    if (_status.phase == HostLinkPhase.connected) unawaited(_probeDsh());
    if (_status.phase == HostLinkPhase.failed || _status.phase == HostLinkPhase.idle) {
      unawaited(open().then((_) {}, onError: (_) {}));
    }
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _emit(HostLinkStatus.idle);
    _closed = true;
    _delay.cancel();
    await _kickSub?.cancel();
    await _muxSub?.cancel();
    _teardownTransport();
    // 先关隧道、再退订 lost:tunnel 引擎的广播流在「订阅者已退订」时 close
    // 的 done 永不派发(widget 测试的 FakeAsync 下 await 直接挂死——真机
    // 事件循环无此问题,但测试与生产应同一顺序,不留一处只在真机能跑的路径)。
    // _lost 本身看 _closed 门禁,晚退订这一瞬不会触发任何恢复。
    await _tunnel.close();
    await _lostSub?.cancel();
    final client = _client;
    _client = null;
    if (client != null) await client.close().catchError((_) {});
    // 广播流的 close() 只是不再收新事件,不必等它的 done 派发:链路已终结,
    // 残余事件照常异步送达;await 反而会在订阅者已退订时挂住调用方。
    unawaited(_statuses.close());
    unawaited(_clients.close());
  }
}

/// Runs bootstrap and management scripts through the tunnel worker; the
/// low-rate command path, not the data path.
class _WorkerShell implements RemoteShell {
  const _WorkerShell(this._tunnel);

  final SshTunnel _tunnel;

  @override
  Future<RemoteExecResult> run(String script, {Duration timeout = const Duration(seconds: 30)}) =>
      _tunnel.run(script, timeout: timeout);
}

/// Connects just far enough to read the server's host key, without logging
/// in: used to ask "trust this host?" before a host becomes active.
Future<PresentedHostKey> fetchHostKey(SshHostConfig config, {SshTransportFactory? transportFactory}) async {
  PresentedHostKey? seen;
  // A dummy password: verification happens before authentication, and the
  // verifier refuses, so nothing is ever sent.
  final params = SshConnectParams(
    host: config.host.trim(),
    port: config.port,
    username: config.user.trim(),
    auth: SshAuthMethod.password,
    secrets: const SshSecrets(password: 'x'),
  );
  try {
    final transport = await (transportFactory ?? DartSshTransport.connect)(params, (key) {
      seen = key;
      return false;
    });
    transport.close();
  } catch (e) {
    if (seen != null) return seen!;
    if (e is HostLinkError) rethrow;
    throw HostLinkError(HostLinkErrorKind.unreachable, appL10n.remoteErrReadFingerprint, detail: '$e', retryable: true);
  }
  if (seen != null) return seen!;
  throw HostLinkError(HostLinkErrorKind.other, appL10n.remoteErrNoFingerprint);
}
