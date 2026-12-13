import 'dart:async';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';

/// 測試使用 dartssh2 真正的串流 writer，將檔案控制代碼換成記憶體。
class MemorySftp implements SftpClient {
  final files = <String, List<int>>{};
  final operations = <String>[];
  final modes = <String, int>{};
  bool failRename = false;
  bool failRemove = false;

  @override
  Future<SftpFile> open(
    String path, {
    SftpFileOpenMode mode = SftpFileOpenMode.read,
  }) async {
    operations.add('open $path');
    if (mode.flag !=
        (SftpFileOpenMode.write |
                SftpFileOpenMode.create |
                SftpFileOpenMode.exclusive)
            .flag) {
      throw StateError('Unexpected non-exclusive open');
    }
    if (files.containsKey(path)) {
      throw SftpStatusError(SftpStatusCode.failure, 'already exists');
    }
    files[path] = [];
    return _MemoryFile(this, path);
  }

  @override
  Future<SftpFileAttrs> stat(String path, {bool followLink = true}) async {
    operations.add('stat $path');
    if (followLink) throw StateError('must not follow symlinks');
    final content = files[path];
    if (content == null) throw SftpStatusError(SftpStatusCode.noSuchFile, path);
    return SftpFileAttrs(
      size: content.length,
      mode: SftpFileMode.value(modes[path] ?? 0x81a0),
      modifyTime: 100,
    );
  }

  @override
  Future<void> remove(String filename) async {
    operations.add('remove $filename');
    if (failRemove) throw SftpAbortError('offline');
    files.remove(filename);
  }

  @override
  Future<void> rename(String oldPath, String newPath) async {
    operations.add('rename $oldPath $newPath');
    if (failRename) {
      throw SftpStatusError(SftpStatusCode.failure, 'rename failed');
    }
    files[newPath] = files.remove(oldPath)!;
    modes[newPath] = modes.remove(oldPath)!;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('Unexpected SFTP call: ${invocation.memberName}');
}

class _MemoryFile extends SftpFile {
  _MemoryFile(this.fs, this.path) : super(fs, Uint8List(0));
  final MemorySftp fs;
  final String path;

  @override
  Future<void> writeBytes(
    Uint8List data, {
    int offset = 0,
    int chunkSize = defaultChunkSize,
    int maxPendingRequests = defaultMaxPendingRequests,
  }) async {
    fs.operations.add('write $offset ${data.length}');
    if (fs.files[path]!.length != offset) throw StateError('wrong offset');
    fs.files[path]!.addAll(data);
  }

  @override
  Future<void> setStat(SftpFileAttrs attrs) async {
    fs.operations.add('chmod ${attrs.mode!.value.toRadixString(8)}');
    fs.modes[path] = 0x8000 | attrs.mode!.value;
  }

  @override
  Future<void> close() async {
    fs.operations.add('close $path');
  }
}
