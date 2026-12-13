// Run with flutter test --reporter expanded tool/sftp_filter_benchmark.dart.
// Same fixture works on main c95270c and on the feature branch.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mato/models/server_profile.dart';
import 'package:mato/screens/file_manager_screen.dart';
import 'package:mato/services/settings_store.dart';
import 'package:mato/services/ssh_service.dart';
import 'package:provider/provider.dart';

class _Entry extends RemoteFileEntry {
  _Entry(int i)
    : super(
        name: 'report-${(i * 7919) % 10000}.log',
        path: '/sample/$i',
        isDirectory: false,
        size: i,
        modifiedTime: null,
      );

  static int reads = 0;

  @override
  String get name {
    reads++;
    return super.name;
  }
}

class _Ssh extends SSHService {
  final entries = List.generate(10000, _Entry.new);

  @override
  Future<String> homeDirectory(ServerProfile profile) async => '/sample';

  @override
  Future<List<RemoteFileEntry>> listDirectory(
    ServerProfile profile,
    String path, {
    bool sortByName = true,
  }) async => entries;
}

void main() {
  testWidgets('synthetic 10k directory / six filter edits', (tester) async {
    await tester.pumpWidget(
      MultiProvider(
        providers: [
          Provider<SSHService>.value(value: _Ssh()),
          ChangeNotifierProvider(create: (_) => SettingsStore()),
        ],
        child: MaterialApp(
          home: Scaffold(
            body: FileManagerScreen(
              profile: ServerProfile(
                id: 'sample',
                name: 'sample',
                host: 'example.invalid',
                port: 22,
                username: 'demo',
                createdAt: DateTime(2026),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('篩選'));
    await tester.pumpAndSettle();
    final times = <int>[];
    final counts = <int>[];
    for (var round = 0; round < 8; round++) {
      _Entry.reads = 0;
      final elapsed = Stopwatch()..start();
      for (final query in ['r', 're', 'rep', 'repo', 'repor', 'report']) {
        await tester.enterText(find.byType(TextField), query);
        await tester.pump();
      }
      elapsed.stop();
      if (round > 0) {
        times.add(elapsed.elapsedMicroseconds);
        counts.add(_Entry.reads);
      }
    }
    times.sort();
    counts.sort();
    debugPrint(
      '10k files, 6 edits, 1 warmup + 7 runs. name getter calls: $counts; wall time (µs): $times',
    );
  });
}
