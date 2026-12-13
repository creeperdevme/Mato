import 'ssh_service.dart';

/// 一次目錄回應的本機索引。縮放、切分頁、輸入篩選字串不必重新排序，
/// 每個名稱也只做一次大小寫轉換。取得新目錄時連同舊索引一起替換。
class SftpListing {
  SftpListing(this.entries)
    : _rows = [
        for (final entry in entries)
          (entry: entry, name: entry.name.toLowerCase()),
      ];

  final List<RemoteFileEntry> entries;
  final List<({RemoteFileEntry entry, String name})> _rows;
  (String, bool)? _order;
  (String, bool)? _filter;
  List<RemoteFileEntry> _result = const [];

  List<RemoteFileEntry> visible({
    required String sort,
    required bool descending,
    required bool showHidden,
    required String query,
  }) {
    final order = (sort, descending);
    if (_order != order) {
      _rows.sort((a, b) {
        if (a.entry.isDirectory != b.entry.isDirectory) {
          return a.entry.isDirectory ? -1 : 1;
        }
        var result = switch (sort) {
          'size' => (a.entry.size ?? 0).compareTo(b.entry.size ?? 0),
          'mtime' =>
            (a.entry.modifiedTime?.millisecondsSinceEpoch ?? 0).compareTo(
              b.entry.modifiedTime?.millisecondsSinceEpoch ?? 0,
            ),
          _ => 0,
        };
        if (result == 0) result = a.name.compareTo(b.name);
        if (result == 0) result = a.entry.name.compareTo(b.entry.name);
        return descending ? -result : result;
      });
      _order = order;
      _filter = null;
    }
    final needle = query.trim().toLowerCase();
    final filter = (needle, showHidden);
    if (_filter != filter) {
      _result = [
        for (final row in _rows)
          if ((showHidden || !row.name.startsWith('.')) &&
              (needle.isEmpty || row.name.contains(needle)))
            row.entry,
      ];
      _filter = filter;
    }
    return _result;
  }
}
