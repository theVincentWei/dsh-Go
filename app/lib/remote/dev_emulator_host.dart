import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../state/hosts_state.dart';

/// 仿真器验证基建（dart-define 门控，2026-12-15）：构建时注入主机四要素后，
/// 首启自动写入一台固定 id 的 SSH 主机（含凭据与 pinned host key）并把它设为
/// 活动主机——跳过登录/配对 UI，直连写死的 dsh 主机（内网 214），供仿真器
/// 全链验证（引擎拉取 + 市场 + 小程序）。
///
/// 凭据形态（214 实测为 key 认证，qa-build 2026-12-15）：
/// * `DSH_DEFAULT_HOST_PRIVATE_KEY_B64` = PEM 私钥的 base64（一行塞进
///   --dart-define；PEM 多行不便直传，base64 后解码还原）；
/// * 或 `DSH_DEFAULT_HOST_PASSWORD`（密码形态兜底）。
///
/// 正常发版不带这些 define：[EmulatorHost.enabled] 恒 false、本文件零行为——
/// 凭据只存在于构建命令行，不进仓、不进包内资源。
///
/// 与人工添加主机的差异（有意为之，写死即写死）：
/// * 固定 id [EmulatorHost.hostId]：每次启动按 define 值覆盖保存，永不漂移；
/// * pinned key 直接来自 define 指纹：跳过 TOFU 确认（host link 对未知 key
///   fail-closed，见 connection_state.dart 的 sshLinkFactoryProvider）。
class EmulatorHost {
  EmulatorHost._();

  /// Fixed id so the define-defined host replaces itself across launches.
  static const hostId = 'ssh-emulator214';

  static const _host = String.fromEnvironment('DSH_DEFAULT_HOST');
  static const _user = String.fromEnvironment('DSH_DEFAULT_HOST_USER', defaultValue: 'weimingchen');
  static const _port = int.fromEnvironment('DSH_DEFAULT_HOST_PORT', defaultValue: 22);
  static const _privateKeyB64 = String.fromEnvironment('DSH_DEFAULT_HOST_PRIVATE_KEY_B64');
  static const _keyPassphrase = String.fromEnvironment('DSH_DEFAULT_HOST_KEY_PASSPHRASE');
  static const _password = String.fromEnvironment('DSH_DEFAULT_HOST_PASSWORD');
  static const _keyType = String.fromEnvironment('DSH_DEFAULT_HOST_KEY_TYPE', defaultValue: 'ssh-ed25519');
  static const _keyFingerprint = String.fromEnvironment('DSH_DEFAULT_HOST_KEY_FINGERPRINT');

  /// Remote `dsh web` port for attach-only setups; 0 keeps managed mode
  /// (the default `dsh web` launch command, reuse-or-start on the host).
  /// 214 的常驻 dsh web(pid 9703, --port 0 随机口)即 managed 复用场景。
  static const _attachPort = int.fromEnvironment('DSH_DEFAULT_ATTACH_PORT', defaultValue: 0);

  /// Define 齐全才启用：主机、指纹、(私钥或密码)缺一不可——指纹缺失会卡
  /// host key 确认、凭据缺失会 auth deny,都直接不开机,漏哪项日志可查。
  static bool get enabled =>
      _host.isNotEmpty &&
      _keyFingerprint.isNotEmpty &&
      (_privateKeyB64.isNotEmpty || _password.isNotEmpty);

  static SshSecrets? get _secrets {
    if (!enabled) return null;
    if (_privateKeyB64.isNotEmpty) {
      final pem = utf8.decode(base64Decode(_privateKeyB64), allowMalformed: false);
      return SshSecrets(privateKey: pem, passphrase: _keyPassphrase.isEmpty ? null : _keyPassphrase);
    }
    return SshSecrets(password: _password);
  }

  /// The config the defines describe; null when disabled.
  static SshHostConfig? get config {
    final secrets = _secrets;
    if (secrets == null) return null;
    return SshHostConfig(
      id: hostId,
      name: _host,
      host: _host,
      port: _port,
      user: _user,
      auth: secrets.password != null ? SshAuthMethod.password : SshAuthMethod.privateKey,
      dshMode: _attachPort > 0 ? SshDshMode.attachOnly : SshDshMode.managed,
      remotePort: _attachPort > 0 ? _attachPort : 3080,
      hostKeyType: _keyType,
      hostKeyFingerprint: _keyFingerprint,
    );
  }
}

/// Fire-and-forget bootstrap, read once from DshApp.initState (the same
/// launch slot as the workshop auto-update). Never throws: a broken define
/// set or an unreachable host is a log line, not a crash — the app stays on
/// 本机 and the person can still add hosts by hand.
final emulatorAutoAttachProvider = Provider<Future<void> Function()>((ref) {
  return () async {
    final config = EmulatorHost.config;
    if (config == null) return;
    try {
      final hosts = ref.read(hostsProvider.notifier);
      await hosts.ready;
      // 写死语义:每次启动按 define 覆盖(地址/端口/凭据/指纹),永不漂移。
      await hosts.saveSsh(config, secrets: EmulatorHost._secrets);
      final active = ref.read(activeHostProvider.notifier);
      await active.ready;
      // 不抢人:只有活动主机还是本机(默认态)时才切过去;手动选过的不动。
      if (ref.read(activeHostProvider).isLocal) active.select(HostRef.ssh(EmulatorHost.hostId));
    } catch (error) {
      debugPrint('emulator auto-attach failed: $error');
    }
  };
});
