// 下载速度显示修复的回归:停滞冻显(周期 tick)与滑窗速度(换掉 EMA)。
//
// 缺陷背景(Lead 诊断定案):
// - A:progress() 只在分片样本到来时通知 UI(250ms 节流),分片停达
//   (网络停滞/引擎忙)后速度、百分比、进度条全部冻在旧值;停滞归零
//   逻辑永远渲染不出来。
// - B:EMA 老值权重 0.7,对 256KiB 窗口突发式到达的节奏响应迟钝,
//   数值跳变、收敛慢,与真实吞吐对不上。

import 'package:dsh_app/state/download_tasks.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/ui/session/workspace_files.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

DownloadTask _newTask(DownloadTasksController tasks, {String key = 'k'}) => tasks.begin(
  key: key,
  label: '报告.pdf',
  path: '/root/报告.pdf',
  host: HostRef.ssh('box'),
  sessionId: 's1',
  total: 4 * 1024 * 1024,
);

DownloadTask _bareTask() =>
    DownloadTask(key: 'k', label: 'l', path: '/p', host: HostRef.ssh('box'), sessionId: 's', total: 1024 * 1024);

void main() {
  tearDown(() {
    // nowOverride 是静态可测钩子,测完还原,免污染其他用例。
    DownloadTask.nowOverride = DateTime.now;
  });

  testWidgets('停滞冻显修复:分片停达后周期 tick 仍通知 UI,停滞超时速度归 0', (tester) async {
    // 假时钟双轨:nowOverride(停滞判定用)与 tester.pump(Timer 泵)
    // 同步推进;fake_async 拦不到 DateTime.now(),靠 nowOverride 注入。
    var fakeNow = DateTime(2026, 1, 1);
    DownloadTask.nowOverride = () => fakeNow;
    final container = ProviderContainer();
    addTearDown(container.dispose);
    var notifies = 0;
    container.listen(downloadTasksProvider, (_, _) => notifies++);
    final tasks = container.read(downloadTasksProvider.notifier);
    final task = _newTask(tasks);

    // 正常采样三个分片。
    tasks.progress(key: 'k', received: 1000);
    fakeNow = fakeNow.add(const Duration(milliseconds: 200));
    tasks.progress(key: 'k', received: 2000);
    fakeNow = fakeNow.add(const Duration(milliseconds: 200));
    tasks.progress(key: 'k', received: 3000);
    expect(task.speedBps, greaterThan(0));
    final beforeStall = notifies;

    // 分片停达:推进假时钟 3 秒,期间没有 progress(),只有 500ms tick。
    fakeNow = fakeNow.add(const Duration(seconds: 3));
    await tester.pump(const Duration(seconds: 3));

    expect(notifies, greaterThan(beforeStall), reason: '停滞期 tick 必须继续通知 UI 重算,否则速度冻显');
    expect(task.speedBps, 0, reason: '停滞超 2500ms 归 0;UI 侧 bps>0 才显示,速度行随之消失');

    // 表空即撤 tick(规格:表空时取消)。也要赶在 widget 测试的
    // pending-timer 不变量检查之前——addTearDown 的 dispose 来不及。
    tasks.finish(key: 'k');
  });

  test('滑窗稳定:256KiB 突发节奏收敛到真实速率 ±20%,稳态无 2 倍尖峰', () {
    var t = DateTime(2026, 1, 1);
    DownloadTask.nowOverride = () => t;
    // 分片节奏:每 200ms 周期投 512KiB,拆两刀 256KiB(0ms/30ms 相位),
    // 模拟 256KiB 窗口流水线连发 + 周期间隙。
    const chunk = 256 * 1024;
    const realBps = chunk * 2 * 1000 / 200; // 2621440 B/s
    final task = _bareTask();
    var received = 0;
    for (var i = 0; i < 30; i++) {
      final burstStart = t;
      received += chunk;
      task.sample(received, burstStart);
      received += chunk;
      task.sample(received, burstStart.add(const Duration(milliseconds: 30)));
      t = burstStart.add(const Duration(milliseconds: 200));

      final speed = task.speedBps;
      if (speed == null) continue;
      final ratio = speed / realBps;
      // 首读(i=0)只有一对样本且跨 30ms,是冷启动瞬时值,旧 EMA 同样
      // 如此,不在修复目标内;从第二个读数起不许出现 2 倍尖峰。
      if (i >= 1) {
        expect(ratio, lessThan(2.0), reason: '第 $i 轮出现 2 倍尖峰:ratio=$ratio');
      }
      if (i >= 3) {
        expect((ratio - 1).abs(), lessThan(0.2), reason: '第 $i 轮未收敛到真实速率 ±20%:ratio=$ratio');
      }
    }
  });

  test('updateReceived 清环:续传起点登记后速度回 null,直到新样本对', () {
    var t = DateTime(2026, 1, 1);
    DownloadTask.nowOverride = () => t;
    final task = _bareTask();

    task.sample(1000, t);
    t = t.add(const Duration(milliseconds: 200));
    task.sample(3000, t);
    expect(task.speedBps, closeTo(10000, 100), reason: '2000B / 200ms');

    // 续传:服务器起点回退,基线重置。
    task.updateReceived(500);
    expect(task.received, 500);
    expect(task.speedBps, isNull, reason: '样本环已清,语义回到「未采样」');

    task.sample(1500, t.add(const Duration(milliseconds: 200)));
    expect(task.speedBps, isNull, reason: '仍不足两个样本');

    task.sample(2500, t.add(const Duration(milliseconds: 400)));
    expect(task.speedBps, closeTo(5000, 100), reason: '新基线重新起算:1000B / 200ms');
  });

  test('formatBytes:≥1GiB 走 GB 档,既有档位不变', () {
    expect(formatBytes(340), '340 B');
    expect(formatBytes(1024), '1.0 KB');
    expect(formatBytes(3565158), '3.4 MB');
    expect(formatBytes(1024 * 1024 * 1024 - 1), '1024.0 MB');
    expect(formatBytes(1024 * 1024 * 1024), '1.0 GB');
    expect(formatBytes(1610612736), '1.5 GB');
  });
}
