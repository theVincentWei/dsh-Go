// 聊天文件下载的全局任务表:跨页面可见、可取消。
//
// 任务由 ArtifactFiles 在发起用户触发的下载(打开/保存/分享)时登记;
// 分片的落盘与续传由 ArtifactFiles 自己负责,这里只管「有哪些在跑、
// 进度到哪、谁要取消」。表里只有进行中的下载——结束态(完成/失败/
// 取消)的反馈由发起它的界面自己给,出列即消失。

import 'dart:async';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'hosts_state.dart';

/// 一个下载的取消开关:下载循环在每个窗口间隙检查。
class DownloadCancelToken {
  bool cancelled = false;
}

class DownloadTask {
  DownloadTask({
    required this.key,
    required this.label,
    required this.path,
    required this.host,
    required this.sessionId,
    this.total,
  });

  /// 缓存键(host+session+path),也是任务的唯一标识。
  final String key;
  final String label;

  /// 源文件路径(workspace 内):聊天卡片跳转/重建后按它认领自己的任务,
  /// 进度显示跟着全局任务表走,而不是跟着发起动作的那个 widget 闭包。
  final String path;
  final HostRef host;
  final String sessionId;
  final DownloadCancelToken cancelToken = DownloadCancelToken();
  final int? total;
  int received = 0;

  // 速度采样:最近 _speedWindow 内的 (时刻, 已收字节) 样本环。分片按
  // 256KiB 窗口突发式到达,瞬时速率抖动大;窗口平均比旧 EMA(老值权重
  // 0.7)响应更快、也更贴近真实吞吐。
  final List<(DateTime, int)> _samples = [];

  /// 速度窗口:只保留这么新以内的样本。
  static const _speedWindow = Duration(milliseconds: 1500);

  /// 停滞判定:超过这么久没有新样本就报 0(横条不再显示速度)。
  static const _stalledAfter = Duration(milliseconds: 2500);

  /// 当前时刻。fake_async 拦不到 DateTime.now(),停滞判定要与测试假
  /// 时钟联动靠它注入;生产恒为 DateTime.now。
  @visibleForTesting
  static DateTime Function() nowOverride = DateTime.now;

  void cancel() => cancelToken.cancelled = true;
  bool get cancelled => cancelToken.cancelled;

  /// 直改字段不通知:登记起点(如续传偏移),速度基线一并归零。
  void updateReceived(int value) {
    received = value;
    _samples.clear();
  }

  /// 采样一次进度并刷新速度(滑窗);通知节流由控制器负责。
  void sample(int value, DateTime now) {
    _samples.add((now, value));
    received = value;
    // 裁掉窗口外旧样本(样本按时刻有序,队头连续过期)。
    final cutoff = now.subtract(_speedWindow);
    var first = 0;
    while (first < _samples.length && _samples[first].$1.isBefore(cutoff)) {
      first++;
    }
    if (first > 0) _samples.removeRange(0, first);
  }

  /// 窗口平均下载速度(bytes/s);还没采到第二个样本时为 null,停滞时为 0。
  double? get speedBps {
    if (_samples.length < 2) return null;
    if (nowOverride().difference(_samples.last.$1) > _stalledAfter) return 0;
    final (firstAt, firstBytes) = _samples.first;
    final (lastAt, lastBytes) = _samples.last;
    final dtMs = lastAt.difference(firstAt).inMilliseconds;
    // 时间差下限 1ms:同毫秒连采两刀也不产生除零级假尖峰。
    return (lastBytes - firstBytes) * 1000 / (dtMs < 1 ? 1 : dtMs);
  }

  /// 0–1;总大小未知时为 null(横条退化为不定进度)。
  double? get progress {
    final total = this.total;
    if (total == null || total == 0) return null;
    return (received / total).clamp(0.0, 1.0).toDouble();
  }
}

class DownloadTasksController extends Notifier<List<DownloadTask>> {
  /// 通知节流:分片级调用很密,UI(横条/速度)每这个窗口刷一次足够。
  static const notifyInterval = Duration(milliseconds: 250);

  /// 存在任务期间的周期 tick。分片一旦停达(网络停滞/引擎忙),progress()
  /// 不再触发重建,速度/百分比/停滞全冻在旧值;tick 每 500ms 强制 UI 按
  /// 当前时刻重算,停滞归零才真正可见。
  static const tickInterval = Duration(milliseconds: 500);

  final Map<String, DateTime> _lastNotify = {};
  Timer? _tickTimer;

  @override
  List<DownloadTask> build() {
    // 兜底清理:provider 关闭时表可能还有任务(页面栈全退),timer 必须撤。
    ref.onDispose(() {
      _tickTimer?.cancel();
      _tickTimer = null;
    });
    return const [];
  }

  DownloadTask begin({
    required String key,
    required String label,
    required String path,
    required HostRef host,
    required String sessionId,
    int? total,
  }) {
    final task = DownloadTask(key: key, label: label, path: path, host: host, sessionId: sessionId, total: total);
    state = [...state.where((t) => t.key != key), task];
    _syncTick();
    return task;
  }

  /// 每个分片都调:样本总在记(速度要连续),通知按 [notifyInterval] 节流。
  void progress({required String key, required int received}) {
    // 时刻统一走 nowOverride:停滞判定与样本时刻必须同一时钟源。
    final now = DownloadTask.nowOverride();
    DownloadTask? task;
    for (final t in state) {
      if (t.key == key) {
        t.sample(received, now);
        task = t;
        break;
      }
    }
    if (task == null) return;
    final last = _lastNotify[key];
    if (last != null && now.difference(last) < notifyInterval) return;
    _lastNotify[key] = now;
    state = [...state];
  }

  /// 任务结束(无论成败)即出列。
  void finish({required String key}) {
    _lastNotify.remove(key);
    state = state.where((task) => task.key != key).toList();
    _syncTick();
  }

  /// tick 随表空起停:有任务在跑才开着。
  void _syncTick() {
    if (state.isEmpty) {
      _tickTimer?.cancel();
      _tickTimer = null;
    } else {
      _tickTimer ??= Timer.periodic(tickInterval, (_) {
        if (state.isEmpty) return;
        state = [...state];
      });
    }
  }
}

final downloadTasksProvider = NotifierProvider<DownloadTasksController, List<DownloadTask>>(
  DownloadTasksController.new,
);

/// 一个会话文件的进行中任务;没有则 null。
///
/// 聊天卡片用它在页面重建后找回进度(见 ArtifactTile);host 维度不参与
/// 匹配——任务表里只有当前活跃连接发起的下载。
DownloadTask? downloadTaskFor(List<DownloadTask> tasks, {required String sessionId, required String path}) {
  for (final task in tasks) {
    if (task.sessionId == sessionId && task.path == path) return task;
  }
  return null;
}
