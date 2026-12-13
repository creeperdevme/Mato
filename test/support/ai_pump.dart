import 'package:flutter_test/flutter_test.dart';

/// 先讓假 HTTP 送出待處理的區塊。Dart Stream.timeout 的訂閱取消可能
/// 排入外層 Zone 的 microtask；只推進 WidgetTester 的虛擬時鐘不會結束它。
/// 不使用固定的真實等待時間，也不略過對回應或核准狀態的檢查。
Future<void> flushAiResponse(WidgetTester tester) async {
  await tester.pump();
  await tester.runAsync(() => Future<void>.delayed(Duration.zero));
  await tester.pump();
}
