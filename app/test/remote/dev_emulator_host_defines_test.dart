
import 'package:dsh_app/remote/dev_emulator_host.dart';
import 'package:dsh_app/remote/secret_store.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

// 带 define 的门控路径(本文件经 --dart-define 在测试命令里注入假凭据,
// 与真构建同一条编译期注入链;值是测试假件,不是任何真实凭据)。
// 断言:门开、config 各字段就位、PEM base64 还原、bootstrap 真的写入
// 固定 id 主机并把活动主机切过去。

/// define 没注入(正常发版/CI/裸 `flutter test`)时,门控路径编译期就是关的,
/// 本文件没有任何可测行为——整组 skip 而非 fail;只有带 define 跑(本地仿真器
/// 验证,2c48ac8ac 的测试命令)才真正执行下面的断言。
const _skipWithoutDefines = bool.hasEnvironment('DSH_DEFAULT_HOST')
    ? false
    : '未注入 --dart-define 假凭据(DSH_DEFAULT_HOST*),门控路径编译期关闭,无可测行为';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('defines present: gated on, config decoded, bootstrap attaches', () async {
    expect(EmulatorHost.enabled, isTrue);
    final config = EmulatorHost.config!;
    expect(config.id, EmulatorHost.hostId);
    expect(config.host, '192.168.1.214');
    expect(config.port, 22);
    expect(config.user, 'weimingchen');
    expect(config.auth, SshAuthMethod.privateKey, reason: '私钥 define 优先于密码形态');
    expect(config.dshMode, SshDshMode.managed, reason: '未给 attach 端口 → managed 复用/拉起 dsh web');
    expect(config.hostKeyType, 'ssh-ed25519');
    expect(config.hostKeyFingerprint, 'SHA256:test-fingerprint');
    final pem = '-----BEGIN TEST KEY-----\nfake\n-----END TEST KEY-----';
    expect(const String.fromEnvironment('DSH_DEFAULT_HOST_PRIVATE_KEY_B64'), isNotEmpty);

    final container = ProviderContainer(
      overrides: [secretStoreProvider.overrideWithValue(MemorySecretStore())],
    );
    addTearDown(container.dispose);
    await container.read(emulatorAutoAttachProvider)();
    final saved = container.read(hostsProvider).sshById(EmulatorHost.hostId);
    expect(saved, isNotNull, reason: '固定 id 主机已写入');
    expect(saved!.hostKeyFingerprint, 'SHA256:test-fingerprint', reason: 'pinned key 随配置就位,跳过 TOFU');
    final secrets = await container.read(hostsProvider.notifier).loadSecrets(EmulatorHost.hostId);
    expect(secrets.privateKey, pem, reason: 'base64 解码还原 PEM 原文');
    expect(container.read(activeHostProvider), HostRef.ssh(EmulatorHost.hostId), reason: '本机默认态自动切到写死主机');
  }, skip: _skipWithoutDefines);
}
