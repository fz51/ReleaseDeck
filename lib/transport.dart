import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data' show BytesBuilder;

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/services.dart';

import 'deployment_upload.dart';
import 'transport_failure.dart';
import 'project_storage.dart';

export 'transport_failure.dart';

/// 每个请求独占连接。只返回远端的结构化结果，认证信息不进入请求和日志。
class SshTransport {
  const SshTransport();

  static const _inbox = '.releasedeck-inbox';
  static const _ioTimeout = Duration(seconds: 30);
  static final _requestId = RegExp(
    r'^(?:[0-9a-fA-F]{16,64}|[0-9a-fA-F]{8}-(?:[0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12})$',
  );

  Future<Map<String, dynamic>> run({
    required String host,
    required int port,
    required String user,
    required String password,
    required Future<bool> Function(String fingerprint) verify,
    required Map<String, dynamic> request,
    String? privateKey,
    String? localPath,
    String? expectedSha256,
    void Function(double)? progress,
    FutureOr<void> Function()? onDispatch,
  }) async {
    // 防止确认指纹或传输期间，调用方修改参数导致发布到另一目标。
    final payload = Map<String, dynamic>.of(request)
      ..remove('upload')
      ..remove('sha256');
    final action = payload['action'];
    if (!const {'status', 'deploy', 'rollback', 'logs'}.contains(action)) {
      throw const TransportFailure('不支持的远程操作');
    }
    if (host.trim().isEmpty ||
        user.trim().isEmpty ||
        port < 1 ||
        port > 65535) {
      throw const TransportFailure('请检查 SSH 地址、端口和用户名');
    }
    UploadSpaceCheck? storage;
    FileStat? selected;
    if (action == 'deploy') {
      final id = payload['requestId'];
      if (id is! String || !_requestId.hasMatch(id)) {
        throw const TransportFailure('发布请求编号无效');
      }
      if (localPath == null) {
        throw const TransportFailure('找不到发布文件，请重新选择');
      }
      selected = await deploymentUploadSource(File(localPath));
      storage = UploadSpaceCheck.fromDeployment(
          payload, selected.size, expectedSha256);
      if (expectedSha256 != null &&
          !RegExp(r'^[0-9a-fA-F]{64}$').hasMatch(expectedSha256)) {
        throw const TransportFailure('预期的制品 SHA-256 格式无效');
      }
    }

    // 解密只在本机进行。私钥模式下口令绝不能作为 SSH 密码发送。
    final identities =
        privateKey == null ? null : await _parseKey(privateKey, password);
    final source = await rootBundle.loadString('assets/runner.py');
    return _guardSsh(() async {
      SSHClient? client;
      SftpClient? sftp;
      String? ownedUpload;
      var verified = false;
      var rejected = false;
      var active = true;
      try {
        final socket = await SSHSocket.connect(host.trim(), port,
            timeout: const Duration(seconds: 12));
        final connected = client = SSHClient(
          socket,
          username: user.trim(),
          identities: identities,
          algorithms: const SSHAlgorithms(
            kex: [
              SSHKexType.x25519,
              SSHKexType.nistp256,
              SSHKexType.dh14Sha256
            ],
            hostkey: [
              SSHHostkeyType.ed25519,
              SSHHostkeyType.ecdsa256,
              SSHHostkeyType.ecdsa384,
              SSHHostkeyType.ecdsa521,
              SSHHostkeyType.rsaSha512,
              SSHHostkeyType.rsaSha256,
            ],
            cipher: [SSHCipherType.aes256ctr, SSHCipherType.aes128ctr],
            mac: [SSHMacType.hmacSha256, SSHMacType.hmacSha512],
          ),
          onVerifyHostKey: (type, bytes) async {
            // dartssh2 2.8.2 回调提供主机密钥的 MD5 指纹，按 OpenSSH 格式展示。
            // 制品使用独立的 SHA-256 摘要，不能混用这两种校验值。
            final digest =
                bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join(':');
            try {
              final accepted = await verify('$type MD5:$digest');
              verified = active && accepted;
            } catch (_) {
              // 确认框被关闭或本地指纹存储异常时拒绝连接。
              verified = false;
            }
            rejected = !verified;
            return verified;
          },
          onPasswordRequest: identities == null
              ? () => verified && active ? password : null
              : null,
        );
        await client.authenticated.timeout(const Duration(minutes: 2));
        if (!verified) throw const TransportFailure('服务器指纹未通过确认');

        const lost = TransportFailure('SSH 已断开，请刷新远端状态后再决定是否重试');
        final disconnected = connected.done.then<Never>((_) => throw lost);
        void ensureActive() {
          if (!active || connected.isClosed) throw lost;
        }

        if (action == 'deploy') {
          // 用户确认、等待授权及前一实例执行期间容量都可能变化。使用同一
          // 已认证连接重新读取，禁止把只读探测记成已派发的变更请求。
          final guard = storage;
          if (guard != null) {
            final status = await Future.any<Map<String, dynamic>>([
              _execute(connected, source, guard.probe(payload), null,
                  ensureActive, disconnected),
              disconnected,
            ]).timeout(const Duration(minutes: 4));
            await Future.any<void>(
                [guard.verify(payload, status), disconnected]);
            ensureActive();
          }
          Future<void> upload() async {
            final file = File(localPath!);
            final original = selected!;
            await checkDeploymentSource(file, original);
            ensureActive();
            final channel = await _openChannel(connected.sftp(), disconnected);
            sftp = channel;
            await _ensureInbox(channel);
            final path = '$_inbox/${payload['requestId']}.part';
            // 仅在独占创建成功后才标记归属，不能覆盖或清理重复请求的文件。
            final remote = await channel
                .open(
                  path,
                  mode: SftpFileOpenMode.create |
                      SftpFileOpenMode.write |
                      SftpFileOpenMode.exclusive,
                )
                .timeout(_ioTimeout);
            ownedUpload = path;
            final digest = await _upload(
                file, remote, progress, original, ensureActive, disconnected);
            if (expectedSha256 != null &&
                digest != expectedSha256.toLowerCase()) {
              throw const TransportFailure('制品 SHA-256 与已验证版本不一致，已停止发布');
            }
            payload['upload'] = path;
            payload['sha256'] = digest;
          }

          await Future.any<void>([upload(), disconnected]);
        }

        // 只给执行阶段计时。断线可能不再收到通道结束包，必须让断线和
        // 正常结果共用同一个超时计时器，任意一方收尾都立即撤销它。
        ensureActive();
        return await Future.any<Map<String, dynamic>>([
          _execute(connected, source, payload, onDispatch, ensureActive,
              disconnected),
          disconnected,
        ]).timeout(const Duration(minutes: 4));
      } on SSHAuthFailError {
        throw const TransportFailure('SSH 认证失败，请检查用户名及认证方式');
      } on SSHError {
        throw TransportFailure(
            rejected ? '服务器指纹未通过确认，已取消连接' : 'SSH 连接失败或中断，请核对服务器和远端状态');
      } on SftpError {
        throw const TransportFailure('SFTP 操作失败，请检查上传权限、剩余空间和请求编号');
      } on TimeoutException {
        throw const TransportFailure('连接或操作超时，请先刷新远端状态再决定是否重试');
      } on SocketException {
        throw const TransportFailure('无法连接 SSH 服务器，请检查地址、端口和网络');
      } on FileSystemException {
        throw const TransportFailure('无法读取本地制品，请检查文件和访问权限');
      } finally {
        active = false;
        final channel = sftp;
        final upload = ownedUpload;
        if (channel != null) {
          if (upload != null && client?.isClosed == false) {
            try {
              await channel.remove(upload).timeout(const Duration(seconds: 3));
            } catch (_) {
              // 正常情况下 runner 已删除文件，断网时也可能无法补清理。
            }
          }
          channel.close();
        }
        if (client != null && !client.isClosed) client.close();
      }
    });
  }

  // dartssh2 2.8.2 在对端强制断开时仍会尝试发送通道关闭包。
  // 这个异步回调发生在调用栈之外，限定到本次连接处理，避免异常逃逸到 UI。
  static Future<T> _guardSsh<T>(Future<T> Function() perform) {
    final result = Completer<T>();
    runZonedGuarded(() async {
      try {
        final value = await perform();
        if (!result.isCompleted) result.complete(value);
      } catch (error, stack) {
        if (!result.isCompleted) result.completeError(error, stack);
      }
    }, (error, stack) {
      if (error is SSHError || error is SftpError || error is SocketException) {
        if (!result.isCompleted) {
          result.completeError(
              const TransportFailure('SSH 已断开，请刷新远端状态后再决定是否重试'), stack);
        }
        return;
      }
      Zone.current.handleUncaughtError(error, stack);
    });
    return result.future;
  }

  static Future<List<SSHKeyPair>> _parseKey(String pem, String password) async {
    try {
      // 加密私钥解密较耗时，避免阻塞移动端主线程。
      final keys = await Isolate.run(() => SSHKeyPair.fromPem(
          pem.replaceAll('\r\n', '\n'), password.isEmpty ? null : password));
      if (keys.isNotEmpty) return keys;
    } catch (_) {
      // 密钥解析异常可能包含私钥正文或口令，统一转换后再交给界面。
    }
    throw const TransportFailure('无法读取 SSH 私钥，请检查密钥格式和口令');
  }

  static Future<void> _ensureInbox(SftpClient sftp) async {
    try {
      // 0700 仅当前账号可读写，避免同机其他用户读取尚未部署的文件。
      await sftp
          .mkdir(_inbox, SftpFileAttrs(mode: const SftpFileMode.value(0x1c0)))
          .timeout(_ioTimeout);
    } on SftpStatusError {
      // SFTP v3 对目录已存在没有专用错误码，以下用 lstat 验证目录。
    }
    final attrs =
        await sftp.stat(_inbox, followLink: false).timeout(_ioTimeout);
    if (!attrs.isDirectory || attrs.mode!.value & 0x3f != 0) {
      throw const TransportFailure('请确认远端主目录的 $_inbox 是权限为 0700 的普通目录');
    }
  }

  static Future<String> _upload(
      File local,
      SftpFile remote,
      void Function(double)? progress,
      FileStat original,
      void Function() ensureActive,
      Future<Never> disconnected) async {
    // 只写排他创建的临时文件，权限确认在首个数据包之前。
    var closing = false;
    try {
      await _openChannel(
          remote.setStat(SftpFileAttrs(mode: const SftpFileMode.value(0x180))),
          disconnected);
      final digest = await uploadVerifiedBytes(
          file: local,
          expectedSize: original.size,
          selected: original,
          ensureActive: ensureActive,
          progress: progress,
          write: (chunk, offset) => _openChannel(
              remote.writeBytes(chunk, offset: offset), disconnected));
      closing = true;
      await _openChannel(remote.close(), disconnected);
      await checkDeploymentSource(local, original);
      ensureActive();
      return digest;
    } finally {
      if (!closing) {
        // 本机核对失败也应先关闭远端句柄；保留原始故障供上层判断。
        try {
          ensureActive();
          await _openChannel(remote.close(), disconnected);
        } catch (_) {
          // 外层只清理本请求独占的文件，并关闭通道和会话。
        }
      }
    }
  }

  // 对端可能在确认通道之前断开，此时库的打开请求未必会完成。
  // SSH 和 SFTP 都应在断线时同时释放本次打开操作的超时计时器。
  static Future<T> _openChannel<T>(
          Future<T> opening, Future<Never> disconnected) =>
      Future.any<T>([opening, disconnected]).timeout(_ioTimeout);

  static Future<Map<String, dynamic>> _execute(
      SSHClient client,
      String source,
      Map<String, dynamic> payload,
      FutureOr<void> Function()? onDispatch,
      void Function() ensureActive,
      Future<Never> disconnected) async {
    // 命令只包含内置脚本。压缩以减小 SSH 请求，所有业务参数走标准输入，
    // 即使路径含空格、引号或换行，也不参与远端 shell 解析。
    final script = base64Encode(zlib.encode(utf8.encode(source)));
    final session = await _openChannel(
        client.execute(
            'python3 -I -c "import base64,zlib;exec(zlib.decompress(base64.b64decode(\'$script\')))"'),
        disconnected);
    try {
      final output = BytesBuilder(copy: false);
      // 到此才开始提交操作。指纹、认证和制品校验失败时无需追查远端记录。
      // 只有本机已记下请求编号，才能把改变远端状态的参数送上通道。
      ensureActive();
      await onDispatch?.call();
      // 依赖复核或本机写入回执也需要时间。若此时已断开，不再发送请求。
      ensureActive();
      await Future.wait<void>([
        session.done,
        session.stderr.drain<void>(),
        session.stdout.forEach((chunk) {
          if (output.length + chunk.length > 4 * 1024 * 1024) {
            throw const TransportFailure('远端响应过大，请缩小日志范围');
          }
          output.add(chunk);
        }),
        session.stdin
            .addStream(Stream.value(utf8.encode('${jsonEncode(payload)}\n')))
            .then((_) => session.stdin.close()),
      ], eagerError: true);
      if (session.exitCode == 127) {
        throw const TransportFailure('远端未找到 python3，请检查运行环境');
      }
      final result = jsonDecode(utf8.decode(output.takeBytes()));
      if (result is Map<String, dynamic> &&
          result['ok'] is bool &&
          (result['ok'] == false || session.exitCode == 0)) {
        return result;
      }
      throw const FormatException();
    } on FormatException {
      throw const TransportFailure('远端返回异常，请核对 Python 3 环境并刷新发布状态');
    } finally {
      session.close();
    }
  }
}
