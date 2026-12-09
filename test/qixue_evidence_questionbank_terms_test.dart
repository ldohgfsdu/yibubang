// G0.5-B 题库检索降级词表单元测试
//
// 真机 r10 缺陷：上游 loadPage 是 `LIKE '%term%'` 整串包含匹配，
// 自然语言长问句整句落空 → question_queries=1 但 raw_hits=0，证据未注入。
// 这里锁定降级行为：精确层（整句+子句）→ 无命中才走 3/2 字滑窗。

import 'package:flutter_test/flutter_test.dart';
import 'package:yibubang/services/qixue_evidence_retriever.dart';

/// 模拟 g0_synthetic 题库：只有整句/子句之外的滑窗词才可能命中。
const _bank = <Map<String, String>>[
  {
    'id': 'SYN001',
    'title': '【合成】关于细胞膜流动镶嵌模型，下列说法正确的是',
    'explain': '流动镶嵌模型的核心是磷脂双分子层构成基本骨架，蛋白质镶嵌其中并可移动。',
  },
  {
    'id': 'SYN002',
    'title': '【合成】下列哪些属于跨膜运输方式',
    'explain': '单纯扩散、易化扩散、主动转运均为跨膜运输；胞吞属于膜泡运输。',
  },
  {
    'id': 'SYN003',
    'title': '【合成】判断：所有酶都是蛋白质。',
    'explain': '存在 RNA 酶（核酶），因此并非所有酶都是蛋白质。',
  },
];

Future<List<Map<String, String>>> _probe(
  String term,
  List<String> calls,
) async {
  calls.add(term);
  return _bank
      .where((r) => r['title']!.contains(term) || r['explain']!.contains(term))
      .toList();
}

void main() {
  group('候选词生成', () {
    test('Q1 精确层：整句优先，标点子句按长度降序', () {
      final terms = QixueEvidenceRetriever.preciseQuestionTerms(
        '细胞膜流动镶嵌模型中，磷脂双分子层的作用是什么？',
      );
      expect(terms.first, '细胞膜流动镶嵌模型中，磷脂双分子层的作用是什么？');
      expect(terms, contains('细胞膜流动镶嵌模型中'));
      expect(terms, contains('磷脂双分子层的作用是什么'));
      // 11 字子句先于 10 字子句
      expect(terms.indexOf('磷脂双分子层的作用是什么'),
          lessThan(terms.indexOf('细胞膜流动镶嵌模型中')));
    });

    test('Q2 滑窗层：3 字优先于 2 字，且覆盖句尾', () {
      final terms = QixueEvidenceRetriever.gramQuestionTerms(
        '细胞膜流动镶嵌模型中，磷脂双分子层的作用是什么？',
      );
      expect(terms.length, lessThanOrEqualTo(QixueEvidenceRetriever.maxQuestionTerms));
      expect(terms.first.length, 3);
      // 句首术语
      expect(terms, contains('流动镶'));
      // 句尾术语同样要被覆盖，不能被截断吃掉
      expect(terms, contains('分子层'));
      expect(terms, contains('磷脂双'));
    });

    test('Q3 空输入返回空列表', () {
      expect(QixueEvidenceRetriever.preciseQuestionTerms('   '), isEmpty);
      expect(QixueEvidenceRetriever.gramQuestionTerms(''), isEmpty);
    });
  });

  group('检索降级', () {
    test('Q4 短关键词：精确层一次命中，不触发滑窗', () async {
      final calls = <String>[];
      final out = await QixueEvidenceRetriever.searchWithTerms(
        (t) => _probe(t, calls),
        '磷脂',
      );
      expect(calls, ['磷脂']);
      expect(out.map((r) => r['id']), ['SYN001']);
    });

    test('Q5 长问句：精确层落空 → 滑窗层命中（r10 真机缺陷场景）', () async {
      final calls = <String>[];
      final out = await QixueEvidenceRetriever.searchWithTerms(
        (t) => _probe(t, calls),
        '细胞膜流动镶嵌模型中，磷脂双分子层的作用是什么？',
      );
      // 精确层确实落空
      expect(
        calls.take(3),
        everyElement(
          isNot(anyOf(contains('SYN001'))),
        ),
        reason: '精确层不应命中',
      );
      // 滑窗层接管并命中
      expect(calls.length, greaterThan(3));
      expect(out.map((r) => r['id']), contains('SYN001'));
      expect(out.first['explain'], contains('磷脂双分子层'));
    });

    test('Q6 同一题被多个候选词命中 → 只返回一次，按命中次数降序', () async {
      final calls = <String>[];
      final out = await QixueEvidenceRetriever.searchWithTerms(
        (t) => _probe(t, calls),
        '细胞膜流动镶嵌模型中，磷脂双分子层的作用是什么？',
      );
      final ids = out.map((r) => r['id']).toList();
      expect(ids.toSet().length, ids.length, reason: '不得重复');
      expect(ids.first, 'SYN001', reason: '多词命中者排最前');
    });

    test('Q7 证据条数不超过上限 5', () async {
      final big = List.generate(
        30,
        (i) => {
          'id': 'Q$i',
          'title': '细胞膜相关题目 $i',
          'explain': '细胞膜流动镶嵌模型解析 $i',
        },
      );
      final out = await QixueEvidenceRetriever.searchWithTerms(
        (t) async => big
            .where((r) => r['title']!.contains(t) || r['explain']!.contains(t))
            .toList(),
        '细胞膜流动镶嵌模型中，磷脂双分子层的作用是什么？',
      );
      expect(out.length, lessThanOrEqualTo(QixueEvidenceRetriever.maxQuestionEvidence));
      expect(out.length, QixueEvidenceRetriever.maxQuestionEvidence);
    });

    test('Q8 无任何候选词命中 → 返回空，不编造证据', () async {
      final out = await QixueEvidenceRetriever.searchWithTerms(
        (t) async => const <Map<String, String>>[],
        '完全无关的问题',
      );
      expect(out, isEmpty);
    });

    test('Q9 probe 抛异常 → 上抛给调用方记录，不静默吞', () async {
      await expectLater(
        QixueEvidenceRetriever.searchWithTerms(
          (t) async => throw StateError('db closed'),
          '细胞膜',
        ),
        throwsStateError,
      );
    });
  });
}
