part of 'ai_service.dart';

/// HTTP 只送一次，無自動重試。代理忽略 stream 而回 JSON 時也可讀取。
/// 沒收到結束標記就丟棄整輪，尤其不得把未完成的工具參數送到 SSH。
const _responseLimit = 8 * 1024 * 1024;
const _idleTimeout = Duration(seconds: 90);
const _incomplete = AiApiException('AI 回覆未完整接收，尚未執行這輪的工具。');

Future<Map<String, dynamic>> _postAi({
  required http.Client client,
  required Uri url,
  required Map<String, String> headers,
  required Map<String, dynamic> body,
  required AiProvider provider,
  required bool streaming,
  required Future<void> abort,
  required void Function(String) onText,
}) async {
  final request = http.AbortableRequest('POST', url, abortTrigger: abort)
    ..followRedirects = false
    ..headers.addAll(headers)
    ..bodyBytes = utf8.encode(
      jsonEncode({...body, if (streaming) 'stream': true}),
    );
  final response = await client.send(request).timeout(_idleTimeout);
  final status = response.statusCode;
  if (status < 200 || status >= 300) {
    // 上游錯誤內容可能回顯金鑰或整段請求，不顯示也不寫進對話紀錄。
    await response.stream.listen(null).cancel();
    final message = switch (status) {
      401 || 403 => 'API 金鑰無效或沒有權限',
      404 => '找不到端點或模型，請確認 Base URL 與模型名稱',
      429 => '請求太頻繁或額度不足，請稍後再試',
      413 => '對話內容太長，請清除對話後再試',
      400 || 422 when streaming => 'AI 服務不接受這次請求（$status），可嘗試在設定中關閉串流。',
      >= 500 => 'AI 服務暫時無法使用（$status）',
      _ => 'AI 服務回傳錯誤（$status）',
    };
    throw AiApiException(message, statusCode: status);
  }

  var size = 0;
  final chunks = response.stream
      .timeout(_idleTimeout)
      .map((chunk) {
        size += chunk.length;
        if (size > _responseLimit) {
          throw const AiApiException('AI 回覆過大，請縮小問題範圍再試。');
        }
        return chunk;
      })
      .transform(utf8.decoder);
  if (!(response.headers['content-type'] ?? '').toLowerCase().contains(
    'text/event-stream',
  )) {
    return _decodeAiObject(await chunks.join());
  }

  final stream = provider == AiProvider.anthropic
      ? _AnthropicStream(onText)
      : _OpenAiStream(onText);
  final data = <String>[];
  bool flush() {
    final payload = data.join('\n');
    data.clear();
    // 有些代理用空的 data: 事件保持連線，不是 JSON 回覆。
    return payload.trim().isNotEmpty && stream.add(payload);
  }

  await for (final line in chunks.transform(const LineSplitter())) {
    if (line.startsWith('data:')) {
      data.add(line.substring(5).trimLeft());
    } else if (line.isEmpty && data.isNotEmpty) {
      if (flush()) return stream.result();
    }
  }
  if (data.isNotEmpty && flush()) return stream.result();
  throw _incomplete;
}

Map<String, dynamic> _decodeAiObject(String body) {
  final json = jsonDecode(body);
  if (json is! Map<String, dynamic>) throw _incomplete;
  if (json['error'] != null || json['type'] == 'error') {
    throw const AiApiException('AI 服務中斷了這次回覆，請稍後再試。');
  }
  return json;
}

abstract class _AiStream {
  _AiStream(this.onText);

  final void Function(String) onText;

  bool add(String payload);
  Map<String, dynamic> result();

  int indexOf(Map<String, dynamic> data) {
    final index = data['index'];
    if (index is! int || index < 0 || index > 255) throw _incomplete;
    return index;
  }
}

class _AnthropicStream extends _AiStream {
  _AnthropicStream(super.onText);

  final _blocks = <Map<String, dynamic>>[];
  final _stop = <String, dynamic>{};
  int? _active;
  var _text = StringBuffer();
  var _arguments = StringBuffer();
  var _signature = StringBuffer();

  @override
  bool add(String payload) {
    final event = _decodeAiObject(payload);
    switch (event['type']) {
      case 'content_block_start':
        final index = indexOf(event);
        if (_active != null || index != _blocks.length) throw _incomplete;
        final block = event['content_block'] as Map<String, dynamic>;
        _blocks.add(block);
        _active = index;
        _text = StringBuffer();
        _arguments = StringBuffer();
        _signature = StringBuffer();
        if (block['type'] == 'text') {
          final initial = block['text'] as String? ?? '';
          _text.write(initial);
          if (initial.isNotEmpty) onText(initial);
        } else if (block['type'] == 'thinking') {
          _text.write(block['thinking'] ?? '');
          _signature.write(block['signature'] ?? '');
        }
      case 'content_block_delta':
        if (_active != indexOf(event)) throw _incomplete;
        final delta = event['delta'] as Map<String, dynamic>;
        final type = _blocks.last['type'];
        switch (delta['type']) {
          case 'text_delta' when type == 'text':
            final text = delta['text'] as String;
            _text.write(text);
            onText(text);
          case 'thinking_delta' when type == 'thinking':
            _text.write(delta['thinking'] as String);
          case 'signature_delta' when type == 'thinking':
            _signature.write(delta['signature'] as String);
          case 'input_json_delta' when type == 'tool_use':
            _arguments.write(delta['partial_json'] as String);
          default:
            if (type == 'tool_use') throw _incomplete;
        }
      case 'content_block_stop':
        if (_active != indexOf(event)) throw _incomplete;
        final block = _blocks.last;
        switch (block['type']) {
          case 'text':
            block['text'] = _text.toString();
          case 'thinking':
            block['thinking'] = _text.toString();
            if (_signature.isNotEmpty) {
              block['signature'] = _signature.toString();
            }
          case 'tool_use':
            if (_arguments.isNotEmpty) {
              block['input'] = jsonDecode(_arguments.toString());
            }
        }
        _active = null;
      case 'message_delta':
        final delta = event['delta'] as Map<String, dynamic>;
        if (delta['stop_reason'] != null) {
          _stop['stop_reason'] = delta['stop_reason'];
        }
        if (delta['stop_details'] != null) {
          _stop['stop_details'] = delta['stop_details'];
        }
      case 'message_stop':
        if (_active != null || _stop['stop_reason'] is! String) {
          throw _incomplete;
        }
        return true;
    }
    return false;
  }

  @override
  Map<String, dynamic> result() => {'content': _blocks, ..._stop};
}

class _OpenAiStream extends _AiStream {
  _OpenAiStream(super.onText);

  final _text = StringBuffer();
  final _functions =
      <int, ({StringBuffer id, StringBuffer name, StringBuffer args})>{};
  String? _finish;

  @override
  bool add(String payload) {
    if (payload.trim() == '[DONE]') {
      if (_finish == null) throw _incomplete;
      return true;
    }
    final event = _decodeAiObject(payload);
    final choices = event['choices'] as List?;
    if (choices == null || choices.isEmpty) return false; // usage
    final choice = choices.first as Map<String, dynamic>;
    if (choice['index'] != null && choice['index'] != 0) return false;
    if (_finish != null) throw _incomplete;
    final delta = choice['delta'] as Map<String, dynamic>? ?? const {};
    final text = delta['content'];
    if (text is String && text.isNotEmpty) {
      _text.write(text);
      onText(text);
    }
    for (final raw in delta['tool_calls'] as List? ?? const []) {
      final call = raw as Map<String, dynamic>;
      final index = indexOf(call);
      final function = call['function'] as Map? ?? const {};
      final parts = _functions.putIfAbsent(
        index,
        () => (id: StringBuffer(), name: StringBuffer(), args: StringBuffer()),
      );
      parts.id.write(call['id'] as String? ?? '');
      parts.name.write(function['name'] as String? ?? '');
      parts.args.write(function['arguments'] as String? ?? '');
    }
    _finish = choice['finish_reason'] as String?;
    return false;
  }

  @override
  Map<String, dynamic> result() {
    final calls = <Map<String, dynamic>>[];
    for (var i = 0; i < _functions.length; i++) {
      final parts = _functions[i];
      if (parts == null || parts.id.isEmpty || parts.name.isEmpty) {
        throw _incomplete;
      }
      calls.add({
        'id': parts.id.toString(),
        'type': 'function',
        'function': {
          'name': parts.name.toString(),
          'arguments': parts.args.toString(),
        },
      });
    }
    return {
      'choices': [
        {
          'finish_reason': _finish,
          'message': {
            'role': 'assistant',
            'content': _text.toString(),
            if (calls.isNotEmpty) 'tool_calls': calls,
          },
        },
      ],
    };
  }
}
