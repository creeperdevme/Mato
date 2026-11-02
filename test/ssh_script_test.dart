import 'package:flutter_test/flutter_test.dart';
import 'package:mato/models/server_profile.dart';
import 'package:mato/services/ssh_service.dart';
import 'package:mato/utils/shell.dart';

import 'support/fakes.dart';

/// 攔截已組好的 SSH 指令，不建立遠端連線。
class _CaptureSsh extends SSHService {
  static const captured = SshException('指令已擷取');
  String? command;
  String? stdin;

  @override
  Future<RemoteProcess> start(
    ServerProfile profile,
    String command, {
    String? stdin,
    bool pty = false,
  }) async {
    this.command = command;
    this.stdin = stdin;
    throw captured;
  }
}

void main() {
  // 包含續行、heredoc 與字面跳脫字串，避免只驗證簡單的 echo。
  const script =
      'set -e\n'
      'name=mato\n'
      'printf "%s\\r\\n" \\\n'
      '  "\$name"\n'
      'cat <<\'EOF\'\n'
      'hello\n'
      'EOF\n';

  for (final lineEnding in ['\n', '\r\n', '\r']) {
    for (final useSudo in [false, true]) {
      test(
        '腳本先轉為 LF 再包裝 SSH 指令（${lineEnding.codeUnits}, sudo: $useSudo）',
        () async {
          final ssh = _CaptureSsh();
          addTearDown(ssh.disconnectAll);

          await expectLater(
            ssh.startScript(
              testProfile(),
              script.replaceAll('\n', lineEnding),
              sudo: useSudo,
            ),
            throwsA(same(_CaptureSsh.captured)),
          );

          expect(ssh.command, isNot(contains('\r')));
          expect(ssh.command, endsWith(shellQuote(script)));
          expect(ssh.command, contains('exec bash -c'));
          expect(ssh.command, contains('exec sh -c'));
          expect(ssh.command!.startsWith("sudo -S -p '' "), useSudo);
          expect(ssh.stdin, useSudo ? 'secret\n' : isNull);
        },
      );
    }
  }

  test('root 使用 sudo 選項時也會轉換腳本，並直接執行', () async {
    final ssh = _CaptureSsh();
    addTearDown(ssh.disconnectAll);

    await expectLater(
      ssh.startScript(
        testProfile(username: 'root'),
        script.replaceAll('\n', '\r\n'),
        sudo: true,
      ),
      throwsA(same(_CaptureSsh.captured)),
    );

    expect(ssh.command, endsWith(shellQuote(script)));
    expect(ssh.command, isNot(startsWith('sudo ')));
    expect(ssh.stdin, isNull);
  });
}
