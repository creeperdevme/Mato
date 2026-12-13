import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mato/services/ai_service.dart';
import 'package:mato/services/settings_store.dart';
import 'package:mato/services/ssh_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/fakes.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('plugins.flutter.io/path_provider');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  late Directory root;
  late SettingsStore settings;
  var available = true;

  AiHub hub() => AiHub(
    ssh: SSHService(),
    settings: settings,
    resolve: (_) async => testProfile().copyWith(host: 'example.invalid'),
    latestMetrics: (_) => null,
    clientFactory: () => MockClient(
      (_) async => http.Response.bytes(
        utf8.encode(
          jsonEncode({
            'stop_reason': 'end_turn',
            'content': [
              {'type': 'text', 'text': '離線測試完成'},
            ],
          }),
        ),
        200,
        headers: {'content-type': 'application/json'},
      ),
    ),
  );

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    settings = SettingsStore(storage: FakeSecureStorage());
    await settings.load();
    settings.aiBaseUrl = 'https://api.example.invalid';
    root = Directory.systemTemp.createTempSync('mato-chat-test');
    available = true;
    messenger.setMockMethodCallHandler(
      channel,
      (call) async =>
          available && call.method == 'getApplicationSupportDirectory'
          ? root.path
          : null,
    );
  });

  tearDown(() {
    messenger.setMockMethodCallHandler(channel, null);
    root.deleteSync(recursive: true);
  });

  test('重啟後即使尚未開啟 AI 分頁，刪除伺服器仍會清除歷史與暫存檔', () async {
    final first = hub().agentFor('1');
    await first.send('本機紀錄');
    first.dispose();
    final file = File('${root.path}/ai_chats/1.json');
    expect(await file.readAsString(), contains('離線測試完成'));
    final temp = File('${file.path}.tmp')..writeAsStringSync('unfinished');
    final other = File('${root.path}/ai_chats/2.json')
      ..writeAsStringSync('other');
    final next = hub();
    expect(await next.forget('1'), isTrue);
    expect(file.existsSync(), isFalse);
    expect(temp.existsSync(), isFalse);
    expect(other.readAsStringSync(), 'other');
    expect(await next.forget('1'), isTrue);
  });

  test('寫入與清除依順序完成，已刪除的紀錄不會在後面出現', () async {
    final active = hub();
    final agent = active.agentFor('1');
    late final Future<bool> clearing;
    agent.addListener(() {
      if (!agent.busy && agent.items.isNotEmpty) {
        clearing = Future.microtask(agent.clear);
      }
    });
    await agent.send('不該復活');
    expect(await clearing, isTrue);
    expect(agent.items, isEmpty);
    expect(File('${root.path}/ai_chats/1.json').existsSync(), isFalse);
    expect(await active.forget('1'), isTrue);
  });

  test('匯入的非標準伺服器 id 不會變成本機路徑', () async {
    final target = File('${root.path}/outside.json')
      ..writeAsStringSync('untouched');
    final active = hub();
    await active.agentFor('../outside').send('範例');
    expect(target.readAsStringSync(), 'untouched');
    expect(await active.forget('../outside'), isTrue);
    expect(target.readAsStringSync(), 'untouched');
    expect(Directory('${root.path}/ai_chats').listSync(), isEmpty);
  });

  test('無法取得本機儲存空間時回報清除失敗', () async {
    available = false;
    expect(await hub().forget('1'), isFalse);
  });
}
