// 奇学学习数据 CSV 导出（WP3）
//
// 两张表：学习汇总 + 逐次作答明细。数据源复用 getAnsweredRecordsInRange，
// 并从 qixue.db（权威事件 / 投影）与 user_data.sqlite 教学表补全字段。
// 字段缺失一律留空，不推测、不编造；不输出令牌、密钥或模型配置。
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:sqflite/sqflite.dart';

import '../core/qixue/qixue_store.dart';
import '../db/database_helper.dart';
import '../models/answer_statistics.dart';

class QixueCsvBundle {
  const QixueCsvBundle({
    required this.summaryCsv,
    required this.detailCsv,
  });

  final String summaryCsv;
  final String detailCsv;

  /// Excel（含中文 Windows）需要 BOM 才能正确识别 UTF-8。
  Uint8List get summaryBytes => utf8.encode('\uFEFF$summaryCsv');
  Uint8List get detailBytes => utf8.encode('\uFEFF$detailCsv');
}

class QixueCsvExport {
  QixueCsvExport._();

  static const List<String> summaryHeader = <String>[
    '题库ID',
    '学习目标',
    '学科ID',
    '章节ID',
    '题目ID',
    '题目版本',
    '作答次数',
    '正确次数',
    '正确率',
    '有效用时(毫秒)',
    '首次作答时间',
    '末次作答时间',
    '复习到期时间',
    '复测次数',
    '教学触发次数',
    '即时回忆次数',
  ];

  static const List<String> detailHeader = <String>[
    '题库ID',
    '学习目标',
    '学科ID',
    '章节ID',
    '题目ID',
    '题目版本',
    '作答时间',
    '作答类型',
    '结果',
    '用户答案',
    '自信度',
    '有效用时(毫秒)',
    '复习到期时间',
    '复测时间',
    '复测结果',
    '教学触发',
    '即时回忆',
  ];

  static Future<QixueCsvBundle> build({
    required int startMs,
    required int endMs,
    String? bankId,
    QixueStore? qixueStore,
  }) async {
    final records = await getAnsweredRecordsInRange(
      startMs: startMs,
      endMs: endMs,
      bankId: bankId,
    );
    final userDb = await UserDBHelper().database;

    final titles = await _activityTitles(userDb, records);
    final qStore = qixueStore ?? await _openQixueOrNull();
    final attempts = qStore == null
        ? <Map<String, Object?>>[]
        : await qStore.db.query(
            'qx_attempt',
            where: 'occurred_at_ms >= ? AND occurred_at_ms < ?',
            whereArgs: [startMs, endMs],
            orderBy: 'occurred_at_ms ASC, event_id ASC',
          );
    final projections = qStore == null
        ? <Map<String, Object?>>[]
        : await qStore.db.query('qx_projection');
    final projByScope = <String, Map<String, Object?>>{
      for (final row in projections) _scopeKey(row): row,
    };

    final teaching = await _teachingByEvent(userDb);
    final recalls = await _recallsByTeaching(userDb);
    final laterActivities = await _laterActivities(userDb, records, startMs);

    final usedAttempts = <String>{};
    final detail = <List<Object?>>[];
    for (final r in records) {
      Map<String, Object?>? attempt;
      for (final a in attempts) {
        final eid = a['event_id'] as String?;
        if (usedAttempts.contains(eid)) continue;
        if (a['item_id']?.toString() != r.questionId) continue;
        final at = (a['occurred_at_ms'] as num?)?.toInt() ?? 0;
        if ((at - r.timestamp).abs() <= 120000) {
          attempt = a;
          usedAttempts.add(eid ?? '');
          break;
        }
      }

      final scopeKey = attempt == null
          ? null
          : _scopeKey(attempt);
      final proj = scopeKey == null ? null : projByScope[scopeKey];
      final dueMs = proj == null ? null : (proj['due_at_ms'] as num?)?.toInt();
      final recheck = _recheckFor(laterActivities, r.questionId, dueMs, r.timestamp);
      final evId = attempt?['event_id']?.toString() ?? '';
      final ev = teaching[evId] ?? _teachingForScope(teaching, r, attempt);
      final recallText = ev == null
          ? ''
          : (recalls[ev['id']?.toString()] ?? '');

      detail.add(<Object?>[
        r.bankId,
        attempt?['task_id']?.toString() ?? '',
        r.subjectId ?? '',
        r.chapterId ?? '',
        r.questionId,
        attempt?['item_version']?.toString() ?? '',
        _iso(r.timestamp),
        titles[r.activityId] ?? '',
        r.isRight ? '正确' : '错误',
        r.userAnswer,
        attempt?['confidence']?.toString() ?? '',
        r.durationMs,
        dueMs == null ? '' : _iso(dueMs),
        recheck.$1 == null ? '' : _iso(recheck.$1!),
        recheck.$2,
        ev == null
            ? ''
            : [
                ev['band']?.toString() ?? '',
                ev['action']?.toString() ?? '',
              ].where((s) => s.isNotEmpty).join('/'),
        recallText,
      ]);
    }

    // 只在 qixue.db 里有权威事件、但没有对应刷题流水时补一行；字段缺失留空。
    for (final a in attempts) {
      if (usedAttempts.contains(a['event_id'] as String?)) continue;
      final proj = projByScope[_scopeKey(a)];
      final dueMs = proj == null ? null : (proj['due_at_ms'] as num?)?.toInt();
      final itemId = a['item_id']?.toString() ?? '';
      final at = (a['occurred_at_ms'] as num?)?.toInt();
      final ev = teaching[a['event_id']?.toString() ?? ''];
      final recallText = ev == null
          ? ''
          : (recalls[ev['id']?.toString()] ?? '');
      detail.add(<Object?>[
        bankId ?? '',
        a['task_id']?.toString() ?? '',
        '',
        '',
        itemId,
        a['item_version']?.toString() ?? '',
        at == null ? '' : _iso(at),
        '',
        '',
        '',
        a['confidence']?.toString() ?? '',
        '',
        dueMs == null ? '' : _iso(dueMs),
        '',
        '',
        ev == null
            ? ''
            : [
                ev['band']?.toString() ?? '',
                ev['action']?.toString() ?? '',
              ].where((s) => s.isNotEmpty).join('/'),
        recallText,
      ]);
    }

    detail.sort((a, b) => a[6].toString().compareTo(b[6].toString()));

    final summary = _summarize(detail);
    return QixueCsvBundle(
      summaryCsv: encodeRows(summaryHeader, summary),
      detailCsv: encodeRows(detailHeader, detail),
    );
  }

  /// 标准 CSV：引号包裹、双写内引号；不输出 BOM（由 bundle 统一加）。
  static String encodeRows(
    List<String> header,
    List<List<Object?>> rows,
  ) {
    final buffer = StringBuffer()..writeln(_csvLine(header));
    for (final row in rows) {
      buffer.writeln(_csvLine(row.map(_text).toList()));
    }
    return buffer.toString();
  }

  static Future<void> save(
    QixueCsvBundle bundle, {
    String baseName = 'qixue-study',
  }) async {
    Directory? dir = await getExternalStorageDirectory();
    dir ??= await getApplicationDocumentsDirectory();
    final now = DateTime.now();
    String stamp(int n) => n.toString().padLeft(2, '0');
    final tag = '${now.year}${stamp(now.month)}${stamp(now.day)}'
        '-${stamp(now.hour)}${stamp(now.minute)}${stamp(now.second)}';
    await File(p.join(dir.path, '${baseName}-summary-$tag.csv'))
        .writeAsBytes(bundle.summaryBytes, flush: true);
    await File(p.join(dir.path, '${baseName}-detail-$tag.csv'))
        .writeAsBytes(bundle.detailBytes, flush: true);
  }

  static List<List<Object?>> _summarize(List<List<Object?>> detail) {
    final groups = <String, List<List<Object?>>>{};
    for (final row in detail) {
      final key = [
        row[0], row[2], row[3], row[4], row[5],
      ].map((e) => e?.toString() ?? '').join('|');
      groups.putIfAbsent(key, () => <List<Object?>>[]).add(row);
    }
    final summary = <List<Object?>>[];
    for (final rows in groups.values) {
      final first = rows.first;
      var correct = 0, duration = 0, rechecks = 0, teach = 0, recall = 0;
      String? firstAt, lastAt, due;
      String goal = '';
      for (final r in rows) {
        if (r[8] == '正确') correct++;
        duration += (r[11] as num?)?.toInt() ?? 0;
        if (_text(r[13]).isNotEmpty) rechecks++;
        if (_text(r[15]).isNotEmpty) teach++;
        if (_text(r[16]).isNotEmpty) recall++;
        final at = _text(r[6]);
        if (at.isNotEmpty) {
          firstAt ??= at;
          lastAt = at;
        }
        due ??= _text(r[12]).isEmpty ? null : _text(r[12]);
        if (goal.isEmpty) goal = _text(r[1]);
      }
      summary.add(<Object?>[
        first[0],
        goal,
        first[2],
        first[3],
        first[4],
        first[5],
        rows.length,
        correct,
        rows.isEmpty ? '' : (correct * 100 / rows.length).toStringAsFixed(1),
        duration,
        firstAt ?? '',
        lastAt ?? '',
        due ?? '',
        rechecks,
        teach,
        recall,
      ]);
    }
    return summary;
  }

  static Future<Map<String, String>> _activityTitles(
    Database db,
    List<AnsweredRecordItem> records,
  ) async {
    final ids = records.map((r) => r.activityId).where((s) => s.isNotEmpty).toSet();
    if (ids.isEmpty) return <String, String>{};
    final has = await db.rawQuery(
      "SELECT name FROM sqlite_master WHERE type='table' AND name='Activities'",
    );
    if (has.isEmpty) return <String, String>{};
    final placeholders = List.filled(ids.length, '?').join(',');
    final rows = await db.rawQuery(
      'SELECT id, title FROM Activities WHERE id IN ($placeholders)',
      ids.toList(),
    );
    return {
      for (final r in rows) r['id']?.toString() ?? '': r['title']?.toString() ?? '',
    };
  }

  static Future<Map<String, Map<String, Object?>>> _teachingByEvent(
    Database db,
  ) async {
    final has = await db.rawQuery(
      "SELECT name FROM sqlite_master WHERE type='table' AND name='TeachingEvents'",
    );
    if (has.isEmpty) return <String, Map<String, Object?>>{};
    final rows = await db.query('TeachingEvents', limit: 20000);
    final result = <String, Map<String, Object?>>{};
    for (final r in rows) {
      final trigger = r['trigger_event_id']?.toString();
      if (trigger != null && trigger.isNotEmpty) result[trigger] = r;
    }
    return result;
  }

  static Map<String, Object?>? _teachingForScope(
    Map<String, Map<String, Object?>> teaching,
    AnsweredRecordItem record,
    Map<String, Object?>? attempt,
  ) {
    if (attempt == null) return null;
    final at = (attempt['occurred_at_ms'] as num?)?.toInt() ?? record.timestamp;
    Map<String, Object?>? best;
    var bestDelta = 1 << 62;
    for (final e in teaching.values) {
      if (e['item_id']?.toString() != record.questionId) continue;
      if (e['learner_id']?.toString() != attempt['learner_id']?.toString()) {
        continue;
      }
      if (e['item_version']?.toString() !=
          attempt['item_version']?.toString()) {
        continue;
      }
      final created = (e['created_at'] as num?)?.toInt() ?? 0;
      if (created > at) continue;
      final delta = at - created;
      if (delta < bestDelta) {
        bestDelta = delta;
        best = e;
      }
    }
    return best;
  }

  static Future<Map<String, String>> _recallsByTeaching(Database db) async {
    final has = await db.rawQuery(
      "SELECT name FROM sqlite_master WHERE type='table' AND name='TeachingRecall'",
    );
    if (has.isEmpty) return <String, String>{};
    final rows = await db.query('TeachingRecall', limit: 20000);
    final result = <String, String>{};
    for (final r in rows) {
      final key = r['teaching_id']?.toString() ?? '';
      final text = r['raw_text']?.toString() ?? '';
      result[key] = result[key] == null || result[key]!.isEmpty
          ? text
          : '${result[key]}\n$text';
    }
    return result;
  }

  static Future<Map<String, List<(int, bool)>>> _laterActivities(
    Database db,
    List<AnsweredRecordItem> records,
    int startMs,
  ) async {
    final ids = records.map((r) => r.questionId).where((s) => s.isNotEmpty).toSet();
    if (ids.isEmpty) return <String, List<(int, bool)>>{};
    final placeholders = List.filled(ids.length, '?').join(',');
    final rows = await db.rawQuery(
      'SELECT question_id, timestamp, is_right FROM Activities '
      'WHERE question_id IN ($placeholders) AND timestamp >= ? '
      'ORDER BY timestamp ASC',
      [...ids.toList(), startMs],
    );
    final result = <String, List<(int, bool)>>{};
    for (final r in rows) {
      final qid = r['question_id']?.toString() ?? '';
      result.putIfAbsent(qid, () => <(int, bool)>[]).add((
        (r['timestamp'] as num?)?.toInt() ?? 0,
        r['is_right'] == '1' || r['is_right'] == 1,
      ));
    }
    return result;
  }

  static (int?, String) _recheckFor(
    Map<String, List<(int, bool)>> later,
    String questionId,
    int? dueMs,
    int answeredAt,
  ) {
    if (dueMs == null) return (null, '');
    final rows = later[questionId] ?? const <(int, bool)>[];
    for (final r in rows) {
      if (r.$1 <= answeredAt || r.$1 < dueMs) continue;
      return (r.$1, r.$2 ? '正确' : '错误');
    }
    return (null, '');
  }

  static Future<QixueStore?> _openQixueOrNull() async {
    final dir = await getDatabasesPath();
    final file = File(p.join(dir, QixueStore.dbFileName));
    if (!await file.exists()) return null;
    return QixueStore.open();
  }

  static String _iso(int ms) =>
      DateTime.fromMillisecondsSinceEpoch(ms).toIso8601String();

  static String _scopeKey(Map<String, Object?> row) => [
        row['learner_id'],
        row['item_id'],
        row['item_version'],
        row['sandbox'],
      ].map((e) => e?.toString() ?? '').join('|');

  static String _text(Object? v) => v == null ? '' : v.toString();

  static String _csvLine(List<String> cells) => cells
      .map((c) => '"${c.replaceAll('"', '""')}"')
      .join(',');
}
