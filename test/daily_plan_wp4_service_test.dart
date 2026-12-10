// WP4 集成测试：高频排序与存疑排除在真实 DailyReviewService 抽题路径上生效。
// 使用带 high_frequency/year/sort/filter_type 列的题库，验证排序依据来自题库真实字段。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:yibubang/db/database_helper.dart';
import 'package:yibubang/db/question_bank_manager.dart';
import 'package:yibubang/models/spaced_review_item.dart';
import 'package:yibubang/services/daily_review_service.dart';

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  late Directory tempDir;
  late String userDbPath;
  late String bankDbPath;
  late Database userDb;
  late Database bankDb;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('wp4_service_');
    userDbPath = p.join(tempDir.path, 'user_data.sqlite');
    bankDbPath = p.join(tempDir.path, 'wp4_bank.sqlite');

    bankDb = await openDatabase(
      bankDbPath,
      version: 1,
      onCreate: (db, version) async {
        await db.execute('''
          CREATE TABLE Question (
            id TEXT PRIMARY KEY, title TEXT, chapter_id TEXT,
            chapter_parent_id TEXT, answer TEXT, type TEXT,
            high_frequency TEXT, year TEXT, sort TEXT, filter_type TEXT
          )''');
      },
    );
    // 高频证据：freq 越高越靠前；同年再比位置；存疑题单独标记
    final fixtures = [
      // id, freq, year, sort, filter
      ['q_low', '0', '2024', '1', ''],
      ['q_mid', '2', '2020', '1', ''],
      ['q_high_late', '5', '2021', '9', ''],
      ['q_high_early', '5', '2021', '2', ''],
      ['q_doubt', '9', '2025', '1', 'doubtful'], // 最高频但存疑 → 必须排除
    ];
    final batch = bankDb.batch();
    for (final f in fixtures) {
      batch.insert('Question', {
        'id': f[0], 'title': f[0], 'chapter_id': 'c', 'chapter_parent_id': 's',
        'answer': 'A', 'type': '1', 'high_frequency': f[1], 'year': f[2],
        'sort': f[3], 'filter_type': f[4],
      });
    }
    await batch.commit(noResult: true);

    userDb = await openDatabase(userDbPath, version: 14);
    await UserDBHelper().createSpacedRepetitionTablesForTesting(userDb);
    await userDb.execute('''
      CREATE TABLE IF NOT EXISTS Question (
        id TEXT PRIMARY KEY, chapter_id TEXT, chapter_parent_id TEXT,
        cut_question TEXT DEFAULT '0', user_answer TEXT DEFAULT '',
        status INTEGER DEFAULT 0, collection INTEGER DEFAULT 0,
        updated_at INTEGER DEFAULT 0)''');
    await userDb.execute('''
      CREATE TABLE IF NOT EXISTS Activities (
        id TEXT PRIMARY KEY, title TEXT, description TEXT, timestamp INTEGER,
        bank_id TEXT, identity_id TEXT, subject_id TEXT, chapter_id TEXT,
        question_id TEXT, is_right TEXT, duration INTEGER DEFAULT 0)''');
  });

  tearDown(() async {
    await QuestionBankDatabaseManager().closeAll();
    await userDb.close();
    await bankDb.close();
    if (await tempDir.exists()) await tempDir.delete(recursive: true);
  });

  test('新题池按真题复现次数/year/位置排序，并且排除存疑题', () async {
    final service = DailyReviewService(
      bankPathResolver: (_) async => bankDbPath,
    );
    const plan = ReviewPlan(
      id: 'wp4',
      name: 'WP4 高频优先',
      bankId: 'wp4_bank',
      sourceTypes: ['all'],
      dailyNewTarget: 10,
      dailyReviewLimit: 0,
    );
    final session = await service.buildDailySession(
      customPlan: plan,
      executor: userDb,
    );
    final ids = session.newQueue.map((e) => e.questionId).toList();

    // 存疑题(filter_type='doubtful')即便频率最高也不进新题池
    expect(ids, isNot(contains('q_doubt')));
    // 有证据题排在无证据(q_low)之前
    expect(ids.indexOf('q_high_early'), lessThan(ids.indexOf('q_low')));
    // 同次数同年份：试卷位置小的在前
    expect(
      ids.indexOf('q_high_early'),
      lessThan(ids.indexOf('q_high_late')),
    );
    // 次数 5 > 2
    expect(ids.indexOf('q_mid'), greaterThan(ids.indexOf('q_high_early')));
  });
}
