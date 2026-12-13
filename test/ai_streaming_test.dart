import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:mato/models/server_profile.dart';
import 'package:mato/services/ai_service.dart';
import 'package:mato/services/settings_store.dart';
import 'package:mato/services/ssh_service.dart';
import 'package:mato/utils/ai_context.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/ai_pump.dart';
import 'support/fakes.dart';

class _Client extends http.BaseClient {
  _Client(this.respond);
  final http.StreamedResponse Function(http.Request request) respond;
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async =>
      respond(request as http.Request);
}

class _FakeSsh extends SSHService {
  final commands = <String>[];

  @override
  Future<RemoteRunResult> run(
    ServerProfile profile,
    String command, {
    Duration timeout = const Duration(seconds: 30),
    String? stdin,
    bool interactive = false,
    int maxOutputBytes = 8 * 1024 * 1024,
  }) async {
    commands.add(command);
    return const RemoteRunResult(
      stdout:
          'ready\nAuthorization: Bearer private-value\napi_key=super-private\n',
      stderr: '',
      exitCode: 0,
    );
  }
}

http.StreamedResponse _sse(String data) => http.StreamedResponse(
  // 故意在多位元組 UTF-8 字元、CRLF、JSON 中途分包。
  Stream.fromIterable(utf8.encode(data).map((b) => [b])),
  200,
  headers: {'content-type': 'text/event-stream; charset=UTF-8'},
);

http.StreamedResponse _json(Map<String, dynamic> data, {int status = 200}) =>
    http.StreamedResponse(
      Stream.value(utf8.encode(jsonEncode(data))),
      status,
      headers: {'content-type': 'application/json'},
    );

String _event(Map<String, dynamic> data) => 'data: ${jsonEncode(data)}\r\n\r\n';
String _open(Map<String, dynamic> delta, [String? finish]) => _event({
  'choices': [
    {'index': 0, 'delta': delta, 'finish_reason': finish},
  ],
});
String _claudeText(String message) => [
  _event({
    'type': 'content_block_start',
    'index': 0,
    'content_block': {'type': 'text', 'text': ''},
  }),
  _event({
    'type': 'content_block_delta',
    'index': 0,
    'delta': {'type': 'text_delta', 'text': message},
  }),
  _event({'type': 'content_block_stop', 'index': 0}),
  _event({
    'type': 'message_delta',
    'delta': {'stop_reason': 'end_turn'},
  }),
  _event({'type': 'message_stop'}),
].join();

void main() {
  late SettingsStore settings;
  late _FakeSsh ssh;
  late List<http.Request> calls;
  late List<http.StreamedResponse> replies;

  AiAgent build({Future<ServerProfile> Function()? resolve}) {
    final agent = AiAgent(
      serverId: '1',
      ssh: ssh,
      settings: settings,
      resolveProfile: resolve ?? () async => testProfile(),
      latestMetrics: () => null,
      persist: false,
      clientFactory: () => _Client((request) {
        calls.add(request);
        return replies.removeAt(0);
      }),
    );
    addTearDown(agent.dispose);
    return agent;
  }

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    settings = SettingsStore(storage: FakeSecureStorage());
    await settings.load();
    settings.aiBaseUrl = 'https://api.example.invalid/v1';
    ssh = _FakeSsh();
    calls = [];
    replies = [];
  });

  test('遮蔽 ANSI、多行金鑰、帶密碼 URL、標頭及本機機密，保留一般輸出', () {
    final sample = AiContextPreview.build(
      '\x1b[32mhealthy\x1b[0m\nAuthorization: Bearer masked-1\n'
      '{"password": "masked-2"}\nhttps://admin:masked-3@example.invalid\n'
      '-----BEGIN OPENSSH PRIVATE KEY-----\nmasked-4\n-----END OPENSSH PRIVATE KEY-----\n'
      'AWS_SECRET_ACCESS_KEY=masked-5\nmasked-6\nlast',
      secrets: ['masked-6', ''],
    );
    expect(sample.text, startsWith('healthy\n'));
    expect(sample.text, endsWith('\nlast'));
    expect(sample.text, isNot(contains('masked-')));
    expect(sample.redactions, 6);
    expect(
      AiContextPreview.build('-----BEGIN PRIVATE KEY-----\nraw').text,
      isNot(contains('raw')),
    );
    expect(
      AiContextPreview.build('raw\n-----END PRIVATE KEY-----\nok').text,
      isNot(contains('raw')),
    );
  });

  test('重疊的已知密碼由長到短遮蔽，不會留下字尾或重複計數', () {
    final result = AiContextPreview.build(
      'same-prefix-long-tail\npassword=same-prefix\n[abc]\n',
      secrets: ['same-prefix', 'same-prefix-long-tail', '遮'],
    );
    expect(result.text, '[已遮蔽]\npassword=[已遮蔽]\n[abc]');
    expect(result.redactions, 2);
  });

  test('只留最後 60 行與 6000 字元，截斷不得切開 surrogate pair', () {
    final preview = AiContextPreview.build(
      List.generate(200, (i) => 'L$i').join('\n'),
    );
    expect(preview.truncated, isTrue);
    expect(preview.text.split('\n'), hasLength(60));
    expect(preview.text, startsWith('L140\n'));
    final long = AiContextPreview.build('a' * 100000);
    expect(long.text, hasLength(6000));
    expect(AiContextPreview.build('a🚀b', limit: 2).text, 'b');
    expect(AiContextPreview.build('a🚀b', limit: 2, keepTail: false).text, 'a');
  });

  test('OpenAI SSE：即時文字、分包 UTF-8、完整歷史，無重複訊息', () async {
    settings.aiProvider = AiProvider.openai;
    replies.add(
      _sse(
        [
          ': hello\r\n\r\ndata: \r\n\r\n',
          _open({'content': '嗨🚀'}),
          _open({'content': '完成'}, 'stop'),
          'data: [DONE]\r\n\r\n',
        ].join(),
      ),
    );
    final agent = build();
    final painted = <String>[];
    agent.liveText.addListener(() => painted.add(agent.liveText.value));
    await agent.send('測試');
    expect(painted, contains('嗨🚀'));
    expect(agent.liveText.value, isEmpty);
    expect(agent.items.map((e) => e.text), ['測試', '嗨🚀完成']);
    expect(jsonDecode(calls.single.body)['stream'], isTrue);
    expect(calls.single.followRedirects, isFalse);
    expect(agent.canRetry, isFalse);
  });

  test('Anthropic SSE：組合簽章與工具片段，舊的自動允許也不能跳過授權', () async {
    await settings.importValues({'aiAutoAll': true, 'aiAutoReads': true});
    expect(settings.exportValues().containsKey('aiAutoAll'), isFalse);
    replies.addAll([
      _sse(
        [
          _event({'type': 'message_start'}),
          _event({
            'type': 'content_block_start',
            'index': 0,
            'content_block': {'type': 'thinking', 'thinking': ''},
          }),
          _event({
            'type': 'content_block_delta',
            'index': 0,
            'delta': {'type': 'signature_delta', 'signature': 'sig'},
          }),
          _event({'type': 'content_block_stop', 'index': 0}),
          _event({
            'type': 'content_block_start',
            'index': 1,
            'content_block': {
              'type': 'tool_use',
              'id': 't0',
              'name': 'run_command',
              'input': {},
            },
          }),
          for (final json in ['{"command":"up', 'time","reason":"負載"}'])
            _event({
              'type': 'content_block_delta',
              'index': 1,
              'delta': {'type': 'input_json_delta', 'partial_json': json},
            }),
          _event({'type': 'content_block_stop', 'index': 1}),
          _event({
            'type': 'message_delta',
            'delta': {'stop_reason': 'tool_use'},
          }),
          _event({'type': 'message_stop'}),
        ].join(),
      ),
      _sse(_claudeText('完成')),
    ]);
    final agent = build();
    final approval = Completer<AiChatItem>();
    agent.addListener(() {
      if (agent.pendingApproval != null && !approval.isCompleted) {
        approval.complete(agent.pendingApproval);
      }
    });
    final done = agent.send('請查看負載');
    final item = await approval.future.timeout(const Duration(seconds: 5));
    expect(item.toolInput?['command'], 'uptime');
    expect(ssh.commands, isEmpty);
    agent.resolveApproval(true, item: AiChatItem(kind: AiItemKind.tool));
    expect(agent.pendingApproval, same(item));
    agent.resolveApproval(true, item: item);
    await done;
    expect(ssh.commands, ['uptime']);
    expect(item.toolOutput, contains('ready'));
    expect(item.toolOutput, isNot(contains('private')));
    expect(calls.last.body, isNot(contains('private-value')));
    expect(calls.last.body, contains('sig'));
    expect(agent.items.last.text, '完成');
  });

  test('OpenAI SSE 做到一半斷線：絕不執行，手動重試只送一次原問題', () async {
    settings.aiProvider = AiProvider.openai;
    replies.addAll([
      _sse(
        _open({
          'tool_calls': [
            {
              'index': 0,
              'id': 'c1',
              'function': {
                'name': 'run_command',
                'arguments': '{"command":"uptime"}',
              },
            },
          ],
        }, 'tool_calls'),
      ),
      _sse(
        [
          _open({'content': '收到'}, 'stop'),
          'data: [DONE]\n\n',
        ].join(),
      ),
    ]);
    final agent = build();
    await agent.send('查看');
    expect(agent.canRetry, isTrue);
    expect(agent.items.last.isError, isTrue);
    expect(agent.pendingApproval, isNull);
    expect(ssh.commands, isEmpty);
    await agent.retry();
    expect(calls, hasLength(2));
    expect(jsonDecode(calls.last.body)['messages'], hasLength(2));
    expect(agent.items.where((i) => i.kind == AiItemKind.user), hasLength(1));
    expect(agent.items.last.text, '收到');
    expect(agent.canRetry, isFalse);
  });

  test('不將伺服器錯誤回顯的機密寫入紀錄，換端點後不可重送舊歷史', () async {
    settings.aiStreaming = false;
    replies.addAll([
      _json({
        'error': {'message': 'private-error-response'},
      }, status: 429),
      _json({
        'content': [
          {'type': 'text', 'text': '好'},
        ],
        'stop_reason': 'end_turn',
      }),
    ]);
    final agent = build();
    await agent.send('先前的問題');
    expect(jsonDecode(calls.single.body).containsKey('stream'), isFalse);
    expect(agent.items.last.text, isNot(contains('private-error-response')));
    expect(agent.canRetry, isTrue);
    settings.aiBaseUrl = 'https://other.example.invalid';
    expect(agent.canRetry, isFalse);
    await agent.retry();
    expect(calls, hasLength(1));
    await agent.send('另一個問題');
    expect(calls.last.body, isNot(contains('先前的問題')));
    expect(agent.items.last.text, '好');
  });

  test('重試前目標主機變更，舊問題不會被重送', () async {
    var profile = testProfile();
    final agent = build(resolve: () async => profile);
    replies.add(_json({}, status: 503));
    await agent.send('僅供這台主機的問題');
    expect(agent.canRetry, isTrue);
    profile = profile.copyWith(host: 'new.example.invalid');
    await agent.retry();
    expect(calls, hasLength(1));
    expect(agent.canRetry, isFalse);
    expect(agent.items.last.text, contains('目標主機已變更'));
  });

  test('切換同一供應商的代理仍會隔離先前成功的對話', () async {
    final agent = build();
    replies.addAll([
      _sse(_claudeText('first-output')),
      _sse(_claudeText('next-output')),
    ]);
    await agent.send('first-input');
    settings.aiBaseUrl = 'https://new.example.invalid/v1';
    await agent.send('next-input');
    expect(calls.last.body, isNot(contains('first-input')));
    expect(calls.last.body, isNot(contains('first-output')));
    expect(agent.items.last.text, 'next-output');
  });

  testWidgets('每個 SSE 區塊都重設閒置時限，逾時會取消讀取而不自動重送', (tester) async {
    final controller = StreamController<List<int>>();
    addTearDown(controller.close);
    final agent = build();
    replies.add(
      http.StreamedResponse(
        controller.stream,
        200,
        headers: {'content-type': 'text/event-stream'},
      ),
    );
    final send = agent.send('測試閒置');
    await tester.pump();
    expect(controller.hasListener, isTrue);
    await tester.pump(const Duration(seconds: 70));
    controller.add(utf8.encode(': heartbeat\n\n'));
    await tester.pump();
    await tester.pump(const Duration(seconds: 70));
    expect(agent.busy, isTrue);
    await tester.pump(const Duration(seconds: 21));
    await flushAiResponse(tester);
    expect(agent.busy, isFalse);
    await send;
    expect(controller.hasListener, isFalse);
    expect(agent.items.last.text, contains('逾時'));
    expect(agent.canRetry, isTrue);
    expect(calls, hasLength(1));
    expect(ssh.commands, isEmpty);
  });

  test('保護載入期間的重複送出，停止串流後不接受延遲事件', () async {
    final profile = Completer<ServerProfile>();
    final agent = build(resolve: () => profile.future);
    final stream = StreamController<List<int>>();
    final live = Completer<void>();
    replies.add(
      http.StreamedResponse(
        stream.stream,
        200,
        headers: {'content-type': 'text/event-stream'},
      ),
    );
    final first = agent.send('one');
    await agent.send('two');
    expect(agent.busy, isTrue);
    profile.complete(testProfile());
    agent.liveText.addListener(() {
      if (agent.liveText.value.isNotEmpty && !live.isCompleted) live.complete();
    });
    stream.add(
      utf8.encode(
        _claudeText('半段').split('data: {"type":"content_block_stop"').first,
      ),
    );
    await live.future.timeout(const Duration(seconds: 5));
    agent.stop();
    await first;
    expect(agent.busy, isFalse);
    expect(agent.items.last.text, '已停止。');
    expect(agent.liveText.value, isEmpty);
    expect(calls, hasLength(1));
    await stream.close();
    expect(agent.items.where((e) => e.kind == AiItemKind.assistant), isEmpty);
  });

  http.StreamedResponse commandResponse([String command = 'uptime']) => _json({
    'stop_reason': 'tool_use',
    'content': [
      {
        'type': 'tool_use',
        'id': 'cmd-1',
        'name': 'run_command',
        'input': {'command': command, 'reason': '測試長時間操作'},
      },
    ],
  });

  test('OpenAI 多個交錯工具依 index 還原，每一個分別核准，回覆維持工具 ID', () async {
    settings.aiProvider = AiProvider.openai;
    replies.addAll([
      _sse(
        [
          _open({
            'tool_calls': [
              for (final i in [1, 0])
                {
                  'index': i,
                  'id': 'draft-$i',
                  'type': 'function',
                  'function': {'name': 'run_', 'arguments': '{"command":"'},
                },
            ],
          }),
          _open({
            'tool_calls': [
              for (final (i, command) in [(0, 'uptime'), (1, 'date')])
                {
                  'index': i,
                  'function': {
                    'name': 'command',
                    'arguments': '$command","reason":"測試"}',
                  },
                },
            ],
          }, 'tool_calls'),
          'data: [DONE]\n\n',
        ].join(),
      ),
      _sse(
        [
          _open({'content': '好'}, 'stop'),
          'data: [DONE]\n\n',
        ].join(),
      ),
    ]);
    final agent = build();
    final pending = <AiChatItem>[];
    agent.addListener(() {
      final item = agent.pendingApproval;
      if (item == null || pending.contains(item)) return;
      pending.add(item);
      scheduleMicrotask(
        () => agent.resolveApproval(pending.length == 1, item: item),
      );
    });
    await agent.send('測試');
    expect(pending.map((e) => e.toolInput?['command']), ['uptime', 'date']);
    expect(pending.last.toolStatus, AiToolStatus.denied);
    expect(ssh.commands, ['uptime']);
    final messages = jsonDecode(calls.last.body)['messages'] as List;
    expect(
      messages.where((m) => m['role'] == 'tool').map((m) => m['tool_call_id']),
      ['draft-0', 'draft-1'],
    );
    expect(agent.items.last.text, '好');
  });

  test('已核准的工具後續 API 回覆失敗時，重試不可再執行工具', () async {
    replies.addAll([commandResponse(), _json({}, status: 503)]);
    final agent = build();
    agent.addListener(() {
      final pending = agent.pendingApproval;
      if (pending != null) {
        scheduleMicrotask(() => agent.resolveApproval(true, item: pending));
      }
    });
    await agent.send('測試');
    expect(agent.canRetry, isFalse);
    expect(agent.items.last.isError, isTrue);
    await agent.retry();
    expect(ssh.commands, ['uptime']);
    expect(calls, hasLength(2));
  });

  test('等待核准時停止，遲來的允許不會再送出或執行', () async {
    replies.add(commandResponse());
    final agent = build();
    final ready = Completer<AiChatItem>();
    agent.addListener(() {
      if (agent.pendingApproval != null && !ready.isCompleted) {
        ready.complete(agent.pendingApproval);
      }
    });
    final done = agent.send('測試');
    final item = await ready.future;
    agent.stop();
    agent.resolveApproval(true, item: item);
    await done;
    expect(item.toolStatus, AiToolStatus.denied);
    expect(ssh.commands, isEmpty);
    expect(calls, hasLength(1));
    expect(agent.canRetry, isFalse);
  });

  test('核准前原伺服器指向不同主機，不在新舊主機上執行', () async {
    replies.addAll([commandResponse(), _sse(_claudeText('完成'))]);
    var profile = testProfile();
    final agent = build(resolve: () async => profile);
    agent.addListener(() {
      final item = agent.pendingApproval;
      if (item == null) return;
      profile = profile.copyWith(host: 'new.example.invalid');
      scheduleMicrotask(() => agent.resolveApproval(true, item: item));
    });
    await agent.send('測試');
    expect(ssh.commands, isEmpty);
    final item = agent.items.singleWhere((i) => i.kind == AiItemKind.tool);
    expect(item.toolStatus, AiToolStatus.denied);
    expect(item.toolDestination, testProfile().address);
    expect(item.toJson().toString(), isNot(contains(testProfile().address)));
  });

  test('指令中的雙向控制字元不提供核准，保留已拒絕紀錄', () async {
    replies.addAll([
      commandResponse('date\u202Ehidden'),
      _sse(_claudeText('已略過')),
    ]);
    final agent = build();
    var asked = false;
    agent.addListener(() {
      if (agent.pendingApproval != null) {
        asked = true;
        scheduleMicrotask(() => agent.resolveApproval(false));
      }
    });
    await agent.send('測試');
    expect(ssh.commands, isEmpty);
    expect(asked, isFalse);
    expect(agent.items[1].toolStatus, AiToolStatus.denied);
  });

  test('解析設定卡住期間仍能停止、重試；清除不會復活舊訊息', () async {
    final started = Completer<void>();
    final profile = Completer<ServerProfile>();
    final agent = build(
      resolve: () {
        if (!started.isCompleted) started.complete();
        return profile.future;
      },
    );
    final done = agent.send('保留這則問題');
    await started.future;
    agent.stop();
    await done;
    expect(agent.busy, isFalse);
    expect(agent.canRetry, isTrue);
    expect(agent.items.first.text, '保留這則問題');
    expect(calls, isEmpty);
    final second = agent.retry();
    await agent.clear();
    await second;
    profile.complete(testProfile());
    expect(calls, isEmpty);
    expect(agent.items, isEmpty);
    expect(agent.canRetry, isFalse);
  });

  test('過大的回應在解析前停止且不自動重試', () async {
    replies.add(
      http.StreamedResponse(
        Stream.value(Uint8List(8 * 1024 * 1024 + 1)),
        200,
        headers: {'content-type': 'application/json'},
      ),
    );
    final agent = build();
    await agent.send('測試');
    expect(agent.items.last.text, contains('回覆過大'));
    expect(calls, hasLength(1));
    expect(agent.canRetry, isTrue);
  });
}
