// 奇学权威库（qixue.db）归档与合并恢复（WP3 · 数据保全最高优先级）
//
// 设计要点：
//   1 不复制"正在被写入"的数据库文件。capture() 在单个 SQLite 事务内逐表读出，
//     再把数据写入一个全新的临时 SQLite 文件，得到一致的独立快照。
//   2 快照带 manifest：format_version / schema_version / 每表行数 / 时间戳。
//   3 qixue.db 作为 zip 的独立 entry（qixue.db + qixue_manifest.json）随现有
//     user_data.sqlite 归档一起走；旧档案没有这两个 entry 时跳过，导入照旧成功。
//   4 合并恢复：事件按 event_id 幂等，内容不同视为冲突并保留本地；四元组
//     （learner_id + item_id + item_version + sandbox）隔离；删除用 qx_meta 墓碑，
//     避免已删事件被旧档案复活。qx_projection 可从 qx_attempt + Core 重算。
import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:sqflite/sqflite.dart';

import '../core/qixue/qixue_bridge.dart';
import '../core/qixue/qixue_store.dart';

/// 归档中必须包含的权威表。
const List<String> kQixueBackupTables = <String>[
  'qx_attempt',
  'qx_projection',
  'qx_meta',
];

/// event_id 删除墓碑（JSON 数组）。合并时并集合并，本地墓碑优先。
const String kQixueDeletedEventsMetaKey = 'qixue.deleted_event_ids';

/// 题目判分键的 qx_meta 前缀：`prefix` + `itemId@itemVersion`。
/// 作答流程写入，恢复后用于从 qx_attempt 重建 qx_projection。
const String kQixueQuestionKeyMetaPrefix = 'qixue.question_key.';

String qixueQuestionKeyMetaKey(String itemId, String itemVersion) =>
    '$kQixueQuestionKeyMetaPrefix$itemId@$itemVersion';

/// 长期记忆保持（EXPERIMENT）的阶段与算法版本留痕键，随备份一同归档。
const String kQixueRetentionStageMetaPrefix = 'qixue.retention.stage.';
const String kQixueRetentionAlgoMetaKey = 'qixue.retention.algo';
String qixueRetentionStageMetaKey(String itemId) =>
    '$kQixueRetentionStageMetaPrefix$itemId';
String qixueRetentionAlgoMetaKey() => kQixueRetentionAlgoMetaKey;

class QixueBackupManifest {
  const QixueBackupManifest({
    required this.formatVersion,
    required this.schemaVersion,
    required this.createdAtMs,
    required this.createdAtIso,
    required this.rowCounts,
  });

  final int formatVersion;
  final int schemaVersion;
  final int createdAtMs;
  final String createdAtIso;
  final Map<String, int> rowCounts;

  Map<String, dynamic> toJson() => {
        'format_version': formatVersion,
        'schema_version': schemaVersion,
        'created_at_ms': createdAtMs,
        'created_at_iso': createdAtIso,
        'table_row_counts': rowCounts,
      };

  factory QixueBackupManifest.fromJson(Map<String, dynamic> json) {
    final counts = json['table_row_counts'];
    if (counts is! Map) {
      throw const FormatException('qixue manifest 缺少 table_row_counts');
    }
    return QixueBackupManifest(
      formatVersion: (json['format_version'] as num?)?.toInt() ?? 0,
      schemaVersion: (json['schema_version'] as num?)?.toInt() ?? 0,
      createdAtMs: (json['created_at_ms'] as num?)?.toInt() ?? 0,
      createdAtIso: json['created_at_iso']?.toString() ?? '',
      rowCounts: {
        for (final entry in counts.entries)
          entry.key.toString(): (entry.value as num?)?.toInt() ?? 0,
      },
    );
  }
}

/// 一致快照：独立 qixue.db 字节 + manifest。
class QixueBackupSnapshot {
  const QixueBackupSnapshot({
    required this.dbBytes,
    required this.manifest,
  });

  final Uint8List dbBytes;
  final QixueBackupManifest manifest;
}

/// 合并恢复报告；[changedCount] 只统计真实写入/更新，重复导入恒为 0。
class QixueMergeReport {
  const QixueMergeReport({
    this.attemptsInserted = 0,
    this.attemptsIdentical = 0,
    this.conflicts = 0,
    this.deletedSkipped = 0,
    this.projectionsInserted = 0,
    this.projectionsUpdated = 0,
    this.projectionsDeleted = 0,
    this.metaMerged = 0,
  });

  final int attemptsInserted;
  final int attemptsIdentical;
  final int conflicts;
  final int deletedSkipped;
  final int projectionsInserted;
  final int projectionsUpdated;
  final int projectionsDeleted;
  final int metaMerged;

  int get changedCount => attemptsInserted +
      projectionsInserted +
      projectionsUpdated +
      projectionsDeleted +
      metaMerged;

  Map<String, int> toJson() => {
        'attempts_inserted': attemptsInserted,
        'attempts_identical': attemptsIdentical,
        'conflicts': conflicts,
        'deleted_skipped': deletedSkipped,
        'projections_inserted': projectionsInserted,
        'projections_updated': projectionsUpdated,
        'projections_deleted': projectionsDeleted,
        'meta_merged': metaMerged,
        'changed_count': changedCount,
      };
}

/// 恢复后派生状态自检结果。
class QixueIntegrityReport {
  const QixueIntegrityReport({
    required this.attemptCount,
    required this.distinctEventIds,
    required this.projectionCount,
    required this.distinctScopes,
    required this.orphanProjections,
  });

  final int attemptCount;
  final int distinctEventIds;
  final int projectionCount;
  final int distinctScopes;
  final int orphanProjections;

  bool get ok =>
      attemptCount == distinctEventIds &&
      projectionCount == distinctScopes &&
      orphanProjections == 0;

  Map<String, int> toJson() => {
        'attempt_count': attemptCount,
        'distinct_event_ids': distinctEventIds,
        'projection_count': projectionCount,
        'distinct_scopes': distinctScopes,
        'orphan_projections': orphanProjections,
      };
}

class QixueBackup {
  QixueBackup._();

  static const int formatVersion = 1;
  static const String dbEntryName = 'qixue.db';
  static const String legacyDbEntryName = 'qixue.sqlite';
  static const String manifestEntryName = 'qixue_manifest.json';
  static const String userDbEntryName = 'user_data.sqlite';
  static const int maxSnapshotBytes = 256 * 1024 * 1024;

  /// 在单一事务内一致性读取三张权威表，写入独立的临时 SQLite 文件。
  /// 本地没有 qixue.db 时返回 null（旧设备仍按老格式备份）。
  static Future<QixueBackupSnapshot?> capture({QixueStore? store}) async {
    final active = store ?? await _openExistingStoreOrNull();
    if (active == null) return null;

    final rows = <String, List<Map<String, Object?>>>{};
    final counts = <String, int>{};
    await active.db.transaction((txn) async {
      for (final table in kQixueBackupTables) {
        if (!await _hasTable(txn, table)) continue;
        rows[table] = await txn.query(table);
        counts[table] = rows[table]!.length;
      }
    });
    if (rows.isEmpty) return null;

    final tmpDir = await getTemporaryDirectory();
    final path = p.join(
      tmpDir.path,
      'qixue_snapshot_${DateTime.now().microsecondsSinceEpoch}.db',
    );
    Database? snapshotDb;
    try {
      snapshotDb = await openDatabase(
        path,
        version: QixueStore.schemaVersion,
        onCreate: (db, version) => QixueStore.createSchema(db, version),
      );
      await snapshotDb.transaction((txn) async {
        for (final entry in rows.entries) {
          final valid = (await txn.rawQuery('PRAGMA table_info(${entry.key})'))
              .map((r) => r['name'] as String)
              .toSet();
          for (final row in entry.value) {
            final cleaned = <String, Object?>{
              for (final cell in row.entries)
                if (valid.contains(cell.key)) cell.key: cell.value,
            };
            await txn.insert(
              entry.key,
              cleaned,
              conflictAlgorithm: ConflictAlgorithm.replace,
            );
          }
        }
      });
    } finally {
      await snapshotDb?.close();
    }

    try {
      final bytes = await File(path).readAsBytes();
      if (bytes.length > maxSnapshotBytes) {
        throw const FormatException('qixue 快照过大');
      }
      final now = DateTime.now();
      return QixueBackupSnapshot(
        dbBytes: bytes,
        manifest: QixueBackupManifest(
          formatVersion: formatVersion,
          schemaVersion: QixueStore.schemaVersion,
          createdAtMs: now.millisecondsSinceEpoch,
          createdAtIso: now.toUtc().toIso8601String(),
          rowCounts: counts,
        ),
      );
    } finally {
      for (final suffix in ['', '-wal', '-shm', '-journal']) {
        final f = File('$path$suffix');
        if (await f.exists()) await f.delete();
      }
    }
  }

  /// 往既有归档追加 qixue 两个 entry；调用方负责 ZipEncoder 编码。
  static void addToArchive(Archive archive, QixueBackupSnapshot snapshot) {
    final manifestBytes = utf8.encode(jsonEncode(snapshot.manifest.toJson()));
    archive.addFile(ArchiveFile(
      dbEntryName,
      snapshot.dbBytes.length,
      snapshot.dbBytes,
    ));
    archive.addFile(ArchiveFile(
      manifestEntryName,
      manifestBytes.length,
      manifestBytes,
    ));
  }

  /// 从归档字节中读取 qixue 快照；无 qixue entry 返回 null（旧档案兼容）。
  static Future<QixueBackupSnapshot?> fromArchiveBytes(Uint8List bytes) async {
    if (bytes.isEmpty || bytes.length > maxSnapshotBytes * 2) {
      throw const FormatException('归档文件无效或过大');
    }
    if (_isSqliteMagic(bytes)) return null;
    final archive = ZipDecoder().decodeBytes(bytes);
    return fromArchive(archive);
  }

  static Future<QixueBackupSnapshot?> fromArchive(Archive archive) async {
    ArchiveFile? dbFile;
    for (final name in [dbEntryName, legacyDbEntryName]) {
      dbFile = archive.findFile(name);
      if (dbFile != null) break;
    }
    if (dbFile == null) return null;
    if (!dbFile.isFile) {
      throw const FormatException('qixue.db 归档条目无效');
    }
    final content = dbFile.content;
    if (content is! Uint8List) {
      throw const FormatException('qixue.db 归档内容读取失败');
    }
    if (content.length > maxSnapshotBytes || !_isSqliteMagic(content)) {
      throw const FormatException('qixue.db 归档内容不是有效 SQLite 数据库');
    }

    QixueBackupManifest? manifest;
    final mf = archive.findFile(manifestEntryName);
    if (mf != null) {
      final mfContent = mf.content;
      if (mfContent is! List<int>) {
        throw const FormatException('qixue manifest 内容读取失败');
      }
      try {
        manifest = QixueBackupManifest.fromJson(
          jsonDecode(utf8.decode(mfContent)) as Map<String, dynamic>,
        );
        if (manifest.formatVersion > formatVersion) {
          throw const FormatException('qixue 归档格式版本高于当前程序，请升级应用');
        }
      } on FormatException {
        rethrow;
      } catch (e) {
        throw FormatException('qixue manifest 解析失败: $e');
      }
    }

    manifest ??= await _inferManifest(content);
    return QixueBackupSnapshot(dbBytes: content, manifest: manifest);
  }

  /// 云冷备：把 user_data.sqlite 与 qixue.db 打成 zip（再交给上层 gzip+R2）。
  static Uint8List buildFullArchive({
    required Uint8List userSqliteBytes,
    QixueBackupSnapshot? qixue,
  }) {
    final archive = Archive()
      ..addFile(ArchiveFile(
        userDbEntryName,
        userSqliteBytes.length,
        userSqliteBytes,
      ));
    if (qixue != null) addToArchive(archive, qixue);
    final encoded = ZipEncoder().encode(archive);
    if (encoded == null) throw StateError('整库归档 zip 编码失败');
    return Uint8List.fromList(encoded);
  }

  /// 云冷备恢复：同时接受老格式（裸 user_data.sqlite）与新格式（zip 容器）。
  static Future<({Uint8List userBytes, QixueBackupSnapshot? qixue})>
      splitFullArchive(Uint8List bytes) async {
    if (_isSqliteMagic(bytes)) {
      return (userBytes: bytes, qixue: null);
    }
    final archive = ZipDecoder().decodeBytes(bytes);
    final userFile = archive.findFile(userDbEntryName);
    if (userFile == null || !userFile.isFile) {
      throw const FormatException('备份中未找到 user_data.sqlite');
    }
    final userContent = userFile.content;
    if (userContent is! Uint8List || !_isSqliteMagic(userContent)) {
      throw const FormatException('备份中的 user_data.sqlite 无效');
    }
    final qixue = await fromArchive(archive);
    return (userBytes: userContent, qixue: qixue);
  }

  /// "替换"恢复：关闭单例连接后整体替换本地 qixue.db，失败可回滚。
  static Future<void> replaceLocal(QixueBackupSnapshot snapshot) async {
    final dir = await getDatabasesPath();
    final target = File(p.join(dir, QixueStore.dbFileName));
    final staged = File('${target.path}.importing');
    final rollback = File('${target.path}.restore_bak');
    final tmp = await getTemporaryDirectory();
    final validatePath = p.join(
      tmp.path,
      'qixue_validate_${DateTime.now().microsecondsSinceEpoch}.db',
    );
    Database? validateDb;
    try {
      await staged.writeAsBytes(snapshot.dbBytes, flush: true);
      await File(validatePath).writeAsBytes(snapshot.dbBytes, flush: true);
      validateDb = await openDatabase(validatePath, readOnly: true);
      for (final table in kQixueBackupTables) {
        if (!await _hasTable(validateDb, table)) {
          throw StateError('qixue 快照缺少表：$table');
        }
      }
      await validateDb.close();
      validateDb = null;

      final previous = await capture();
      await QixueStore.closeAndReset();
      if (await rollback.exists()) await rollback.delete();
      if (await target.exists()) await target.copy(rollback.path);
      for (final suffix in ['-wal', '-shm', '-journal']) {
        final f = File('${target.path}$suffix');
        if (await f.exists()) await f.delete();
      }
      try {
        if (await target.exists()) await target.delete();
        await staged.copy(target.path);
        await QixueStore.open();
      } catch (e) {
        if (await rollback.exists()) {
          await rollback.copy(target.path);
        } else if (await target.exists()) {
          await target.delete();
        }
        await QixueStore.closeAndReset();
        await QixueStore.open();
        rethrow;
      }
      if (previous == null && await rollback.exists()) await rollback.delete();
    } finally {
      await validateDb?.close();
      for (final suffix in ['', '-wal', '-shm', '-journal']) {
        for (final base in [staged.path, validatePath]) {
          final f = File('$base$suffix');
          if (await f.exists()) await f.delete();
        }
      }
    }
  }

  /// "合并"恢复：事件幂等 / 冲突保留本地 / 删除墓碑 / 四元组隔离。
  static Future<QixueMergeReport> mergeLocal(
    QixueBackupSnapshot snapshot, {
    QixueStore? store,
  }) async {
    final local = store ?? await QixueStore.open();
    final tmp = await getTemporaryDirectory();
    final path = p.join(
      tmp.path,
      'qixue_merge_${DateTime.now().microsecondsSinceEpoch}.db',
    );
    Database? srcDb;
    try {
      await File(path).writeAsBytes(snapshot.dbBytes, flush: true);
      srcDb = await openDatabase(path, readOnly: true);
      for (final table in kQixueBackupTables) {
        if (!await _hasTable(srcDb, table)) {
          throw StateError('qixue 归档缺少表：$table');
        }
      }

      final srcAttempts = await srcDb.query('qx_attempt');
      final srcProjections = await srcDb.query('qx_projection');
      final srcMeta = {
        for (final r in await srcDb.query('qx_meta'))
          r['k'] as String: r['v'] as String? ?? '',
      };

      var report = const QixueMergeReport();
      await local.db.transaction((txn) async {
        final localAttempts = <String, Map<String, Object?>>{
          for (final r in await txn.query('qx_attempt'))
            r['event_id'] as String: r,
        };
        final localProjections = <String, Map<String, Object?>>{
          for (final r in await txn.query('qx_projection')) _scopeKey(r): r,
        };
        final localMeta = <String, String>{
          for (final r in await txn.query('qx_meta'))
            r['k'] as String: r['v'] as String? ?? '',
        };
        final tombstones = <String>{
          ..._decodeIds(localMeta[kQixueDeletedEventsMetaKey]),
          ..._decodeIds(srcMeta[kQixueDeletedEventsMetaKey]),
        };
        var inserted = 0, identical = 0, conflicts = 0, deletedSkip = 0;
        var projInserted = 0, projUpdated = 0, projDeleted = 0, metaMerged = 0;
        final conflictingEventIds = <String>{};
        final attemptColumns = await _columns(txn, 'qx_attempt');
        final projectionColumns = await _columns(txn, 'qx_projection');

        for (final row in srcAttempts) {
          final eid = row['event_id'] as String;
          if (tombstones.contains(eid)) {
            deletedSkip++;
            continue;
          }
          final existing = localAttempts[eid];
          if (existing == null) {
            await txn.insert(
              'qx_attempt',
              _clip(row, attemptColumns),
              conflictAlgorithm: ConflictAlgorithm.replace,
            );
            inserted++;
            continue;
          }
          if (_sameAttempt(existing, row)) {
            identical++;
          } else {
            // 同一 event_id 内容不同：保留本地权威事件，不静默覆盖。
            conflicts++;
            conflictingEventIds.add(eid);
          }
        }

        for (final row in srcProjections) {
          final key = _scopeKey(row);
          final triggerId = row['trigger_id']?.toString();
          if (triggerId != null && tombstones.contains(triggerId)) continue;
          // 冲突事件的派生调度也必须保留本地版本，避免事件与调度不一致。
          if (triggerId != null && conflictingEventIds.contains(triggerId)) {
            continue;
          }
          final existing = localProjections[key];
          if (existing == null) {
            await txn.insert(
              'qx_projection',
              _clip(row, projectionColumns),
              conflictAlgorithm: ConflictAlgorithm.replace,
            );
            projInserted++;
            continue;
          }
          final srcAt = (row['updated_at_ms'] as num?)?.toInt() ?? 0;
          final localAt = (existing['updated_at_ms'] as num?)?.toInt() ?? 0;
          if (srcAt > localAt) {
            await txn.update(
              'qx_projection',
              _clip(row, projectionColumns),
              where: QixueScope.whereClause,
              whereArgs: QixueScope(
                learnerId: row['learner_id'] as String,
                itemId: row['item_id'] as String,
                itemVersion: row['item_version'] as String,
                sandbox: (row['sandbox'] as int?) == 1,
              ).args,
            );
            projUpdated++;
          }
        }

        // 删除墓碑生效：本地已删事件对应的派生任务一并移除，防止复活。
        for (final eid in tombstones) {
          projDeleted += await txn.delete(
            'qx_projection',
            where: 'trigger_id = ?',
            whereArgs: [eid],
          );
        }

        for (final entry in srcMeta.entries) {
          if (entry.key == kQixueDeletedEventsMetaKey) continue;
          if (localMeta.containsKey(entry.key)) continue;
          await txn.insert('qx_meta', {
            'k': entry.key,
            'v': entry.value,
          }, conflictAlgorithm: ConflictAlgorithm.replace);
          metaMerged++;
        }
        await txn.insert('qx_meta', {
          'k': kQixueDeletedEventsMetaKey,
          'v': jsonEncode(tombstones.toList()..sort()),
        }, conflictAlgorithm: ConflictAlgorithm.replace);

        report = QixueMergeReport(
          attemptsInserted: inserted,
          attemptsIdentical: identical,
          conflicts: conflicts,
          deletedSkipped: deletedSkip,
          projectionsInserted: projInserted,
          projectionsUpdated: projUpdated,
          projectionsDeleted: projDeleted,
          metaMerged: metaMerged,
        );
      });
      return report;
    } finally {
      await srcDb?.close();
      for (final suffix in ['', '-wal', '-shm', '-journal']) {
        final f = File('$path$suffix');
        if (await f.exists()) await f.delete();
      }
    }
  }

  /// 从 qx_attempt 重算 qx_projection（需要 Core；判分键从 qx_meta 读取）。
  /// 归档已带 qx_projection，因此没有 Core 或判分键时保持原样，调度不丢失。
  static Future<int> rebuildProjections({
    QixueStore? store,
    QixueCore? core,
  }) async {
    if (core == null) return 0;
    final local = store ?? await QixueStore.open();
    final attempts = await local.db.query(
      'qx_attempt',
      orderBy: 'occurred_at_ms ASC, event_id ASC',
    );
    final meta = <String, String>{
      for (final r in await local.db.query('qx_meta'))
        r['k'] as String: r['v'] as String? ?? '',
    };
    final scopes = <String, List<Map<String, Object?>>>{};
    for (final row in attempts) {
      scopes
          .putIfAbsent(_scopeKey(row), () => <Map<String, Object?>>[])
          .add(row);
    }

    var rebuilt = 0;
    for (final entry in scopes.entries) {
      final first = entry.value.first;
      final itemId = first['item_id'] as String;
      final version = first['item_version'] as String;
      final keyRaw = meta[qixueQuestionKeyMetaKey(itemId, version)];
      if (keyRaw == null || keyRaw.isEmpty) continue;
      Map<String, dynamic> keyJson;
      try {
        keyJson = jsonDecode(keyRaw) as Map<String, dynamic>;
      } catch (_) {
        continue;
      }
      final events = entry.value
          .map((r) => <String, dynamic>{
                'id': r['event_id'],
                'task_id': r['task_id'],
                'item_id': r['item_id'],
                'response': r['response'],
                'confidence': r['confidence'],
                'at_ms': r['occurred_at_ms'],
              })
          .toList();
      final result = await core.project(
        index: [MapEntry(itemId, keyJson)],
        events: events,
      );
      if (result['ok'] != true) continue;
      final queue = (result['queue'] as List?) ?? const [];
      final task = queue.cast<Map<String, dynamic>?>().firstWhere(
            (t) => t != null && t['item_id'] == itemId,
            orElse: () => null,
          );
      if (task == null) continue;
      final wrong = (result['wrong'] as List?) ?? const [];
      final scope = QixueScope(
        learnerId: first['learner_id'] as String,
        itemId: itemId,
        itemVersion: version,
        sandbox: (first['sandbox'] as int?) == 1,
      );
      await local.db.transaction((txn) async {
        await local.upsertProjection(txn, {
          'learner_id': scope.learnerId,
          'item_id': scope.itemId,
          'item_version': scope.itemVersion,
          'sandbox': scope.sandboxFlag,
          'due_at_ms': task['due_at_ms'],
          'reason': task['reason'],
          'trigger_id': task['trigger_id'],
          'mistakes': wrong
              .where((w) => w is Map && w['item_id'] == itemId)
              .length,
          'updated_at_ms': DateTime.now().millisecondsSinceEpoch,
        });
      });
      rebuilt++;
    }
    return rebuilt;
  }

  /// 自检：事件唯一、四元组投影唯一、投影 trigger 可溯源。
  static Future<QixueIntegrityReport> verify({QixueStore? store}) async {
    final local = store ?? await QixueStore.open();
    final attempts = await local.db.query('qx_attempt');
    final projections = await local.db.query('qx_projection');
    final eventIds = attempts.map((r) => r['event_id']).toSet();
    final scopes = projections.map(_scopeKey).toSet();
    final orphan = projections
        .where((r) {
          final t = r['trigger_id']?.toString();
          return t != null && t.isNotEmpty && !eventIds.contains(t);
        })
        .length;
    return QixueIntegrityReport(
      attemptCount: attempts.length,
      distinctEventIds: eventIds.length,
      projectionCount: projections.length,
      distinctScopes: scopes.length,
      orphanProjections: orphan,
    );
  }

  /// 显式删除一条权威事件：写墓碑并移除其派生任务，合并时不会被旧档案复活。
  static Future<void> markAttemptDeleted(
    String eventId, {
    QixueStore? store,
  }) async {
    final local = store ?? await QixueStore.open();
    await local.db.transaction((txn) async {
      await txn.delete('qx_attempt', where: 'event_id = ?', whereArgs: [eventId]);
      await txn.delete('qx_projection',
          where: 'trigger_id = ?', whereArgs: [eventId]);
      final rows = await txn.query('qx_meta',
          where: 'k = ?', whereArgs: [kQixueDeletedEventsMetaKey]);
      final ids = _decodeIds(
        rows.isEmpty ? null : rows.first['v']?.toString(),
      )..add(eventId);
      await txn.insert('qx_meta', {
        'k': kQixueDeletedEventsMetaKey,
        'v': jsonEncode(ids.toList()..sort()),
      }, conflictAlgorithm: ConflictAlgorithm.replace);
    });
  }

  static Future<QixueStore?> _openExistingStoreOrNull() async {
    final dir = await getDatabasesPath();
    final file = File(p.join(dir, QixueStore.dbFileName));
    if (!await file.exists()) return null;
    return QixueStore.open();
  }

  static Future<Set<String>> _columns(DatabaseExecutor db, String table) async =>
      (await db.rawQuery('PRAGMA table_info($table)'))
          .map((r) => r['name'] as String)
          .toSet();

  static Future<bool> _hasTable(DatabaseExecutor db, String table) async {
    final rows = await db.rawQuery(
      "SELECT name FROM sqlite_master WHERE type='table' AND name = ?",
      [table],
    );
    return rows.isNotEmpty;
  }

  static Future<QixueBackupManifest> _inferManifest(Uint8List bytes) async {
    final tmp = await getTemporaryDirectory();
    final path = p.join(
      tmp.path,
      'qixue_manifest_${DateTime.now().microsecondsSinceEpoch}.db',
    );
    Database? db;
    try {
      await File(path).writeAsBytes(bytes, flush: true);
      db = await openDatabase(path, readOnly: true);
      final counts = <String, int>{};
      for (final table in kQixueBackupTables) {
        if (!await _hasTable(db, table)) continue;
        final r = await db.rawQuery('SELECT COUNT(*) AS c FROM $table');
        counts[table] = (r.first['c'] as int?) ?? 0;
      }
      return QixueBackupManifest(
        formatVersion: formatVersion,
        schemaVersion: 0,
        createdAtMs: 0,
        createdAtIso: '',
        rowCounts: counts,
      );
    } finally {
      await db?.close();
      for (final suffix in ['', '-wal', '-shm', '-journal']) {
        final f = File('$path$suffix');
        if (await f.exists()) await f.delete();
      }
    }
  }

  static bool _isSqliteMagic(Uint8List bytes) =>
      bytes.length >= 16 &&
      String.fromCharCodes(bytes.sublist(0, 15)) == 'SQLite format 3' &&
      bytes[15] == 0;

  static String _scopeKey(Map<String, Object?> row) => [
        row['learner_id'],
        row['item_id'],
        row['item_version'],
        row['sandbox'],
      ].map((e) => e?.toString() ?? '').join('|');

  static Map<String, Object?> _clip(
    Map<String, Object?> row,
    Set<String> valid,
  ) =>
      {
        for (final entry in row.entries)
          if (valid.contains(entry.key)) entry.key: entry.value,
      };

  /// 幂等判定忽略 committed_at_ms（不同设备提交时刻不同，但语义是同一事件）。
  static bool _sameAttempt(
    Map<String, Object?> a,
    Map<String, Object?> b,
  ) {
    const fields = <String>[
      'event_id',
      'learner_id',
      'task_id',
      'item_id',
      'item_version',
      'response',
      'confidence',
      'occurred_at_ms',
      'sandbox',
      'payload_hash',
    ];
    for (final f in fields) {
      if (a[f]?.toString() != b[f]?.toString()) return false;
    }
    return true;
  }

  static Set<String> _decodeIds(String? raw) {
    if (raw == null || raw.isEmpty) return <String>{};
    try {
      final decoded = jsonDecode(raw);
      if (decoded is List) {
        return decoded.map((e) => e.toString()).toSet();
      }
    } catch (_) {}
    return <String>{};
  }
}
