import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:dsh_app/remote/dev_emulator_host.dart';
import 'package:dsh_app/state/hosts_state.dart';

// 只有「无 define」路径能在单测里跑:dart-define 是编译期常量,本测试
// 不带 define 编译,即验证正常发版形态。带 define 的自动 attach 行为
// 由仿真器验证构建在真链上验收(主机可达 + 引擎拉取 + 市场可见)。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('no defines: gated off, config null, bootstrap is a no-op', () async {
    expect(EmulatorHost.enabled, isFalse, reason: '测试构建不带任何 DSH_DEFAULT_* define');
    expect(EmulatorHost.config, isNull);

    final container = ProviderContainer();
    addTearDown(container.dispose);
    // Must not throw and must not touch hosts/active-host state.
    await container.read(emulatorAutoAttachProvider)();
    expect(container.read(hostsProvider).ssh, isEmpty);
    expect(container.read(activeHostProvider), HostRef.local);
  });
}
