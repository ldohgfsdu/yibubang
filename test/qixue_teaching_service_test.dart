// 教学闭环测试：建议 → 证据 → 生成 → 记录，以及权威边界
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:yibubang/core/qixue/qixue_answer_flow.dart';
import 'package:yibubang/core/qixue/qixue_bridge.dart';
import 'package:yibubang/core/qixue/qixue_store.dart';
import 'package:yibubang/db/qixue_teaching_store.dart';
import 'package:yibubang/models/ai_search.dart';
import 'package:yibubang/models/question.dart';
import 'package:yibubang/services/qixue_evidence_retriever.dart';
import 'package:yibubang/services/qixue_teaching_client.dart';
import 'package:yibubang/services/qixue_teaching_service.dart';
import 'package:yibubang/services/textbook_client.dart';

import 'qixue_test_env.dart';

/// 投影替身：非 Rust 规则等价实现，只用于驱动闭环
class _ServiceCore implements QixueCore {
  @override
  Future<QixueVerdict> attemptSubmit(Map<String, dynamic> draft) async =>
      const QixueVerdict(ok: true, outcome: 'COMMITTED', eventId: 'x');

  @override
  Future<Map<String, dynamic>> project({
    required List<MapEntry<String, Map<String, dynamic>>> index,
    required List<Map<String, dynamic>> events,
  }) async {
    final key = index.first.value;
    final answerIndex = key['answer_index'] as int;
    final evaluated = <Map<String, dynamic>>[];
    final wrong = <String, int>{};
    for (final e in events) {
      final idx = int.tryParse(e['response'] as String);
      if (idx == null) continue;
      final correct = idx == answerIndex;
      evaluated.add({
        'event_id': e['id'],
        'item_id': e['item_id'],
        'correct': correct,
        'counted': true,
      });
      if (!correct) {
        final item = e['item_id'] as String;
        wrong[item] = (wrong[item] ?? 0) + 1;
      }
    }
    return {
      'ok': true,
      'evaluated': evaluated,
      'answered': const <String>[],
      'disputed': const <String>[],
      'queue': const <Object>[],
      'wrong': [
        for (final e in wrong.entries)
          {
            'item_id': e.key,
            'last_event_id': '',
            'at_ms': 0,
            'mistakes': e.value,
            'review': null,
          },
      ],
      'score': {'correct': 0, 'total': 0},
      'scores_by_system': const <Object>[],
      'error': null,
    };
  }
}

class _FakeGenerator implements TeachingGenerator {
  _FakeGenerator(this.text, {this.fail = false});

  final String text;
  final bool fail;
  int calls = 0;
  List<Map<String, String>>? lastMessages;

  @override
  Future<TeachingGeneration> generate({
    required List<Map<String, String>> messages,
  }) async {
    calls++;
    lastMessages = messages;
    if (fail) throw TeachingUnavailable('服务商服务异常（500）');
    return TeachingGeneration(
      text: text,
      modelConfigId: 'custom-1',
      modelId: 'model-x',
      promptTokens: 10,
      completionTokens: 20,
    );
  }
}

class _FakeTextbook extends TextbookGateway {
  _FakeTextbook(this.hits);
  final List<TextbookHit> hits;

  @override
  Future<List<Map<String, dynamic>>> books() async => const [];

  @override
  Future<TextbookResults> search(
    String query, {
    String bookId = '',
    String pageToken = '',
  }) async =>
      TextbookResults(hits, '', const AiQuota(remaining: 10, day: '2026-12-09'));

  @override
  Future<Map<String, dynamic>> page(AiCitation citation, int page) async =>
      const {};

  @override
  void dispose() {}
}

int _seq = 0;

Future<QixueTeachingStore> freshTeachingStore() async {
  final path =
      '${Directory.systemTemp.path}/teaching_svc_${DateTime.now().microsecondsSinceEpoch}_${_seq++}.db';
  final db = await databaseFactory.openDatabase(
    path,
    options: OpenDatabaseOptions(
      version: 1,
      onCreate: (db, _) async => QixueTeachingStore.install(db),
    ),
  );
  addTearDown(() async {
    try {
      await db.close();
    } catch (_) {}
    final f = File(path);
    if (f.existsSync()) {
      try {
        f.deleteSync();
      } catch (_) {}
    }
  });
  return QixueTeachingStore(database: () async => db);
}

const scope = QixueScope(
  learnerId: 'L1',
  itemId: 'Q1',
  itemVersion: 'v1',
  sandbox: true,
);

const key = QuestionKeyDto(system: 'ch1', optionCount: 4, answerIndex: 0);

const now = 2000000000000;
const day = 24 * 60 * 60 * 1000;

Question question() => Question(
      id: 'Q1',
      title: '缺铁性贫血与慢性病性贫血的实验室鉴别',
      option: jsonEncode([
        {'key': 'A', 'title': '缺铁性贫血'},
        {'key': 'B', 'title': '慢性病性贫血'},
        {'key': 'C', 'title': '地中海贫血'},
        {'key': 'D', 'title': '溶血性贫血'},
      ]),
      answer: 'A',
      explain: '缺铁性贫血 转铁蛋白饱和度 鉴别',
      chapterId: 'ch1',
      userAnswer: '',
    );

QixueEvidenceRetriever retriever() => QixueEvidenceRetriever(
      textbook: _FakeTextbook([
        const TextbookHit(
          AiCitation(
            number: 1,
            questionId: '',
            title: '内科学',
            kind: 'textbook',
            bookId: 'tb_1',
            bookTitle: '内科学',
            sourceVersion: 'v1',
            printedPage: '543',
            pdfPage: 578,
            pageCount: 900,
          ),
          '缺铁性贫血 转铁蛋白饱和度 鉴别 小细胞低色素',
        ),
      ]),
      questionSearch: (kw) async => [
        {
          'id': 'Q2',
          'title': '缺铁性贫血',
          'explain': '缺铁性贫血 转铁蛋白饱和度 鉴别',
        },
      ],
      options: const QixueRetrievalOptions(),
    );

Future<void> insertAttempt(
  QixueStore store, {
  required String eventId,
  required String response,
  required String confidence,
  required int atMs,
  String taskId = 'practice',
}) async {
  await store.db.insert('qx_attempt', {
    'event_id': eventId,
    'learner_id': scope.learnerId,
    'task_id': taskId,
    'item_id': scope.itemId,
    'item_version': scope.itemVersion,
    'response': response,
    'confidence': confidence,
    'occurred_at_ms': atMs,
    'sandbox': scope.sandboxFlag,
    'payload_hash': 'h-$eventId',
    'committed_at_ms': atMs,
  });
}

const goodOutput = '''
【判据】缺铁性贫血以转铁蛋白饱和度降低为关键依据 [1]
【你的选择错在哪】你选的慢性病性贫血，其转铁蛋白饱和度通常不低
【正确依据】小细胞低色素伴转铁蛋白饱和度下降支持缺铁性贫血 [1]
【下一步】复述两者的鉴别指标
''';

void main() {
  setUpAll(initSqflite);

  setUp(() {
    SharedPreferences.setMockInitialValues({
      'ai_answer_model': 'custom-1',
      'ai_third_party_textbook_share': true,
    });
  });

  test('T1 无权威判分：禁止个性化诊断，且不调用模型', () async {
    final core = _ServiceCore();
    final store = await freshStore(tag: 'teach-svc');
    final teachingStore = await freshTeachingStore();
    final generator = _FakeGenerator(goodOutput);
    final service = QixueTeachingService(
      store: teachingStore,
      client: generator,
      retrieverFactory: retriever,
    );

    final result = await service.teach(
      store: store,
      core: core,
      scope: scope,
      questionKey: key,
      currentEventId: 'not-exist',
      question: question(),
      pickedResponse: '1',
      nowMs: now,
    );

    expect(result.status, 'blocked');
    expect(result.plan.personalized, isFalse);
    expect(generator.calls, 0);
    final rows = await teachingStore.eventsOfScope(
      learnerId: scope.learnerId,
      itemId: scope.itemId,
      itemVersion: scope.itemVersion,
      sandbox: scope.sandbox,
    );
    expect(rows.single['status'], 'blocked');
  });

  test('T2 无权威判分但用户主动请求：提供普通讲解，不做错因诊断', () async {
    final core = _ServiceCore();
    final store = await freshStore(tag: 'teach-svc');
    final teachingStore = await freshTeachingStore();
    final generator = _FakeGenerator(
      '【判据】缺铁性贫血的关键指标 [1]\n【正确依据】转铁蛋白饱和度下降 [1]\n【下一步】复述',
    );
    final service = QixueTeachingService(
      store: teachingStore,
      client: generator,
      retrieverFactory: retriever,
    );

    final result = await service.teach(
      store: store,
      core: core,
      scope: scope,
      questionKey: key,
      currentEventId: 'not-exist',
      question: question(),
      pickedResponse: '1',
      plainExplainRequested: true,
      nowMs: now,
    );

    expect(result.status, 'generated');
    expect(generator.calls, 1);
    final system = generator.lastMessages!.first['content']!;
    expect(system, contains('为学习者讲解一道题'));
    expect(system, isNot(contains('你的选择错在哪')));
    // 普通讲解仍然带证据
    expect(result.evidenceCount, greaterThan(0));
  });

  test('T3 预算用尽：阻断且不调用模型', () async {
    SharedPreferences.setMockInitialValues({
      'ai_answer_model': 'custom-1',
      'teaching_daily_budget': 0,
    });
    final core = _ServiceCore();
    final store = await freshStore(tag: 'teach-svc');
    final teachingStore = await freshTeachingStore();
    final generator = _FakeGenerator(goodOutput);
    final service = QixueTeachingService(
      store: teachingStore,
      client: generator,
      retrieverFactory: retriever,
    );
    await insertAttempt(
      store,
      eventId: 'e1',
      response: '1',
      confidence: Confidence.unknown,
      atMs: now - day,
    );

    final result = await service.teach(
      store: store,
      core: core,
      scope: scope,
      questionKey: key,
      currentEventId: 'e1',
      question: question(),
      pickedResponse: '1',
      nowMs: now,
    );
    expect(result.status, 'blocked');
    expect(result.error, contains('预算'));
    expect(generator.calls, 0);
  });

  test('T4 正常路径：生成成功、写入教学记录、不写权威数据', () async {
    final core = _ServiceCore();
    final store = await freshStore(tag: 'teach-svc');
    final teachingStore = await freshTeachingStore();
    final generator = _FakeGenerator(goodOutput);
    final service = QixueTeachingService(
      store: teachingStore,
      client: generator,
      retrieverFactory: retriever,
    );
    await insertAttempt(
      store,
      eventId: 'e1',
      response: '1',
      confidence: Confidence.unknown,
      atMs: now - day,
    );
    final before = await store.countAttempts();

    final result = await service.teach(
      store: store,
      core: core,
      scope: scope,
      questionKey: key,
      currentEventId: 'e1',
      question: question(),
      pickedResponse: '1',
      nowMs: now,
    );

    expect(result.status, 'generated');
    expect(result.plan.band.name, 'singleError');
    expect(result.evidenceCount, greaterThan(0));
    expect(generator.calls, 1);
    expect(await store.countAttempts(), before, reason: '不得写权威事件');

    final rows = await teachingStore.eventsOfScope(
      learnerId: scope.learnerId,
      itemId: scope.itemId,
      itemVersion: scope.itemVersion,
      sandbox: scope.sandbox,
    );
    expect(rows.single['status'], 'generated');
    expect(rows.single['validation_status'], 'pending');
    expect(rows.single['has_explain'], 1);
    // 外发上下文不含个人标识
    final userMsg = generator.lastMessages!.last['content']!;
    expect(userMsg, isNot(contains('L1')));
    expect(userMsg, contains('缺铁性贫血'));
  });

  test('T5 越界引用编号被裁剪', () async {
    final core = _ServiceCore();
    final store = await freshStore(tag: 'teach-svc');
    final teachingStore = await freshTeachingStore();
    final generator = _FakeGenerator(
      '【判据】依据 [1] 与 [9]\n【你的选择错在哪】错因\n【正确依据】依据 [1]\n【下一步】复述',
    );
    final service = QixueTeachingService(
      store: teachingStore,
      client: generator,
      retrieverFactory: retriever,
    );
    await insertAttempt(
      store,
      eventId: 'e1',
      response: '1',
      confidence: Confidence.unknown,
      atMs: now - day,
    );

    final result = await service.teach(
      store: store,
      core: core,
      scope: scope,
      questionKey: key,
      currentEventId: 'e1',
      question: question(),
      pickedResponse: '1',
      nowMs: now,
    );
    expect(result.status, 'generated');
    expect(result.text, isNot(contains('[9]')));
    expect(result.text, contains('[1]'));
  });

  test('T6 缺【判据】段判 invalid（不重试模型）', () async {
    final core = _ServiceCore();
    final store = await freshStore(tag: 'teach-svc');
    final teachingStore = await freshTeachingStore();
    final generator = _FakeGenerator('【你的选择错在哪】错因\n【正确依据】依据 [1]');
    final service = QixueTeachingService(
      store: teachingStore,
      client: generator,
      retrieverFactory: retriever,
    );
    await insertAttempt(
      store,
      eventId: 'e1',
      response: '1',
      confidence: Confidence.unknown,
      atMs: now - day,
    );

    final result = await service.teach(
      store: store,
      core: core,
      scope: scope,
      questionKey: key,
      currentEventId: 'e1',
      question: question(),
      pickedResponse: '1',
      nowMs: now,
    );
    expect(result.status, 'invalid');
    expect(result.error, contains('判据'));
    expect(generator.calls, 1);
  });

  test('T7 生成失败：记录 failed，不重试、不回退内置', () async {
    final core = _ServiceCore();
    final store = await freshStore(tag: 'teach-svc');
    final teachingStore = await freshTeachingStore();
    final generator = _FakeGenerator(goodOutput, fail: true);
    final service = QixueTeachingService(
      store: teachingStore,
      client: generator,
      retrieverFactory: retriever,
    );
    await insertAttempt(
      store,
      eventId: 'e1',
      response: '1',
      confidence: Confidence.unknown,
      atMs: now - day,
    );

    final result = await service.teach(
      store: store,
      core: core,
      scope: scope,
      questionKey: key,
      currentEventId: 'e1',
      question: question(),
      pickedResponse: '1',
      nowMs: now,
    );
    expect(result.status, 'failed');
    expect(generator.calls, 1, reason: '失败不重试');
    final rows = await teachingStore.eventsOfScope(
      learnerId: scope.learnerId,
      itemId: scope.itemId,
      itemVersion: scope.itemVersion,
      sandbox: scope.sandbox,
    );
    expect(rows.single['status'], 'failed');
    expect(rows.single['error'], contains('500'));
  });

  test('T8 即时回忆不写权威事件、不改调度', () async {
    final core = _ServiceCore();
    final store = await freshStore(tag: 'teach-svc');
    final teachingStore = await freshTeachingStore();
    final generator = _FakeGenerator(goodOutput);
    final service = QixueTeachingService(
      store: teachingStore,
      client: generator,
      retrieverFactory: retriever,
    );
    await insertAttempt(
      store,
      eventId: 'e1',
      response: '1',
      confidence: Confidence.unknown,
      atMs: now - day,
    );
    final result = await service.teach(
      store: store,
      core: core,
      scope: scope,
      questionKey: key,
      currentEventId: 'e1',
      question: question(),
      pickedResponse: '1',
      nowMs: now,
    );

    final attemptsBefore = await store.countAttempts();
    final projectionBefore = await store.findProjection(scope);

    await service.recordRecall(
      teachingId: result.teachingId,
      scope: scope,
      rawText: '缺铁性贫血看转铁蛋白饱和度',
      scoringPoints: const ['转铁蛋白饱和度'],
      selfRating: 'partial',
      nowMs: now + 1000,
    );

    expect(await store.countAttempts(), attemptsBefore);
    expect(await store.findProjection(scope), projectionBefore);
    final recalls = await teachingStore.recallsOf(result.teachingId);
    expect(recalls.single['raw_text'], contains('转铁蛋白饱和度'));
  });

  test('T9 教学后有效验证失败 → 计入教学无效上限判据', () async {
    final core = _ServiceCore();
    final store = await freshStore(tag: 'teach-svc');
    final teachingStore = await freshTeachingStore();
    final generator = _FakeGenerator(goodOutput);
    final service = QixueTeachingService(
      store: teachingStore,
      client: generator,
      retrieverFactory: retriever,
    );
    await insertAttempt(
      store,
      eventId: 'e1',
      response: '1',
      confidence: Confidence.unknown,
      atMs: now - day,
    );
    final result = await service.teach(
      store: store,
      core: core,
      scope: scope,
      questionKey: key,
      currentEventId: 'e1',
      question: question(),
      pickedResponse: '1',
      nowMs: now,
    );

    // 教学之后出现一条有效且答错的事件
    await insertAttempt(
      store,
      eventId: 'e2',
      response: '1',
      confidence: Confidence.unknown,
      atMs: now + day,
    );

    final updated = await service.syncValidations(
      store: store,
      core: core,
      keyResolver: (_, __) async => key,
    );
    expect(updated, 1);

    final row = await teachingStore.eventById(result.teachingId);
    expect(row!['validation_status'], 'failed');
    expect(row['validated_event_id'], 'e2');
    expect(
      await teachingStore.failedValidationCount(
        learnerId: scope.learnerId,
        itemId: scope.itemId,
        itemVersion: scope.itemVersion,
        sandbox: scope.sandbox,
      ),
      1,
    );
  });

  test('T10 高自信答错：独立标记落库', () async {
    final core = _ServiceCore();
    final store = await freshStore(tag: 'teach-svc');
    final teachingStore = await freshTeachingStore();
    final generator = _FakeGenerator(goodOutput);
    final service = QixueTeachingService(
      store: teachingStore,
      client: generator,
      retrieverFactory: retriever,
    );
    await insertAttempt(
      store,
      eventId: 'e1',
      response: '1',
      confidence: Confidence.certain,
      atMs: now - day,
    );

    final result = await service.teach(
      store: store,
      core: core,
      scope: scope,
      questionKey: key,
      currentEventId: 'e1',
      question: question(),
      pickedResponse: '1',
      nowMs: now,
    );
    expect(result.plan.highConfidenceError, isTrue);
    final row = await teachingStore.eventById(result.teachingId);
    expect(row!['high_confidence_error'], 1);
    expect(generator.lastMessages!.last['content'], contains('高自信答错'));
  });
}
