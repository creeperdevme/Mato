import 'dart:io';

import 'package:desktop_drop/desktop_drop.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';

import '../models/server_profile.dart';
import '../services/sftp_upload.dart';
import '../utils/format.dart';
import 'common.dart';

bool get desktopFileDrop =>
    Platform.isWindows || Platform.isLinux || Platform.isMacOS;

/// 將 OS 拖放限制在目前可見的 SFTP 分頁；IndexedStack 也會保留背景分頁。
class FileDropZone extends StatefulWidget {
  const FileDropZone({
    super.key,
    required this.enabled,
    required this.destination,
    required this.onFiles,
    required this.child,
  });

  final bool enabled;
  final String destination;
  final ValueChanged<List<DropItem>> onFiles;
  final Widget child;

  @override
  State<FileDropZone> createState() => _FileDropZoneState();
}

class _FileDropZoneState extends State<FileDropZone> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    if (!desktopFileDrop) return widget.child;
    final enabled = widget.enabled && ModalRoute.isCurrentOf(context) == true;
    final scheme = Theme.of(context).colorScheme;
    return DropTarget(
      enable: enabled,
      onDragEntered: (_) => setState(() => _hover = true),
      onDragExited: (_) {
        // DropTarget 在 didUpdateWidget 停用時也會發出離開事件。
        if (enabled && _hover) {
          setState(() => _hover = false);
        } else {
          _hover = false;
        }
      },
      onDragDone: (event) {
        if (enabled) widget.onFiles(event.files);
      },
      child: Stack(
        fit: StackFit.expand,
        children: [
          widget.child,
          if (_hover && enabled)
            IgnorePointer(
              child: Container(
                margin: const EdgeInsets.all(8),
                padding: const EdgeInsets.all(20),
                decoration: BoxDecoration(
                  color: scheme.primaryContainer.withValues(alpha: 0.96),
                  borderRadius: BorderRadius.circular(20),
                  border: Border.all(width: 2, color: scheme.primary),
                ),
                child: Center(
                  child: SingleChildScrollView(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          Icons.drive_folder_upload_outlined,
                          color: scheme.onPrimaryContainer,
                          size: 48,
                        ),
                        const SizedBox(height: 8),
                        Text(
                          '放開以預覽上傳',
                          style: Theme.of(context).textTheme.titleMedium,
                        ),
                        const SizedBox(height: 4),
                        Text(
                          widget.destination,
                          style: monoStyle(fontSize: 13),
                          textAlign: TextAlign.center,
                        ),
                        const SizedBox(height: 8),
                        const Text('確認前不會傳送檔案'),
                      ],
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// macOS 的安全範圍要涵蓋預覽及整段串流；取消或出錯也必須釋放。
Future<void> withUploadSources(
  List<DropItem>? dropped,
  Future<void> Function(List<UploadSource>) use,
) async {
  final sources = <UploadSource>[];
  final scopes = <DropItem>[];
  try {
    if (dropped == null) {
      final files = await FilePicker.pickFiles(dialogTitle: '選擇要上傳的檔案');
      if (files.isEmpty) return;
      if (files.length > maxUploadFiles) {
        throw const FormatException('一次最多可上傳 $maxUploadFiles 個檔案。');
      }
      for (final file in files) {
        sources.add(
          UploadSource(
            name: file.name,
            size: await file.length(),
            openRead: file.readAsByteStream,
          ),
        );
      }
    } else {
      if (dropped.isEmpty || dropped.length > maxUploadFiles) {
        throw const FormatException('請一次拖放 1 到 $maxUploadFiles 個本機檔案。');
      }
      for (final item in dropped) {
        if (item is DropItemDirectory) {
          throw const FormatException('不支援拖放資料夾，請選擇其中的檔案。');
        }
        final bookmark = item.extraAppleBookmark;
        if (Platform.isMacOS &&
            bookmark != null &&
            bookmark.isNotEmpty &&
            await DesktopDrop.instance.startAccessingSecurityScopedResource(
              bookmark: bookmark,
            )) {
          scopes.add(item);
        }
        sources.add(await UploadSource.local(item.path));
      }
    }
    await use(sources);
  } finally {
    for (final item in scopes) {
      try {
        await DesktopDrop.instance.stopAccessingSecurityScopedResource(
          bookmark: item.extraAppleBookmark!,
        );
      } catch (_) {
        // 單一 bookmark 釋放失敗不應阻止其他檔案釋放，或重試已完成的傳輸。
      }
    }
  }
}

class UploadReview extends StatefulWidget {
  const UploadReview({
    super.key,
    required this.profile,
    required this.directory,
    required this.choices,
  });

  final ServerProfile profile;
  final String directory;
  final List<UploadChoice> choices;

  @override
  State<UploadReview> createState() => _UploadReviewState();
}

class _UploadReviewState extends State<UploadReview> {
  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final selected = widget.choices.where((e) => e.selected).toList();
    final replacing = selected.where((e) => e.overwrite).length;
    final size = selected.any((e) => e.source.size == null)
        ? '大小未知'
        : formatBytes(selected.fold<int>(0, (n, e) => n + e.source.size!));

    return AlertDialog(
      insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 24),
      title: const Text('確認上傳'),
      contentPadding: const EdgeInsets.fromLTRB(20, 12, 20, 0),
      content: SizedBox(
        width: 500,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Flexible(
              flex: 2,
              child: SingleChildScrollView(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      widget.profile.name,
                      style: theme.textTheme.titleMedium,
                    ),
                    Text(
                      widget.profile.address,
                      style: monoStyle(fontSize: 13),
                    ),
                    SelectableText(
                      widget.directory,
                      style: monoStyle(
                        fontSize: 14,
                        color: theme.colorScheme.primary,
                      ),
                    ),
                  ],
                ),
              ),
            ),
            const Divider(),
            Flexible(
              flex: 5,
              child: ListView.builder(
                shrinkWrap: true,
                itemCount: widget.choices.length,
                itemBuilder: (context, index) {
                  final choice = widget.choices[index];
                  final source = choice.source;
                  return CheckboxListTile(
                    key: ValueKey(index),
                    controlAffinity: ListTileControlAffinity.leading,
                    contentPadding: EdgeInsets.zero,
                    value: choice.selected,
                    onChanged: (value) =>
                        setState(() => choice.selected = value == true),
                    title: Text(source.name),
                    subtitle: Text(
                      [
                        if (source.size != null)
                          formatBytes(source.size!)
                        else
                          '大小未知',
                        if (choice.overwrite)
                          '覆蓋遠端檔案'
                        else if (choice.name != source.name)
                          '另存為 ${choice.name}',
                      ].join(' · '),
                      style: choice.overwrite
                          ? TextStyle(color: theme.colorScheme.error)
                          : null,
                    ),
                    secondary: !choice.canReplace
                        ? null
                        : PopupMenuButton<bool>(
                            tooltip: '處理同名檔案',
                            enabled: choice.selected,
                            initialValue: choice.overwrite,
                            onSelected: (value) =>
                                setState(() => choice.overwrite = value),
                            itemBuilder: (_) => [
                              PopupMenuItem(
                                value: false,
                                child: Text('保留兩者：${choice.copyName}'),
                              ),
                              const PopupMenuItem(
                                value: true,
                                child: Text('覆蓋遠端檔案'),
                              ),
                            ],
                          ),
                  );
                },
              ),
            ),
            const Divider(),
            Text(
              '已選 ${selected.length} / ${widget.choices.length} 個 · $size',
              style: theme.textTheme.labelLarge,
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        FilledButton(
          style: replacing == 0
              ? null
              : FilledButton.styleFrom(
                  backgroundColor: theme.colorScheme.error,
                ),
          onPressed: selected.isEmpty
              ? null
              : () => Navigator.pop(context, selected),
          child: Text(replacing == 0 ? '開始上傳' : '上傳並覆蓋 $replacing 個檔案'),
        ),
      ],
    );
  }
}
