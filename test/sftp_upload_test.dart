import 'dart:async';
import 'dart:io';

import 'package:dartssh2/dartssh2.dart';
import 'package:desktop_drop/desktop_drop.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mato/services/sftp_upload.dart';
import 'package:mato/services/ssh_service.dart';
import 'package:mato/widgets/upload_review.dart';

import 'support/fakes.dart';
import 'support/memory_sftp.dart';

const _path = '/srv/app';
const _target = '$_path/log.txt';

RemoteFileEntry _existing(
  String name, {
  bool directory = false,
  bool link = false,
}) => RemoteFileEntry(
  name: name,
  path: '$_path/$name',
  isDirectory: directory,
  isSymlink: link,
  size: 1,
  mode: 0x1a0,
  modifiedTime: DateTime.fromMillisecondsSinceEpoch(100000),
);

UploadSource _source(String name, {int size = 3}) => UploadSource(
  name: name,
  size: size,
  openRead: () => Stream.value(Uint8List.fromList([1, 2, 3])),
);

UploadChoice _overwrite() =>
    UploadChoice.prepare([_source('log.txt')], [_existing('log.txt')]).single
      ..overwrite = true;

void main() {
  test('保留兩者：多個同名、隱藏檔、資料夾與符號連結不會互相覆蓋', () {
    final choices = UploadChoice.prepare(
      [
        for (final name in [
          'a.txt',
          'a.txt',
          'a (1).txt',
          '.env',
          'docs',
          'link',
        ])
          _source(name),
      ],
      [
        _existing('a.txt'),
        _existing('.env'),
        _existing('docs', directory: true),
        _existing('link', link: true),
      ],
    );
    expect(choices.map((e) => e.name), [
      'a (2).txt',
      'a (3).txt',
      'a (1).txt',
      '.env (1)',
      'docs (1)',
      'link (1)',
    ]);
    expect(choices.map((e) => e.canReplace), [
      true,
      false,
      false,
      true,
      false,
      false,
    ]);
    choices.first.overwrite = true;
    expect(choices.first.name, 'a.txt');
  });

  test('不接受路徑、雙向控制字元或超量輸入', () async {
    for (final name in [
      '',
      ' ',
      '.',
      '..',
      'a/b',
      r'a\b',
      'a\n',
      'a\u0000',
      'a\u202Etxt',
    ]) {
      expect(() => _source(name), throwsFormatException);
    }
    expect(
      () => UploadChoice.prepare(
        List.filled(maxUploadFiles + 1, _source('a')),
        [],
      ),
      throwsFormatException,
    );
    checkUploadDirectory('/測試 👩‍💻');
    for (final path in [
      'relative',
      '/tmp/\u200e',
      '/tmp/\n',
      '/tmp/\u202etxt',
    ]) {
      expect(() => checkUploadDirectory(path), throwsFormatException);
    }
    for (final path in [
      'https://example.invalid/file',
      'relative',
      '//server/share/a',
    ]) {
      await expectLater(UploadSource.local(path), throwsFormatException);
    }
  });

  test('拖放檔案確認前不讀取內容，拒絕資料夾、連結與預覽後被替換的檔案', () async {
    final temp = await Directory.systemTemp.createTemp('mato-drop-');
    addTearDown(() => temp.delete(recursive: true));
    final file = await File('${temp.path}/中文 1.txt').writeAsString('123');
    final source = await UploadSource.local(file.path);
    expect(source.name, '中文 1.txt');
    expect(source.size, 3);
    expect(await source.openRead().expand((chunk) => chunk).toList(), [
      49,
      50,
      51,
    ]);
    await expectLater(UploadSource.local(temp.path), throwsFormatException);
    if (!Platform.isWindows) {
      final link = await Link('${temp.path}/link').create(file.path);
      await expectLater(UploadSource.local(link.path), throwsFormatException);
    }
    await file.writeAsString('changed');
    await expectLater(source.openRead().drain<void>(), throwsFormatException);
  });

  test('串流上傳保留檔名，完整確認後才取代並保留權限', () async {
    final fs = MemorySftp()..files[_target] = [9];
    final bytes = <int>[];
    await UploadBatch().send(fs, _path, _overwrite(), onProgress: bytes.add);
    expect(bytes, [3]);
    expect(fs.files, {
      _target: [1, 2, 3],
    });
    expect(fs.operations.where((s) => s.startsWith('chmod')), [
      'chmod 600',
      'chmod 640',
    ]);
    expect(fs.operations.last, startsWith('rename $_path/.mato-'));
    expect(fs.operations.last, endsWith('.part $_target'));
  });

  test('同名檔案在預覽後才出現時，EXCL 失敗，不能刪掉別人的檔案', () async {
    final fs = MemorySftp()..files[_target] = [9];
    final choice = UploadChoice.prepare([_source('log.txt')], []).single;
    await expectLater(
      UploadBatch().send(fs, _path, choice, onProgress: (_) {}),
      throwsA(isA<SftpStatusError>()),
    );
    expect(fs.files, {
      _target: [9],
    });
    expect(fs.operations, ['open $_target']);
  });

  test('拒絕變更過或成為連結的取代目標', () async {
    for (final fs in [
      MemorySftp()..files[_target] = [7, 8],
      MemorySftp()
        ..files[_target] = [7]
        ..modes[_target] = 0xa1a0,
    ]) {
      await expectLater(
        UploadBatch().send(fs, _path, _overwrite(), onProgress: (_) {}),
        throwsFormatException,
      );
      expect(fs.operations, ['stat $_target']);
    }
  });

  test('上傳中取消會中止串流並清理暫存檔，不覆蓋、不中斷其他 SSH 工作', () async {
    final fs = MemorySftp()..files[_target] = [9];
    final batch = UploadBatch();
    final data = StreamController<Uint8List>();
    final sent = Completer<void>();
    final choice = UploadChoice.prepare(
      [UploadSource(name: 'log.txt', size: 10, openRead: () => data.stream)],
      [_existing('log.txt')],
    ).single..overwrite = true;
    final done = batch.send(
      fs,
      _path,
      choice,
      onProgress: (_) => sent.complete(),
    );
    data.add(Uint8List.fromList([1, 2]));
    await sent.future;
    batch.cancel();
    await expectLater(done, throwsA(isA<UploadCancelled>()));
    await data.close();
    expect(fs.files, {
      _target: [9],
    });
    expect(fs.operations.last, startsWith('remove $_path/.mato-'));
    final count = fs.operations.length;
    await expectLater(
      batch.send(fs, _path, choice, onProgress: (_) {}),
      throwsA(isA<UploadCancelled>()),
    );
    expect(fs.operations, hasLength(count));
  });

  test('伺服器不支援取代時保留原檔，不退回直接截斷', () async {
    final fs = MemorySftp()
      ..files[_target] = [9]
      ..failRename = true;
    await expectLater(
      UploadBatch().send(fs, _path, _overwrite(), onProgress: (_) {}),
      throwsA(isA<SftpStatusError>()),
    );
    expect(fs.files, {
      _target: [9],
    });
    expect(fs.operations.last, startsWith('remove $_path/.mato-'));
  });

  test('大小不符時回收不完整的新檔，清理失敗則顯示路徑', () async {
    for (final cleanupFailure in [false, true]) {
      final fs = MemorySftp()..failRemove = cleanupFailure;
      final choice = UploadChoice.prepare([
        _source('log.txt', size: 6),
      ], []).single;
      await expectLater(
        UploadBatch().send(fs, _path, choice, onProgress: (_) {}),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            '訊息',
            contains(cleanupFailure ? _target : '大小不符'),
          ),
        ),
      );
      expect(fs.files.containsKey(_target), cleanupFailure);
    }
  });

  testWidgets('上傳前可看主機、目錄及另存檔名，取消不開啟串流', (tester) async {
    tester.view.physicalSize = const Size(350, 600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    var reads = 0;
    final choices = UploadChoice.prepare(
      [
        UploadSource(
          name: 'log.txt',
          size: 3,
          openRead: () {
            reads++;
            return const Stream.empty();
          },
        ),
      ],
      [_existing('log.txt')],
    );
    List<UploadChoice>? approved;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () async {
                approved = await showDialog<List<UploadChoice>>(
                  context: context,
                  builder: (_) => UploadReview(
                    profile: testProfile(),
                    directory: _path,
                    choices: choices,
                  ),
                );
              },
              child: const Text('選擇'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('選擇'));
    await tester.pumpAndSettle();
    expect(find.text(testProfile().address), findsOneWidget);
    expect(find.text(_path), findsOneWidget);
    expect(find.textContaining('另存為 log (1).txt'), findsOneWidget);
    await tester.tap(find.text('log.txt'));
    await tester.pumpAndSettle();
    expect(
      tester.widget<FilledButton>(find.byType(FilledButton)).onPressed,
      isNull,
    );
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(approved, isNull);
    expect(reads, 0);
  });

  testWidgets('原生拖放只由當前 SFTP 分頁接收，不可穿透對話框', (tester) async {
    if (!desktopFileDrop) return;
    final seen = <String>[];
    final active = ValueNotifier<bool>(false);
    addTearDown(active.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ValueListenableBuilder<bool>(
            valueListenable: active,
            builder: (context, value, _) => FileDropZone(
              enabled: value,
              destination: _path,
              onFiles: (items) => seen.addAll(items.map((e) => e.path)),
              child: Center(
                child: TextButton(
                  onPressed: () => showDialog<void>(
                    context: context,
                    builder: (_) => const AlertDialog(title: Text('彈窗')),
                  ),
                  child: const Text('開啟'),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    Future<void> emit(String method, List<Object> args) async {
      await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
        'desktop_drop',
        const StandardMethodCodec().encodeMethodCall(MethodCall(method, args)),
        (_) {},
      );
      await tester.pump();
    }

    Future<void> drop() async {
      await emit('entered', [20.0, 20.0]);
      await emit('performOperation', ['/tmp/test-one']);
    }

    await drop();
    expect(seen, isEmpty);
    active.value = true;
    await tester.pump();
    expect(tester.widget<DropTarget>(find.byType(DropTarget)).enable, isTrue);
    await emit('entered', [20.0, 20.0]);
    expect(find.text('放開以預覽上傳'), findsOneWidget);
    await emit('performOperation', ['/tmp/test-two']);
    expect(seen, ['/tmp/test-two']);
    await tester.tap(find.text('開啟'));
    await tester.pumpAndSettle();
    await drop();
    expect(seen, ['/tmp/test-two']);
  });
}
