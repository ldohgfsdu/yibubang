// WP3 验收：qixue.db 一致快照、合并恢复幂等/隔离/删除、CSV 字段与行数。
import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite/sqflite.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:yibubang/core/qixue/qixue_store.dart';
import 'package:yibubang/core/qixue/qixue_task_repository.dart';
import 'package:yibubang/db/database_helper.dart';
import 'package:yibubang/db/qixue_backup.dart';
import 'package:yibubang/db/qixue_teaching_store.dart';
import 'package:yibubang/db/record_sync_service.dart';
import 'package:yibubang/services/qixue_csv_export.dart';

import 'qixue_fake_core.dart';
import 'qixue_test_env.dart';

const pathChannel = MethodChannel('plugins.flutter.io/path_provider');

Map<String, Object?> attemptRow(
  String id, {
  String learner = 'L1',
  String item = 'Q1',
  String version = 'v1',
  int sandbox = 1,
  String response = '1',
  String confidence = 'certain',
  String task = 'practice',
  int at = 1000,
}) =>
    {
      'event_id': id,
      'learner_id': learner,
      'task_id': task,
      'item_id': item,
      'item_version': version,
      'response': response,
      'confidence': confidence,
      'occurred_at_ms': at,
      'sandbox': sandbox,
      'payload_hash': 'hash-$id',
      'committed_at_ms': 2000,
    };

Map<String, Object?> projectionRow(
  String id, {
  String learner = 'L1',
  String item = 'Q1',
  String version = 'v1',
  int sandbox = 1,
  int due = 9000,
}) =>
    {
      'learner_id': learner,
      'item_id': item,
      'item_version': version,
      'sandbox': sandbox,
      'due_at_ms': due,
      'reason': 'WRONG',
      'trigger_id': id,
      'mistakes': 1,
      'updated_at_ms': 3000,
    };

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late String originalPath;

  setUpAll(() async {
    initSqflite();
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    originalPath = await getDatabasesPath();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(pathChannel, (call) async {
      if (call.method == 'getTemporaryDirectory' ||
          call.method == 'getApplicationDocumentsDirectory' ||
          call.method == 'getExternalStorageDirectory' ||
          call.method == 'getDatabasesPath') {
        return dir.path;
      }
      throw MissingPluginException(call.method);
    });
    SharedPreferences.setMockInitialValues({'activeBankId': 'bankA'});
  });

  tearDownAll(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(pathChannel, null);
    await databaseFactory.setDatabasesPath(originalPath);
  });

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('wp3_qixue_');
    await databaseFactory.setDatabasesPath(dir.path);
  });

  tearDown(() async {
    await UserDBHelper().close();
    await dir.delete(recursive: true);
  });

  test('W1 归档含 qixue 三表、manifest 行数与快照内容一致', () async {
    final store = await freshStore(tag: 'wp3_capture');
    await store.db.insert('qx_attempt', attemptRow('E1'));
    await store.db.insert('qx_projection', projectionRow('E1'));
    await store.db.insert('qx_meta', {
      'k': 'last_event_id',
      'v': 'E1',
    });

    final snapshot = await QixueBackup.capture(store: store);
    expect(snapshot, isNotNull);
    expect(snapshot!.manifest.formatVersion, QixueBackup.formatVersion);
    expect(snapshot.manifest.schemaVersion, QixueStore.schemaVersion);
    expect(snapshot.manifest.rowCounts, {
      'qx_attempt': 1,
      'qx_projection': 1,
      'qx_meta': 1,
    });
    expect(snapshot.manifest.createdAtMs, greaterThan(0));

    final archive = Archive();
    QixueBackup.addToArchive(archive, snapshot);
    final bytes = Uint8List.fromList(ZipEncoder().encode(archive)!);
    expect(archive.findFile('qixue.db'), isNotNull);
    expect(archive.findFile('qixue_manifest.json'), isNotNull);

    final parsed = await QixueBackup.fromArchiveBytes(bytes);
    expect(parsed, isNotNull);
    expect(parsed!.manifest.rowCounts, snapshot.manifest.rowCounts);

    final restoredPath = '${dir.path}/restored_qixue.db';
    await File(restoredPath).writeAsBytes(parsed.dbBytes, flush: true);
    final restored = await databaseFactory.openDatabase(restoredPath,
        options: OpenDatabaseOptions(readOnly: true));
    addTearDown(() async => restored.close());
    final attempts = await restored.query('qx_attempt');
    expect(attempts.single['event_id'], 'E1');
    expect(attempts.single['confidence'], 'certain');
    expect((await restored.query('qx_projection')).single['due_at_ms'], 9000);
    expect((await restored.query('qx_meta')).single['v'], 'E1');
  });

  test('W2 合并导入幂等：重复导入不重复计数', () async {
    final source = await freshStore(tag: 'wp3_src');
    await source.db.insert('qx_attempt', attemptRow('E1'));
    await source.db.insert('qx_projection', projectionRow('E1'));
    await source.db.insert('qx_meta', {'k': 'goal', 'v': '冲刺备考'});
    final snapshot = await QixueBackup.capture(store: source);

    final local = await freshStore(tag: 'wp3_local');
    final first = await QixueBackup.mergeLocal(snapshot!, store: local);
    expect(first.attemptsInserted, 1);
    expect(first.projectionsInserted, 1);
    expect(first.changedCount, greaterThan(0));

    final second = await QixueBackup.mergeLocal(snapshot, store: local);
    expect(second.changedCount, 0);
    expect(second.attemptsIdentical, 1);
    expect((await local.db.query('qx_attempt')).length, 1);
    expect((await local.db.query('qx_projection')).length, 1);

    final integrity = await QixueBackup.verify(store: local);
    expect(integrity.ok, isTrue, reason: jsonEncode(integrity.toJson()));
    final task = await QixueTaskRepository(local)
        .taskOf('L1', 'Q1', 'v1', sandbox: true);
    expect(task, isNotNull);
    expect(task!.dueAtMs, 9000);
  });

  test('W3 合并处理冲突、删除墓碑与 learner/version/sandbox 隔离', () async {
    final source = await freshStore(tag: 'wp3_src_iso');
    await source.db.insert('qx_attempt', attemptRow('E1'));
    await source.db.insert('qx_attempt',
        attemptRow('E2', learner: 'L2', at: 1001, response: '0'));
    await source.db.insert('qx_attempt',
        attemptRow('E3', version: 'v2', at: 1002));
    await source.db.insert('qx_attempt',
        attemptRow('E4', sandbox: 0, at: 1003));
    await source.db.insert('qx_attempt',
        attemptRow('EDEL', item: 'Q2', at: 1004));
    for (final row in [
      projectionRow('E1'),
      projectionRow('E2', learner: 'L2'),
      projectionRow('E3', version: 'v2'),
      projectionRow('E4', sandbox: 0),
      projectionRow('EDEL', item: 'Q2'),
    ]) {
      await source.db.insert('qx_projection', row);
    }
    final snapshot = await QixueBackup.capture(store: source);

    final local = await freshStore(tag: 'wp3_local_iso');
    await local.db.insert('qx_attempt', attemptRow('E1', response: '0'));
    await local.db.insert('qx_projection', projectionRow('E1'));
    await QixueBackup.markAttemptDeleted('EDEL', store: local);

    final report = await QixueBackup.mergeLocal(snapshot!, store: local);
    expect(report.conflicts, 1);
    expect(report.deletedSkipped, 1);
    expect(report.attemptsInserted, 3);

    final attempts = await local.db.query('qx_attempt');
    expect(attempts.length, 4);
    expect(attempts.firstWhere((r) => r['event_id'] == 'E1')['response'], '0',
        reason: '冲突保留本地');
    expect(attempts.any((r) => r['event_id'] == 'EDEL'), isFalse,
        reason: '已删除事件不被旧档案复活');

    final scopes = <String>{
      for (final r in await local.db.query('qx_projection'))
        '${r['learner_id']}|${r['item_id']}|${r['item_version']}|${r['sandbox']}',
    };
    expect(scopes, {
      'L1|Q1|v1|1',
      'L2|Q1|v1|1',
      'L1|Q1|v2|1',
      'L1|Q1|v1|0',
    });
    final integrity = await QixueBackup.verify(store: local);
    expect(integrity.ok, isTrue, reason: jsonEncode(integrity.toJson()));
  });

  test('W4 CSV 两张表字段与行数正确，且无令牌', () async {
    final userDb = await UserDBHelper().database;
    await QixueTeachingStore.install(userDb);
    for (final row in [
      {
        'id': 'a1',
        'title': 'NewAnswer',
        'description': '{}',
        'timestamp': 1000,
        'bank_id': 'bankA',
        'question_id': 'Q1',
        'subject_id': 'S1',
        'chapter_id': 'C1',
        'is_right': '1',
        'duration': 1500,
      },
      {
        'id': 'a2',
        'title': 'ReviewAnswer',
        'description': '{}',
        'timestamp': 4000,
        'bank_id': 'bankA',
        'question_id': 'Q2',
        'subject_id': 'S2',
        'chapter_id': 'C2',
        'is_right': '0',
        'duration': 800,
      },
    ]) {
      await userDb.insert('Activities', row);
    }
    await userDb.insert('Question', {
      'id': 'Q1',
      'chapter_id': 'C1',
      'chapter_parent_id': 'S1',
      'status': 1,
      'user_answer': '1',
      'collection': 0,
      'cut_question': '0',
    });

    final store = await freshStore(tag: 'wp3_csv');
    await store.db.insert('qx_attempt', attemptRow('E1'));
    await store.db.insert('qx_projection', projectionRow('E1'));
    await store.db.insert('qx_meta', {'k': 'goal', 'v': '冲刺备考'});

    await userDb.insert('TeachingEvents', {
      'id': 'ev1',
      'learner_id': 'L1',
      'item_id': 'Q1',
      'item_version': 'v1',
      'sandbox': 1,
      'trigger_event_id': 'E1',
      'band': 'singleError',
      'personalized': 1,
      'high_confidence_error': 0,
      'keep_unknown': 0,
      'status': 'generated',
      'evidence_ids': '[]',
      'citations': '[]',
      'validation_status': 'pending',
      'created_at': 1100,
    });
    await userDb.insert('TeachingRecall', {
      'id': 'rc1',
      'teaching_id': 'ev1',
      'learner_id': 'L1',
      'item_id': 'Q1',
      'item_version': 'v1',
      'sandbox': 1,
      'raw_text': '闭卷回忆内容',
      'scoring_points': '[]',
      'created_at': 1200,
    });
    await userDb.close();

    final bundle = await QixueCsvExport.build(
      startMs: 0,
      endMs: 10000,
      bankId: 'bankA',
      qixueStore: store,
    );
    final detailLines = bundle.detailCsv.trim().split('\n');
    final summaryLines = bundle.summaryCsv.trim().split('\n');
    expect(detailLines.length, 3, reason: '表头 + 2 条作答明细');
    expect(summaryLines.length, 3, reason: '表头 + 2 组汇总');
    expect(QixueCsvExport.detailHeader.length, 17);
    expect(QixueCsvExport.summaryHeader.length, 16);

    final detail = detailLines.join('\n');
    expect(detail, contains('bankA'));
    expect(detail, contains('Q1'));
    expect(detail, contains('v1'));
    expect(detail, contains('certain'));
    expect(detail, contains('singleError'));
    expect(detail, contains('闭卷回忆内容'));
    expect(detail, isNot(contains('Bearer')));
    expect(detail, isNot(contains('deviceToken')));

    final rows = const CsvCodec().decode(bundle.detailCsv);
    expect(rows.length, 3);
    expect(rows.first.length, 17);
    final q1 = rows.firstWhere((r) => r[4] == 'Q1');
    expect(q1[7], 'NewAnswer', reason: '作答类型来自流水');
    expect(q1[8], '正确');
    expect(q1[10], 'certain', reason: '自信度来自 qx_attempt');
    expect(q1[11], '1500', reason: '有效用时来自流水');
    expect(q1[12], DateTime.fromMillisecondsSinceEpoch(9000).toIso8601String());
    expect(q1[15], 'singleError');
    expect(q1[16], '闭卷回忆内容');
    final q2 = rows.firstWhere((r) => r[4] == 'Q2');
    expect(q2[8], '错误');
    expect(q2[10], '', reason: '缺失字段留空不虚构');
    expect(q2[16], '');
  });

  test('W5 importMerge 兼容旧档案，并合并新档案中的 qixue entry', () async {
    final userDb = await UserDBHelper().database;
    await userDb.insert('Question', {
      'id': 'Q1',
      'status': 1,
      'user_answer': '1',
      'collection': 0,
      'cut_question': '0',
    });
    final localStore = await QixueStore.open();
    addTearDown(() async => QixueStore.closeAndReset());
    await localStore.db.insert('qx_attempt', attemptRow('E1'));

    await userDb.rawQuery('PRAGMA wal_checkpoint(TRUNCATE)');
    await userDb.close();
    final userBytes = await File(p.join(dir.path, 'user_data.sqlite')).readAsBytes();

    Archive legacyArchive = Archive();
    legacyArchive.addFile(ArchiveFile(
      'user_data.sqlite',
      userBytes.length,
      userBytes,
    ));
    final legacyZip = Uint8List.fromList(ZipEncoder().encode(legacyArchive)!);
    final legacyCount = await RecordSyncService.importMerge(legacyZip);
    expect(legacyCount, greaterThanOrEqualTo(0));
    expect((await QixueStore.open()).db.query('qx_attempt').then((r) => r.length),
        completion(1), reason: '旧档案无 qixue entry 时跳过，不丢本地事件');

    final source = await freshStore(tag: 'wp3_zip_src');
    await source.db.insert('qx_attempt',
        attemptRow('E2', at: 2000, item: 'Q2', response: '0'));
    await source.db.insert('qx_projection', projectionRow('E2', item: 'Q2'));
    final snapshot = await QixueBackup.capture(store: source);

    final newArchive = Archive()
      ..addFile(ArchiveFile('user_data.sqlite', userBytes.length, userBytes));
    QixueBackup.addToArchive(newArchive, snapshot!);
    final newZip = Uint8List.fromList(ZipEncoder().encode(newArchive)!);
    final count = await RecordSyncService.importMerge(newZip);
    expect(count, greaterThan(0));
    final attempts = await (await QixueStore.open()).db.query('qx_attempt');
    expect(attempts.length, 2);
    expect(attempts.map((r) => r['event_id']), containsAll(['E1', 'E2']));
    expect((await QixueBackup.verify(store: await QixueStore.open())).ok, isTrue);
  });

  test('W7 从 qx_attempt 重算投影，调度不丢失不重复', () async {
    final store = await freshStore(tag: 'wp3_rebuild');
    await store.db.insert('qx_attempt', attemptRow('E1', response: '0'));
    await store.db.insert('qx_meta', {
      'k': qixueQuestionKeyMetaKey('Q1', 'v1'),
      'v': jsonEncode({
        'system': 'single',
        'option_count': 4,
        'answer_index': 1,
        'answer_indices': <int>[],
      }),
    });

    final rebuilt = await QixueBackup.rebuildProjections(
      store: store,
      core: FakeCore(answerIndex: 1),
    );
    expect(rebuilt, 1);
    final projection = await store.findProjection(const QixueScope(
      learnerId: 'L1',
      itemId: 'Q1',
      itemVersion: 'v1',
      sandbox: true,
    ));
    expect(projection, isNotNull);
    expect(projection!['reason'], 'WRONG');
    expect(projection['due_at_ms'], 1000 + 24 * 60 * 60 * 1000);
    expect(projection['mistakes'], 1);
    final integrity = await QixueBackup.verify(store: store);
    expect(integrity.ok, isTrue, reason: jsonEncode(integrity.toJson()));
  });

  test('W8 替换恢复整体换入 qixue.db 并重新开库', () async {
    final local = await QixueStore.open();
    addTearDown(() async => QixueStore.closeAndReset());
    await local.db.insert('qx_attempt', attemptRow('LOCAL'));

    final source = await freshStore(tag: 'wp3_replace_src');
    await source.db.insert('qx_attempt', attemptRow('SRC', at: 3000));
    await source.db.insert('qx_projection', projectionRow('SRC'));
    final snapshot = await QixueBackup.capture(store: source);

    await QixueBackup.replaceLocal(snapshot!);
    final reopened = await QixueStore.open();
    final attempts = await reopened.db.query('qx_attempt');
    expect(attempts.length, 1);
    expect(attempts.single['event_id'], 'SRC');
    expect((await QixueBackup.verify(store: reopened)).ok, isTrue);
  });

  test('W6 云冷备容器新旧格式均可拆分', () async {
    final magic = Uint8List.fromList([...utf8.encode('SQLite format 3'), 0]);
    final legacy = await QixueBackup.splitFullArchive(magic);
    expect(legacy.qixue, isNull);
    expect(legacy.userBytes, magic);

    final source = await freshStore(tag: 'wp3_cloud');
    await source.db.insert('qx_attempt', attemptRow('E1'));
    final snapshot = await QixueBackup.capture(store: source);
    final zipped = QixueBackup.buildFullArchive(
      userSqliteBytes: magic,
      qixue: snapshot,
    );
    final split = await QixueBackup.splitFullArchive(zipped);
    expect(split.userBytes, magic);
    expect(split.qixue, isNotNull);
    expect(split.qixue!.manifest.rowCounts['qx_attempt'], 1);
  });
}

/// 复用 archive 的能力不足，测试里用一个最小 CSV 解析器（匹配本服务的引号规则）。
class CsvCodec {
  const CsvCodec();

  List<List<String>> decode(String text) {
    final rows = <List<String>>[];
    final row = <String>[];
    final cell = StringBuffer();
    var quoted = false;
    for (var i = 0; i < text.length; i++) {
      final c = text[i];
      if (quoted) {
        if (c == '"' && i + 1 < text.length && text[i + 1] == '"') {
          cell.write('"');
          i++;
        } else if (c == '"') {
          quoted = false;
        } else {
          cell.write(c);
        }
      } else if (c == '"') {
        quoted = true;
      } else if (c == ',') {
        row.add(cell.toString());
        cell.clear();
      } else if (c == '\n') {
        row.add(cell.toString());
        cell.clear();
        if (row.isNotEmpty && (row.length > 1 || row.first.isNotEmpty)) {
          rows.add(List<String>.from(row));
        }
        row.clear();
      } else if (c != '\r') {
        cell.write(c);
      }
    }
    if (cell.isNotEmpty || row.isNotEmpty) {
      row.add(cell.toString());
      rows.add(List<String>.from(row));
    }
    return rows;
  }
}
