/// 敏感資訊偵測只能當作第一道防線。終端機內容仍要由使用者預覽和選擇。
class AiContextPreview {
  const AiContextPreview({
    required this.text,
    required this.redactions,
    required this.truncated,
  });

  final String text;
  final int redactions;
  final bool truncated;

  static const terminalLimit = 6000;
  static const lineLimit = 60;
  static const _marker = '[已遮蔽]';

  static final _escapes = RegExp(
    r'\x1b(?:\[[0-?]*[ -/]*[@-~]|\][^\x07\x1b]*(?:\x07|\x1b\\)?)'
    r'|[\x00-\x08\x0b\x0c\x0e-\x1f\x7f-\x9f\u202a-\u202e\u2066-\u2069]',
  );
  static final _key = RegExp(
    r'-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----[\s\S]*?(?:-----END [A-Z0-9 ]*PRIVATE KEY-----|$)',
    caseSensitive: false,
  );
  static final _keyEnd = RegExp(
    r'-----END [A-Z0-9 ]*PRIVATE KEY-----',
    caseSensitive: false,
  );
  static final _sensitiveLine = RegExp(
    r'''((?:^|[\s"'?&;,{])(?:--?)?(?:[\w.-]{0,80}[_\-.])?(?:api[_-]?key|key|access[_-]?key(?:[_-]?id)?|authorization|proxy-authorization|bearer|cookie|set-cookie|token|password|passwd|passphrase|pwd|secret|private[_-]?key|signature|密碼|金鑰|權杖)["']?[ \t]*(?:[:=][ \t]*|[ \t]+))(.+)''',
    caseSensitive: false,
  );
  static final _tokens = RegExp(
    r'\b(?:sk-[a-zA-Z0-9_-]{8,}|gh[pousr]_[a-zA-Z0-9_]{10,}|github_pat_[a-zA-Z0-9_]{10,}|AIza[\w-]{16,}|AKIA[A-Z0-9]{16}|eyJ[\w-]+\.[\w-]+\.[\w-]+)',
  );
  static final _credentials = RegExp(
    r'\b([a-z][a-z0-9+.-]{0,30}://)[^\s/@]+@',
    caseSensitive: false,
  );

  /// 先遮蔽再截斷，避免只截到金鑰區塊中段。超過上限不切開代理對。
  factory AiContextPreview.build(
    String raw, {
    Iterable<String> secrets = const [],
    int limit = terminalLimit,
    int? lines = lineLimit,
    bool keepTail = true,
  }) {
    // 原始 NUL 已在正規化階段移除。暫時用它標記遮蔽區段，
    // 避免短密碼再次匹配替換文字，也避免同一位置被重複計數。
    const placeholder = '\x00';
    String normalize(String input) => input
        .replaceAll('\r\n', '\n')
        .replaceAll('\r', '\n')
        .replaceAll(_escapes, '');
    var text = normalize(raw).replaceAll(_key, placeholder);
    final end = _keyEnd.firstMatch(text);
    if (end != null) text = placeholder + text.substring(end.end);
    final known =
        secrets.map(normalize).where((s) => s.isNotEmpty).toSet().toList()
          ..sort((a, b) => b.length.compareTo(a.length));
    for (final secret in known) {
      text = text.replaceAll(secret, placeholder);
    }
    text = text
        .replaceAllMapped(_credentials, (m) => '${m[1]}$placeholder@')
        .replaceAllMapped(_sensitiveLine, (m) => '${m[1]}$placeholder')
        .replaceAll(_tokens, placeholder);
    final redactions = placeholder.allMatches(text).length;
    text = text.replaceAll(placeholder, _marker);

    var truncated = false;
    if (lines != null) {
      final parts = text.trimRight().split('\n');
      if (parts.length > lines) {
        truncated = true;
        text = (keepTail ? parts.skip(parts.length - lines) : parts.take(lines))
            .join('\n');
      } else {
        text = parts.join('\n');
      }
    }
    if (text.length > limit) {
      truncated = true;
      if (keepTail) {
        var begin = text.length - limit;
        if (_lowSurrogate(text.codeUnitAt(begin))) begin++;
        text = text.substring(begin);
      } else {
        var end = limit;
        if (_lowSurrogate(text.codeUnitAt(end))) end--;
        text = text.substring(0, end);
      }
    }
    return AiContextPreview(
      text: text,
      redactions: redactions,
      truncated: truncated,
    );
  }

  static bool _lowSurrogate(int unit) => unit >= 0xdc00 && unit <= 0xdfff;
}
