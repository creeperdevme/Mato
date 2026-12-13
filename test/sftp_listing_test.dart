import 'package:flutter_test/flutter_test.dart';
import 'package:mato/services/sftp_listing.dart';
import 'package:mato/services/ssh_service.dart';

void main() {
  test('先列資料夾，排序與篩選不改動來源，篩選等價時沿用結果', () {
    final entries = [
      for (final (name, size, time) in [
        ('a.txt', 10, 3),
        ('B.txt', 1, 9),
        ('中文.Txt', 1, 6),
        ('logs', 0, 0),
        ('.env', 2, 4),
      ])
        RemoteFileEntry(
          name: name,
          path: '/$name',
          isDirectory: name == 'logs',
          size: size,
          modifiedTime: DateTime.fromMillisecondsSinceEpoch(time),
        ),
    ];
    final index = SftpListing(entries);
    List<RemoteFileEntry> view({
      String sort = 'name',
      String query = '',
      bool descending = false,
      bool hidden = false,
    }) => index.visible(
      sort: sort,
      descending: descending,
      showHidden: hidden,
      query: query,
    );
    expect(view().map((e) => e.name), ['logs', 'a.txt', 'B.txt', '中文.Txt']);
    final txt = view(query: '  .TXT');
    expect(view(query: '.txt'), same(txt));
    expect(txt.map((e) => e.name), ['a.txt', 'B.txt', '中文.Txt']);
    expect(view(sort: 'size', hidden: true).map((e) => e.name), [
      'logs',
      'B.txt',
      '中文.Txt',
      '.env',
      'a.txt',
    ]);
    expect(view(sort: 'mtime', descending: true).map((e) => e.name), [
      'logs',
      'B.txt',
      '中文.Txt',
      'a.txt',
    ]);
    expect(entries.first.name, 'a.txt');
    expect(view(query: '中文').single.name, '中文.Txt');
  });

  test('多次鍵入時不再掃描來源檔名或重排', () {
    final entries = List.generate(1000, _Counted.new);
    _Counted.reads = 0;
    final listing = SftpListing(entries);
    for (final query in ['', 'r', 're', 'rep', 'repo', 'repor', 'report']) {
      expect(
        listing.visible(
          sort: 'name',
          descending: false,
          showHidden: false,
          query: query,
        ),
        hasLength(1000),
      );
    }
    expect(_Counted.reads, entries.length);
  });
}

class _Counted extends RemoteFileEntry {
  _Counted(int index)
    : super(
        name: 'report-$index',
        path: '/$index',
        isDirectory: false,
        size: null,
        modifiedTime: null,
      );

  static int reads = 0;
  @override
  String get name {
    reads++;
    return super.name;
  }
}
