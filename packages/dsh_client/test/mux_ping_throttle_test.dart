import 'dart:async';

import 'package:dsh_client/dsh_client.dart';
import 'package:test/test.dart';

/// 2026-12-15 下载断联修复的回归测试:4 路流水线让所有 RPC 挤一条 WS,
/// 在途窗口字节把 pong 排到队列尾超过固定 pingInterval(dart:io 一次 ping
/// 无 pong 即关链)→ 活链被误杀。mux 现在在途期把 pingInterval 拉宽到
/// [MuxOptions.busyPingInterval],空闲回落 [MuxOptions.pingInterval];
/// 本文件钉住 busy/idle 的翻转时机与 [DshMux.hasInFlightWork] 口径。
class _ThrottleCarrier extends DshCarrier {
  final List<_ThrottleLink> links = [];
  int clientIds = 0;

  /// >0 时 openLink 抛 HTTP 503:让 open 的流停在 _pendingOpens(重连期)。
  int refuseNext = 0;

  @override
  String get kind => 'throttle';

  @override
  DshTracer? get tracer => null;

  @override
  bool get supportsUplink => true;

  @override
  bool allowsEndpoint(String endpoint) => true;

  @override
  Future<RpcResult> call(String endpoint, Map<String, Object?> args, {Duration? timeout}) async {
    return const RpcError(DshRemoteException('gateway/not-found', 'unused'));
  }

  @override
  Future<DshMuxLink> openLink(MuxOptions options) async {
    if (refuseNext > 0) {
      refuseNext -= 1;
      throw const DshHttpException(503, 'throttle carrier refusing');
    }
    final link = _ThrottleLink(this);
    links.add(link);
    return link;
  }

  @override
  Future<void> close() async {}
}

class _ThrottleLink implements DshMuxLink {
  _ThrottleLink(this.carrier);

  final _ThrottleCarrier carrier;
  late DshMuxFrameHandler onFrame;
  late DshMuxLossHandler onLost;
  final List<Duration> pingIntervals = [];
  bool closed = false;

  void item(String streamId, Object? value) => onFrame({'type': 'item', 'streamId': streamId, 'value': value});

  void lose() => onLost(const DshCarrierLostException('throttle link dropped'), null);

  @override
  void start({required DshMuxFrameHandler onFrame, required DshMuxLossHandler onLost}) {
    this.onFrame = onFrame;
    this.onLost = onLost;
  }

  @override
  void open(String streamId, String endpoint, Map<String, Object?> payload) {
    if (endpoint == r'$events') {
      scheduleMicrotask(
        () => item(streamId, {
          'type': 'ready',
          'clientId': 'throttle-${++carrier.clientIds}',
          'host': {'home': '/h'},
        }),
      );
    }
  }

  @override
  void sendItem(String streamId, Object? value) {}

  @override
  void endUplink(String streamId) {}

  @override
  void cancel(String streamId) {}

  @override
  void setPingInterval(Duration interval) => pingIntervals.add(interval);

  @override
  Future<void> close(int code, String reason) async => closed = true;
}

const throttleMux = MuxOptions(
  readyTimeout: Duration(seconds: 2),
  retryCaps: [Duration(milliseconds: 10)],
  pingInterval: Duration(milliseconds: 20),
  busyPingInterval: Duration(milliseconds: 40),
);

void main() {
  test('idle link: connecting never throttles, no in-flight work', () async {
    final carrier = _ThrottleCarrier();
    final client = await DshClient.connectCarrier(carrier, muxOptions: throttleMux);
    addTearDown(client.close);
    expect(carrier.links.single.pingIntervals, isEmpty, reason: r'$events 常驻流不进 _streams,不算在途');
    expect(client.mux.hasInFlightWork, isFalse);
  });

  test('open stream throttles to busyPingInterval, end frame returns to idle', () async {
    final carrier = _ThrottleCarrier();
    final client = await DshClient.connectCarrier(carrier, muxOptions: throttleMux);
    addTearDown(client.close);
    final link = carrier.links.single;
    final stream = client.mux.open('workspaceFiles/readBytes', {'path': 'x'});
    expect(client.mux.hasInFlightWork, isTrue);
    expect(link.pingIntervals, [throttleMux.busyPingInterval]);
    link.onFrame({'type': 'end', 'streamId': stream.streamId});
    await Future<void>.delayed(Duration.zero);
    expect(client.mux.hasInFlightWork, isFalse);
    expect(link.pingIntervals.last, throttleMux.pingInterval, reason: '流结束后回落空闲判定');
  });

  test('pending stream during reconnect stays busy; close clears it', () async {
    final carrier = _ThrottleCarrier()..refuseNext = 3;
    final mux = DshMux(carrier, options: throttleMux);
    addTearDown(mux.close);
    mux.open('workspaceFiles/readBytes', {'path': 'x'});
    expect(mux.hasInFlightWork, isTrue, reason: '重连期 pending 流也占用链路,同样豁免误杀');
    expect(mux.state, DshConnectionState.connecting, reason: '首连从未成功,_everConnected=false 显示 connecting');
    await mux.close();
    expect(mux.hasInFlightWork, isFalse);
  });

  test('cancel clears in-flight and returns to idle', () async {
    final carrier = _ThrottleCarrier();
    final client = await DshClient.connectCarrier(carrier, muxOptions: throttleMux);
    addTearDown(client.close);
    final stream = client.mux.open('workspaceFiles/readBytes', {'path': 'x'});
    expect(client.mux.hasInFlightWork, isTrue);
    await stream.cancel();
    expect(client.mux.hasInFlightWork, isFalse);
    expect(carrier.links.single.pingIntervals.last, throttleMux.pingInterval);
  });

  // 2026-12-15 下载保活修复:读流水线交付背压期(应答全到、按 offset 交付中)
  // 流表会瞬时清空,但字节仍占链路——预留计数让在途口径与 busy 心跳不断。
  test('reserved link work keeps busy cadence and hasInFlightWork', () async {
    final carrier = _ThrottleCarrier();
    final client = await DshClient.connectCarrier(carrier, muxOptions: throttleMux);
    addTearDown(client.close);
    final link = carrier.links.single;
    client.mux.reserveWork();
    expect(client.mux.hasInFlightWork, isTrue, reason: '预留期等同在途');
    expect(link.pingIntervals.last, throttleMux.busyPingInterval);
    // 并发读者:一方释放不得解除另一方(深度计数,不是布尔)。
    client.mux.reserveWork();
    client.mux.releaseWork();
    expect(client.mux.hasInFlightWork, isTrue);
    expect(link.pingIntervals.last, throttleMux.busyPingInterval);
    client.mux.releaseWork();
    expect(client.mux.hasInFlightWork, isFalse);
    expect(link.pingIntervals.last, throttleMux.pingInterval);
    // 多余的 release 是无害 no-op(不平衡调用不把计数打成负数)。
    client.mux.releaseWork();
    expect(client.mux.hasInFlightWork, isFalse);
    expect(link.pingIntervals.last, throttleMux.pingInterval);
  });

  // 2026-12-15 破口 C:重连换链继承当前口径。预留期链路丢失 → 重连出的新
  // 链构造时只带 idle 间隔,attach 后必须立刻纠正成 busy,不等下一次开流。
  test('a replacement link inherits the reserved busy cadence at attach', () async {
    final carrier = _ThrottleCarrier();
    final client = await DshClient.connectCarrier(carrier, muxOptions: throttleMux);
    addTearDown(client.close);
    client.mux.reserveWork();
    final first = carrier.links.single;
    expect(first.pingIntervals.last, throttleMux.busyPingInterval);
    first.lose();
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(carrier.links.length, greaterThanOrEqualTo(2), reason: '重连已换新链');
    final second = carrier.links.last;
    expect(second, isNot(same(first)));
    expect(second.pingIntervals.last, throttleMux.busyPingInterval, reason: '新链 attach 即继承 busy,不得回落 idle 15s');
  });
}
