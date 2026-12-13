import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mato/models/server_profile.dart';
import 'package:mato/screens/terminal_screen.dart';
import 'package:mato/services/script_store.dart';
import 'package:mato/services/settings_store.dart';
import 'package:mato/services/ssh_service.dart';
import 'package:mato/services/terminal_hub.dart';
import 'package:mato/widgets/ai_review.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xterm/xterm.dart';

import 'support/fakes.dart';

/// 不真的連線：lease 一進來就丟例外，終端機分頁仍會建好（畫面與選取可測）。
class _NoConnectSsh extends SSHService {
  @override
  Future<SshLease> lease(
    ServerProfile profile, {
    bool interactive = true,
    ConnectProgress? onProgress,
  }) async => throw const SshException('測試環境不連線');
}

Future<void> _settle(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 100));
}

Future<TerminalHub> _pumpTerminal(
  WidgetTester tester, {
  ValueChanged<String>? onAskAi,
}) async {
  SharedPreferences.setMockInitialValues({});
  final settings = SettingsStore(storage: FakeSecureStorage());
  await settings.load();
  final scripts = ScriptStore();
  final hub = TerminalHub(_NoConnectSsh());
  await tester.pumpWidget(
    MultiProvider(
      providers: [
        ChangeNotifierProvider.value(value: settings),
        ChangeNotifierProvider.value(value: scripts),
        ChangeNotifierProvider.value(value: hub),
      ],
      child: MaterialApp(
        home: Scaffold(
          body: TerminalScreen(profile: testProfile(), onAskAi: onAskAi),
        ),
      ),
    ),
  );
  await _settle(tester);
  await _settle(tester);
  return hub;
}

void main() {
  testWidgets('終端機需先預覽、遮蔽再明確加入草稿，取消不傳遞', (tester) async {
    final drafts = <String>[];
    final hub = await _pumpTerminal(tester, onAskAi: drafts.add);
    final session = hub.sessionsOf('1').single;
    session.terminal.write(
      '\r\nworking\r\npassword=private-test\r\nsecret\r\n',
    );
    Future<void> preview() async {
      await tester.tap(find.byTooltip('更多'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('交給 AI 助理'));
      await tester.pumpAndSettle();
      expect(find.byType(TerminalContextReview), findsOneWidget);
      final dialog = tester.widget<TerminalContextReview>(
        find.byType(TerminalContextReview),
      );
      expect(dialog.preview.text, contains('working'));
      expect(dialog.preview.text, isNot(contains('private-test')));
      expect(dialog.preview.text, isNot(contains('secret')));
      expect(drafts, isEmpty);
    }

    await preview();
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(drafts, isEmpty);
    await preview();
    await tester.tap(find.text('加入草稿'));
    await tester.pumpAndSettle();
    expect(drafts.single, contains('> working'));
    expect(drafts.single, isNot(contains('private-test')));
    expect(drafts.single, contains('[已遮蔽]'));
  });

  testWidgets('指令建議可編輯或取消，不直接寫入終端機', (tester) async {
    String? result;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () async {
                result = await showDialog<String>(
                  context: context,
                  builder: (_) => const CommandDraftDialog(command: 'date\n'),
                );
              },
              child: const Text('開啟草稿'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('開啟草稿'));
    await tester.pumpAndSettle();
    expect(
      tester.widget<TextField>(find.byType(TextField)).controller!.text,
      'date',
    );
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(result, isNull);
    await tester.tap(find.text('開啟草稿'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'date -u\n');
    await tester.tap(find.text('複製草稿'));
    await tester.pumpAndSettle();
    expect(result, 'date -u');
  });

  testWidgets('開啟終端機後程式化聚焦也會開文字輸入連線（IME 可用）', (tester) async {
    final hub = await _pumpTerminal(tester);

    final session = hub.sessionsOf('1').single;
    expect(session, isNotNull);
    // 舊問題：xterm 只在使用者點擊取得焦點時才開輸入連線，程式化聚焦會
    // 「看得到、打不了字」。現在手動補開，注音等 IME 才接得上。
    final state = tester.state<TerminalViewState>(find.byType(TerminalView));
    expect(state.hasInputConnection, isTrue);
  });

  testWidgets('選取模式：拖曳選字、點一下清除、長按選單字', (tester) async {
    final hub = await _pumpTerminal(tester);
    final session = hub.sessionsOf('1').single;
    // 連線失敗的假 SSH 也會先寫一行「正在連線到 …」進終端機（第 0 行）。
    expect(session.terminal.buffer.getText(), contains('正在連線到'));

    // 開啟選取模式。
    await tester.tap(find.byTooltip('選取模式（拖曳或長按選取文字）'));
    await _settle(tester);
    expect(find.text('選取模式：拖曳或長按選取文字，點一下清除'), findsOneWidget);

    // 拖曳經過第一行：xterm 內建手勢的拖曳選字只支援滑鼠，觸控拖曳原本
    // 會被捲動搶走；選取模式下由外層手勢驅動，手指也能選。
    final topLeft = tester.getTopLeft(find.byType(TerminalView));
    final y = topLeft.dy + 14;
    await tester.dragFrom(Offset(topLeft.dx + 12, y), const Offset(600, 0));
    await _settle(tester);
    expect(session.selectedText, contains('連線到'));

    // 點一下清除選取。
    await tester.tapAt(Offset(topLeft.dx + 100, y));
    await _settle(tester);
    expect(session.selectedText, isNull);

    // 長按選單字（xterm 原本對中文字（寬字元）會選出空字串，這裡驗證有修好）。
    await tester.longPressAt(Offset(topLeft.dx + 15, y));
    await _settle(tester);
    expect(session.selectedText, isNotNull);
    expect(session.selectedText, contains('正'));

    // 離開選取模式後提示列消失。
    await tester.tap(find.byTooltip('離開選取模式'));
    await _settle(tester);
    expect(find.text('選取模式：拖曳或長按選取文字，點一下清除'), findsNothing);
  });
}
