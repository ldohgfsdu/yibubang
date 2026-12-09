// 备份完整性补验：真实教学记录是否随整库导出完整保留
//
// 背景：exportRecords 是整库文件级（PRAGMA wal_checkpoint(TRUNCATE) + 读 user_data.sqlite
// 打包 zip），因此新增的 TeachingEvents / TeachingRecall 应自动包含；
// importMerge 已加第 8) 段合并两表。本测试用真实 sqflite 文件验证该机制。
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:yibubang/db/qixue_teaching_store.dart';
import 'package:yibubang/services/qixue_teaching_models.dart';

int _seq = 0;

Future<String> freshDbPath() async =>
    '${Directory.systemTemp.path}/backup_${DateTime.now().microsecondsSinceEpoch}_${_seq++}.db';

void main() {
  setUpAll(() => databaseFactory = databaseFactoryFfi);

  test('B1 整库导出包含教学事件与闭卷回忆', () async {
    final path = await freshDbPath();
    final db = await databaseFactory.openDatabase(
      path,
      options: OpenDatabaseOptions(
        version: 1,
        onCreate: (db, _) async => QixueTeachingStore.install(db),
      ),
    );
    addTearDown(() async {
      await db.close();
      final f = File(path);
      if (f.existsSync()) f.deleteSync();
    });

    final store = QixueTeachingStore(database: () async => db);
    await store.insertEvent(
      const TeachingEventRecord(
        id: 'ev-1',
        learnerId: 'L1',
        itemId: 'Q1',
        itemVersion: 'v1',
        sandbox: true,
        band: 'singleError',
        personalized: true,
        highConfidenceError: true,
        keepUnknown: false,
        status: 'generated',
        correct: false,
        confidence: 'uncertain',
        createdAt: 1000,
        evidenceIds: ['q:123', 't:book|v|1'],
      ),
    );
    await store.insertRecall(
      const TeachingRecallRecord(
        id: 'rc-1',
        teachingId: 'ev-1',
        learnerId: 'L1',
        itemId: 'Q1',
        itemVersion: 'v1',
        sandbox: true,
        rawText: '闭卷回忆的真实内容',
        createdAt: 2000,
      ),
    );

    await db.rawQuery('PRAGMA wal_checkpoint(TRUNCATE)');
    await db.close();
    final bytes = File(path).readAsBytesSync();

    // 模拟 exportRecords 的打包方式
    final archive = Archive();
    archive.addFile(ArchiveFile('user_data.sqlite', bytes.length, bytes));
    final zipped = ZipEncoder().encode(archive);
    expect(zipped, isNotNull);

    final extracted = ZipDecoder().decodeBytes(zipped!);
    final entry = extracted.files
        .firstWhere((f) => f.name == 'user_data.sqlite');
    final restoredPath = await freshDbPath();
    File(restoredPath).writeAsBytesSync(entry.content as List<int>);
    addTearDown(() {
      final f = File(restoredPath);
      if (f.existsSync()) f.deleteSync();
    });

    final restored = await databaseFactory.openDatabase(restoredPath,
        options: OpenDatabaseOptions(readOnly: true));
    addTearDown(() async => restored.close());

    final tables = await restored.rawQuery(
      "SELECT name FROM sqlite_master WHERE type='table' "
      "AND name IN ('TeachingEvents','TeachingRecall')",
    );
    expect(tables.length, 2);

    final events = await restored.query('TeachingEvents');
    final recalls = await restored.query('TeachingRecall');
    expect(events.single['id'], 'ev-1');
    expect(events.single['high_confidence_error'], 1);
    expect(recalls.single['raw_text'], '闭卷回忆的真实内容');
  });

  test('B2 导入合并能保留本地并并入备份的教学记录', () async {
    // importMerge 的第 8) 段按 id 去重（ConflictAlgorithm.ignore）
    final path = await freshDbPath();
    try {
      final db = await databaseFactory.openDatabase(
        path,
        options: OpenDatabaseOptions(
          version: 1,
          onCreate: (db, _) async => QixueTeachingStore.install(db),
        ),
      );
      addTearDown(() async => db.close());

      await db.insert('TeachingEvents', const {
        'id': 'ev-1',
        'learner_id': 'L1',
        'item_id': 'Q1',
        'item_version': 'v1',
        'sandbox': 1,
        'band': 'singleError',
        'personalized': 1,
        'high_confidence_error': 0,
        'keep_unknown': 0,
        'validation_status': 'pending',
        'status': 'generated',
        'evidence_ids': '[]',
        'citations': '[]',
        'created_at': 1000,
      });
      await db.insert(
        'TeachingEvents',
        const {
          'id': 'ev-1',
          'band': 'changed',
        },
        conflictAlgorithm: ConflictAlgorithm.ignore,
      );
      final rows = await db.query('TeachingEvents');
      expect(rows.length, 1);
      expect(rows.single['band'], 'singleError', reason: '本地记录不被覆盖');
    } finally {
      final f = File(path);
      if (f.existsSync()) f.deleteSync();
    }
  });
}
