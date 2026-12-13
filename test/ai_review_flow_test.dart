import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mato/app_theme.dart';
import 'package:mato/models/server_profile.dart';
import 'package:mato/screens/ai_chat_screen.dart';
import 'package:mato/services/ai_service.dart';
import 'package:mato/services/settings_store.dart';
import 'package:mato/services/ssh_service.dart';
import 'package:mato/widgets/ai_review.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/ai_pump.dart';
import 'support/fakes.dart';

class _NoCommands extends SSHService {
  int runCount = 0;

  @override
  Future<RemoteRunResult> run(
    ServerProfile profile,
    String command, {
    Duration timeout = const Duration(seconds: 30),
    String? stdin,
    bool interactive = false,
    int maxOutputBytes = 8 * 1024 * 1024,
  }) async {
    runCount++;
    throw StateError('指令草稿不應呼叫 SSH');
  }
}

void main() {
  test('AI 目的地只顯示主機與連接埠，不顯示帳密、路徑或查詢參數', () async {
    SharedPreferences.setMockInitialValues({});
    final settings = SettingsStore(storage: FakeSecureStorage());
    await settings.load();
    expect(settings.aiDestination, 'Anthropic');
    settings.aiBaseUrl =
        'https://demo:local-test@example.invalid:9090/private?token=sample';
    expect(settings.aiDestination, 'example.invalid:9090');
  });

  testWidgets('建議與終端機內容加入同一份草稿，按下送出才呼叫 API；Shell 區塊只供檢視', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final settings = SettingsStore(storage: FakeSecureStorage());
    await settings.load();
    settings.aiBaseUrl = 'https://api.example.invalid:8443/v1';
    final ssh = _NoCommands();
    final profile = testProfile().copyWith(host: 'example.invalid');
    final requests = <http.Request>[];
    final hub = AiHub(
      ssh: ssh,
      settings: settings,
      resolve: (_) async => profile,
      latestMetrics: (_) => null,
      persist: false,
      clientFactory: () => MockClient((request) async {
        requests.add(request);
        return http.Response.bytes(
          utf8.encode(
            jsonEncode({
              'stop_reason': 'end_turn',
              'content': [
                {
                  'type': 'text',
                  'text': '先確認檔案系統的容量。以下是唯讀指令草稿：\n```bash\ndf -h /srv\n```\n檢查使用率和可用空間，再決定要不要整理。',
                },
              ],
            }),
          ),
          200,
          headers: {'content-type': 'application/json'},
        );
      }),
    );
    final draft = ValueNotifier<String?>(null);
    addTearDown(draft.dispose);
    addTearDown(hub.agentFor(profile.id).dispose);
    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<SettingsStore>.value(value: settings),
          Provider<AiHub>.value(value: hub),
        ],
        child: MaterialApp(
          theme: buildTheme(defaultAccentColor, Brightness.light),
          home: Scaffold(
            body: AiChatScreen(profile: profile, draft: draft),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('api.example.invalid:8443'), findsOneWidget);
    const suggestion = '幫我檢查這台伺服器的健康狀況';
    await tester.tap(find.text(suggestion));
    await tester.pumpAndSettle();
    draft.value = '終端機輸出：\n> /srv usage: 88%\n> token=[已遮蔽]';
    await tester.pumpAndSettle();
    expect(draft.value, isNull);
    final composed = tester
        .widget<TextField>(find.byType(TextField))
        .controller!
        .text;
    expect(composed, startsWith(suggestion));
    expect(composed, contains('usage: 88%'));
    expect(requests, isEmpty);
    await tester.tap(find.byTooltip('送出'));
    await flushAiResponse(tester);
    await tester.pumpAndSettle();
    final messages = jsonDecode(requests.single.body)['messages'] as List;
    expect(messages.single['content'].first['text'], composed);
    await tester.tap(find.byTooltip('檢視指令草稿'));
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<CommandDraftDialog>(find.byType(CommandDraftDialog))
          .command
          .trim(),
      'df -h /srv',
    );
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(ssh.runCount, 0);
    expect(requests, hasLength(1));
  });
}
