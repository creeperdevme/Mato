import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:uuid/uuid.dart';

import '../utils/shell.dart';
import 'ssh_service.dart';

const maxUploadFiles = 256;

final _unsafePath = RegExp(
  r'[\x00-\x1f\x7f-\x9f\u061c\u200e\u200f\u2028-\u202e\u2066-\u2069\ufeff]',
);

void checkUploadDirectory(String path) {
  if (!path.startsWith('/') || _unsafePath.hasMatch(path)) {
    throw const FormatException('目的地不是絕對路徑或含有不可見的控制字元，請改選其他目錄。');
  }
}

void _checkName(String name) {
  if (name.trim().isEmpty ||
      name == '.' ||
      name == '..' ||
      name.contains('/') ||
      name.contains('\\') ||
      _unsafePath.hasMatch(name)) {
    throw const FormatException('檔名含有路徑或不可見的控制字元，請重新命名後再上傳。');
  }
}

/// 僅保存來源，不在選檔、拖放或顯示預覽時讀取檔案內容。
class UploadSource {
  UploadSource({
    required this.name,
    required this.size,
    required this.openRead,
  }) {
    _checkName(name);
    if (size != null && size! < 0) throw const FormatException('無法取得檔案大小。');
  }

  final String name;
  final int? size;
  final Stream<Uint8List> Function() openRead;

  static Future<UploadSource> local(String path) async {
    final file = File(path);
    if (!file.isAbsolute ||
        path.startsWith('//') ||
        path.startsWith(r'\\') ||
        (Platform.isWindows && path.indexOf(':', 2) != -1)) {
      throw const FormatException('只能拖放本機檔案，不支援網址或網路路徑。');
    }
    Future<FileStat> inspect() async {
      if (await FileSystemEntity.type(path, followLinks: false) !=
          FileSystemEntityType.file) {
        throw const FormatException('請選擇一般檔案，不支援資料夾、連結或無法讀取的項目。');
      }
      final stat = await file.stat();
      // Unix 上部分特殊檔案（例如 FIFO）也可能回報為 file。
      if (stat.type != FileSystemEntityType.file ||
          (!Platform.isWindows && stat.mode & 0xf000 != 0x8000)) {
        throw const FormatException('不支援特殊檔案。');
      }
      return stat;
    }

    final initial = await inspect();
    Future<void> validate() async {
      final current = await inspect();
      if (initial.size != current.size ||
          initial.modified != current.modified) {
        throw const FormatException('本機檔案已變更，請重新確認。');
      }
    }

    return UploadSource(
      name: file.uri.pathSegments.last,
      size: initial.size,
      openRead: () async* {
        await validate();
        yield* file.openRead().cast<Uint8List>();
        await validate();
      },
    );
  }
}

/// 每個來源預先保留一個不與遠端或其他來源衝突的目標名稱。
/// 即使之後取消勾選其他項目，已顯示的目標也不會變。
class UploadChoice {
  UploadChoice._(this.source, this.copyName, this.conflict);

  final UploadSource source;
  final String copyName;
  final RemoteFileEntry? conflict;
  bool selected = true;
  bool overwrite = false;

  bool get canReplace =>
      conflict != null && !conflict!.isDirectory && !conflict!.isSymlink;

  String get name => overwrite && canReplace ? source.name : copyName;

  static List<UploadChoice> prepare(
    List<UploadSource> sources,
    List<RemoteFileEntry> entries,
  ) {
    if (sources.isEmpty || sources.length > maxUploadFiles) {
      throw const FormatException('請一次選擇 1 到 $maxUploadFiles 個檔案。');
    }
    final remote = {for (final item in entries) item.name: item};
    final used = {...remote.keys, for (final source in sources) source.name};
    final seen = <String>{};
    final choices = <UploadChoice>[];
    for (final source in sources) {
      final name = source.name;
      final first = seen.add(name);
      final conflict = first ? remote[name] : null;
      var target = name;
      if (!first || conflict != null) {
        final dot = name.lastIndexOf('.');
        final stem = dot > 0 ? name.substring(0, dot) : name;
        final suffix = dot > 0 ? name.substring(dot) : '';
        var i = 1;
        do {
          target = '$stem (${i++})$suffix';
        } while (!used.add(target));
      }
      choices.add(UploadChoice._(source, target, conflict));
    }
    return choices;
  }
}

class UploadCancelled implements Exception {
  const UploadCancelled();
}

/// 一次確認的批次共用一個取消信號。不要關閉其他分頁共用的 SSH 連線。
class UploadBatch {
  bool _cancelled = false;
  SftpFileWriter? _writer;
  bool get cancelled => _cancelled;

  void cancel() {
    if (_cancelled) return;
    _cancelled = true;
    final writer = _writer;
    if (writer != null) {
      // abort 會先完成 writer.done；之後的關檔、清理仍由 send 負責。
      unawaited(writer.abort().catchError((Object _) {}));
    }
  }

  void _check() {
    if (_cancelled) throw const UploadCancelled();
  }

  /// 不存在的檔案用 EXCL 建立，避免預覽後出現的同名檔被覆蓋。
  /// 只有明確要求取代才在同一目錄建立暫存檔，完成後才 rename；
  /// 不支援取代的 SFTP 伺服器會安全失敗，不先刪除舊檔。
  Future<void> send(
    SftpClient sftp,
    String directory,
    UploadChoice choice, {
    required void Function(int sent) onProgress,
  }) async {
    _check();
    checkUploadDirectory(directory);
    final source = choice.source;
    final target = joinRemotePath(directory, choice.name);
    final existing = choice.overwrite && choice.canReplace
        ? choice.conflict
        : null;
    final path = existing == null
        ? target
        : joinRemotePath(directory, '.mato-${const Uuid().v4()}.part');

    Future<int> checkTarget(RemoteFileEntry original) async {
      final attrs = await sftp.stat(target, followLink: false);
      if (!attrs.isFile ||
          original.size != attrs.size ||
          original.mode != (attrs.mode!.value & 0x1ff) ||
          original.modifiedTime?.millisecondsSinceEpoch !=
              (attrs.modifyTime == null ? null : attrs.modifyTime! * 1000)) {
        throw const FormatException('遠端檔案已變更，請重新整理後再試。');
      }
      return attrs.mode!.value & 0x1ff;
    }

    final mode = existing == null ? null : await checkTarget(existing);
    _check();
    final file = await sftp.open(
      path,
      mode:
          SftpFileOpenMode.create |
          SftpFileOpenMode.write |
          SftpFileOpenMode.exclusive,
    );
    try {
      try {
        if (mode != null) {
          await file.setStat(
            SftpFileAttrs(mode: const SftpFileMode.value(0x180)),
          );
        }
        _check();
        final writer = _writer = file.write(
          source.openRead(),
          onProgress: onProgress,
        );
        try {
          await writer.done;
        } finally {
          _writer = null;
        }
        _check();
        if (source.size != null && writer.progress != source.size) {
          throw const FormatException('傳輸大小不符，請重新選擇檔案。');
        }
        if (mode != null) {
          await file.setStat(SftpFileAttrs(mode: SftpFileMode.value(mode)));
        }
      } finally {
        await file.close();
      }
      _check();
      if (existing != null) {
        await checkTarget(existing);
        _check();
        await sftp.rename(path, target);
      }
    } catch (error) {
      try {
        await sftp.remove(path);
      } catch (_) {
        throw FormatException('無法確認清理結果，請檢查遠端檔案：$path');
      }
      rethrow;
    }
  }
}
