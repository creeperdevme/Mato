import 'package:flutter/material.dart';

import '../utils/ai_context.dart';
import 'common.dart';

/// 終端機與 AI 之間只傳遞使用者已看過、可以再編輯的草稿。
class TerminalContextReview extends StatelessWidget {
  const TerminalContextReview({
    super.key,
    required this.preview,
    required this.selected,
    required this.destination,
  });

  final AiContextPreview preview;
  final bool selected;
  final String destination;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return AlertDialog(
      insetPadding: const EdgeInsets.all(16),
      title: Text(selected ? '預覽選取內容' : '預覽最近輸出'),
      scrollable: true,
      content: SizedBox(
        width: 560,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(destination, style: theme.textTheme.titleSmall),
            const SizedBox(height: 8),
            Text(
              [
                '${preview.text.length} 字元',
                if (preview.redactions > 0) '已遮蔽 ${preview.redactions} 處',
                if (preview.truncated) '內容已截短',
              ].join(' · '),
              style: theme.textTheme.labelMedium?.copyWith(
                color: theme.colorScheme.primary,
              ),
            ),
            const SizedBox(height: 8),
            Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: theme.colorScheme.surfaceContainerHighest,
                borderRadius: BorderRadius.circular(12),
              ),
              child: SelectableText(
                preview.text,
                maxLines: 12,
                style: monoStyle(fontSize: 13),
              ),
            ),
            const SizedBox(height: 12),
            const Text('自動遮蔽可能有遺漏。加入草稿後可再編輯，按「送出」才會傳給 AI。'),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        FilledButton.icon(
          onPressed: () => Navigator.pop(context, true),
          icon: const Icon(Icons.edit_note_rounded),
          label: const Text('加入草稿'),
        ),
      ],
    );
  }
}

/// 指令建議只提供本機編輯和複製。這個元件沒有 SSH 或終端機的操作能力。
class CommandDraftDialog extends StatefulWidget {
  const CommandDraftDialog({super.key, required this.command});
  final String command;

  @override
  State<CommandDraftDialog> createState() => _CommandDraftDialogState();
}

class _CommandDraftDialogState extends State<CommandDraftDialog> {
  late final _controller = TextEditingController(
    text: widget.command.trimRight(),
  );

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('檢視指令草稿'),
      insetPadding: const EdgeInsets.all(16),
      scrollable: true,
      content: SizedBox(
        width: 560,
        child: Column(
          children: [
            const Text('請先確認指令及目標。這裡只會複製文字，不會貼入終端機或執行。'),
            const SizedBox(height: 12),
            TextField(
              controller: _controller,
              style: monoStyle(fontSize: 13),
              minLines: 2,
              maxLines: 12,
              autocorrect: false,
              enableSuggestions: false,
              keyboardType: TextInputType.multiline,
              decoration: const InputDecoration(labelText: '可編輯的草稿'),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        FilledButton.icon(
          onPressed: () => Navigator.pop(context, _controller.text.trimRight()),
          icon: const Icon(Icons.copy_rounded),
          label: const Text('複製草稿'),
        ),
      ],
    );
  }
}
