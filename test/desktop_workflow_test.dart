import 'dart:io';
import 'dart:typed_data' show Float64List;

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mato/app_theme.dart';
import 'package:mato/models/server_profile.dart';
import 'package:mato/screens/file_manager_screen.dart';
import 'package:mato/screens/lock_screen.dart';
import 'package:mato/services/app_lock.dart';
import 'package:mato/services/settings_store.dart';
import 'package:mato/services/ssh_service.dart';
import 'package:mato/widgets/upload_review.dart';
import 'package:provider/provider.dart';

import 'support/fakes.dart';
import 'support/memory_sftp.dart';

class _OfflineSsh extends SSHService {
  final fs = MemorySftp();
  final writes = <String>[];
  final retries = <bool>[];

  @override
  Future<String> homeDirectory(ServerProfile profile) async => '/srv/sample';

  @override
  Future<List<RemoteFileEntry>> listDirectory(
    ServerProfile profile,
    String path, {
    bool sortByName = true,
  }) async => [
    for (final entry in fs.files.entries)
      RemoteFileEntry(
        name: entry.key.split('/').last,
        path: entry.key,
        isDirectory: false,
        size: entry.value.length,
        mode: 0x1a0,
        modifiedTime: DateTime.fromMillisecondsSinceEpoch(100000),
      ),
  ];

  @override
  Future<T> withSftp<T>(
    ServerProfile profile,
    Future<T> Function(SftpClient) action, {
    bool retryOnAbort = true,
  }) {
    writes.add(profile.address);
    retries.add(retryOnAbort);
    return action(fs);
  }
}

class _Lock extends AppLockService {
  _Lock(super.settings);
  bool _locked = false;
  @override
  bool get locked => _locked;
  @override
  Future<void> unlock() async {}
  void setLocked(bool value) {
    _locked = value;
    notifyListeners();
  }
}

void main() {
  testWidgets('檔案拖放整合：平台通道 → 本機檔案 → 預覽 → 取消或核准 → SFTP', (tester) async {
    final dir = Directory.systemTemp.createTempSync('mato-drop-test');
    addTearDown(() => dir.deleteSync(recursive: true));
    const name = '測試 file #1.txt';
    final file = File('${dir.path}${Platform.pathSeparator}$name')
      ..writeAsBytesSync([104, 101, 108, 108, 111]);
    final ssh = _OfflineSsh();
    ssh.fs.files['/srv/sample/$name'] = [7];
    final settings = SettingsStore(storage: FakeSecureStorage());
    final lock = _Lock(settings);
    addTearDown(lock.dispose);
    final profile = testProfile().copyWith(host: 'example.invalid');
    await tester.pumpWidget(
      MultiProvider(
        providers: [
          Provider<SSHService>.value(value: ssh),
          ChangeNotifierProvider<SettingsStore>.value(value: settings),
          ChangeNotifierProvider<AppLockService>.value(value: lock),
        ],
        child: MaterialApp(
          theme: buildTheme(defaultAccentColor, Brightness.light),
          builder: (context, child) => AppLockGate(child: child!),
          home: Scaffold(body: FileManagerScreen(profile: profile)),
        ),
      ),
    );
    await tester.pumpAndSettle();

    Future<void> event(String method, Object? arguments) async {
      await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
        'desktop_drop',
        const StandardMethodCodec().encodeMethodCall(
          MethodCall(method, arguments),
        ),
        (_) {},
      );
      await tester.pump();
    }

    // File.stat、openRead 在真實 IO 執行，不以固定延遲假設完成。
    Future<void> settleIoUntil(bool Function() ready) async {
      for (var i = 0; i < 80 && !ready(); i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump(const Duration(milliseconds: 80));
      }
      expect(ready(), isTrue);
      await tester.pumpAndSettle();
    }

    Future<void> drop() async {
      final position = Float64List.fromList([180, 180]);
      await event(Platform.isLinux ? 'updated' : 'entered', position);
      expect(find.text('放開以預覽上傳'), findsOneWidget);
      if (Platform.isLinux) {
        // GTK 先送離開事件，再送 URI 清單及最後座標。
        await event('exited', null);
        await event('performOperation_linux', ['${file.uri}\r\n', position]);
      } else if (Platform.isMacOS) {
        await event('performOperation_macos', [
          {'path': file.path},
        ]);
      } else {
        await event('performOperation', [file.path]);
      }
      await settleIoUntil(
        () => find.byType(UploadReview).evaluate().isNotEmpty,
      );
      expect(find.text(profile.address), findsOneWidget);
      expect(find.text('/srv/sample'), findsOneWidget);
      expect(find.textContaining('另存為 測試 file #1 (1).txt'), findsOneWidget);
      expect(ssh.writes, isEmpty);
    }

    await drop();
    lock.setLocked(true);
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(ssh.writes, isEmpty);
    lock.setLocked(false);
    await tester.pumpAndSettle();
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(ssh.fs.operations, isEmpty);
    await drop();
    await tester.tap(find.text('開始上傳'));
    await settleIoUntil(
      () => ssh.fs.operations.contains('close /srv/sample/測試 file #1 (1).txt'),
    );
    expect(ssh.writes, [profile.address]);
    expect(ssh.retries, [false]);
    expect(ssh.fs.files['/srv/sample/$name'], [7]);
    expect(ssh.fs.files['/srv/sample/測試 file #1 (1).txt'], [
      104,
      101,
      108,
      108,
      111,
    ]);
    expect(find.text('測試 file #1 (1).txt'), findsOneWidget);
  }, skip: !desktopFileDrop);
}
