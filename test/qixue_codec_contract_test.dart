// 跨语言编码契约测试（G0.4 Gate B）
//
// 锁定 Dart ↔ Rust 的编码约定。历史上因拼原始 key（"ACD"）导致
// Core parse_index_set 解析失败、所有题目判分挂掉，本测试防止复发。
import 'package:flutter_test/flutter_test.dart';
import 'package:yibubang/core/qixue/qixue_answer_codec.dart';
import 'package:yibubang/core/qixue/qixue_answer_flow.dart';
import 'package:yibubang/core/qixue/qixue_bridge.dart';

import 'qixue_fake_core.dart';
import 'qixue_test_env.dart';

/// 4 个选项 A/B/C/D
final opts4 = <Map<String, dynamic>>[
  {'key': 'A', 'title': '选项A'},
  {'key': 'B', 'title': '选项B'},
  {'key': 'C', 'title': '选项C'},
  {'key': 'D', 'title': '选项D'},
];

void main() {
  setUpAll(initSqflite);

  group('codec', () {
    test('C1 单选 B → "1"，decode 回 "B"', () {
      expect(QixueAnswerCodec.encode(opts4, ['B']), '1');
      expect(QixueAnswerCodec.decode(opts4, '1'), 'B');
    });

    test('C2 单选 A → "0"', () {
      expect(QixueAnswerCodec.encode(opts4, ['A']), '0');
    });

    test('C3 多选 ACD → "023"', () {
      expect(QixueAnswerCodec.encode(opts4, ['A', 'C', 'D']), '023');
    });

    test('C4 多选 DAC（乱序）→ "023"', () {
      expect(QixueAnswerCodec.encode(opts4, ['D', 'A', 'C']), '023');
    });

    test('C5 多选 AC → "02"', () {
      expect(QixueAnswerCodec.encode(opts4, ['A', 'C']), '02');
    });

    test('C6 多选 ABCD → "0123"', () {
      expect(QixueAnswerCodec.encode(opts4, ['A', 'B', 'C', 'D']), '0123');
    });

    test('C7 往返 encode→decode 还原字母串', () {
      for (final sel in [
        ['B'],
        ['A', 'C', 'D'],
        ['A', 'B', 'C', 'D'],
      ]) {
        final enc = QixueAnswerCodec.encode(opts4, sel);
        final dec = QixueAnswerCodec.decode(opts4, enc);
        expect(dec, (sel.toList()..sort()).join(), reason: '$sel → $enc → $dec');
      }
    });

    test('C8 标准答案 ACD → answer_indices [0,2,3]', () {
      expect(QixueAnswerCodec.answerIndices(opts4, 'ACD'), [0, 2, 3]);
      expect(QixueAnswerCodec.answerIndices(opts4, 'B'), [1]);
      expect(QixueAnswerCodec.answerIndices(opts4, ''), isEmpty);
    });

    test('C9 非法输入被拒绝', () {
      expect(QixueAnswerCodec.isValidEncoded('ACD'), isFalse);
      expect(QixueAnswerCodec.isValidEncoded('023'), isTrue);
      expect(QixueAnswerCodec.isValidEncoded(''), isFalse);
      expect(QixueAnswerCodec.encode(opts4, ['Z']), '');
    });
  });

  group('rust', () {
    late QixueBridge bridge;
    var available = false;

    setUpAll(() {
      try {
        bridge = QixueBridge.open();
        available = true;
      } catch (_) {
        available = false;
      }
    });

    Future<bool?> gradeOnce({
      required String response,
      required List<int> answerIndices,
    }) async {
      final proj = await bridge.project(
        index: [
          MapEntry('q1', {
            'system': 's',
            'option_count': 4,
            'answer_index': answerIndices.isEmpty ? -1 : answerIndices.first,
            'answer_indices': answerIndices,
          })
        ],
        events: [
          {
            'id': 'e1',
            'task_id': 'practice',
            'item_id': 'q1',
            'response': response,
            'confidence': 'unknown',
            'at_ms': 1000,
          }
        ],
      );
      final evals = (proj['evaluated'] as List?) ?? const [];
      if (evals.isEmpty) return null;
      return (evals.first as Map)['correct'] as bool?;
    }

    test('R1 单选 B 对 B → 正确', () async {
      if (!available) return markTestSkipped('真实 Core 不可用：UNRUN');
      expect(await gradeOnce(response: '1', answerIndices: [1]), isTrue);
    });

    test('R2 单选 A 对 B → 错误', () async {
      if (!available) return markTestSkipped('真实 Core 不可用：UNRUN');
      expect(await gradeOnce(response: '0', answerIndices: [1]), isFalse);
    });

    test('R3 多选 ACD 对 ACD → 正确', () async {
      if (!available) return markTestSkipped('真实 Core 不可用：UNRUN');
      expect(await gradeOnce(response: '023', answerIndices: [0, 2, 3]), isTrue);
    });

    test('R4 多选 DAC（乱序）对 ACD → 正确', () async {
      if (!available) return markTestSkipped('真实 Core 不可用：UNRUN');
      final enc = QixueAnswerCodec.encode(opts4, ['D', 'A', 'C']);
      expect(await gradeOnce(response: enc, answerIndices: [0, 2, 3]), isTrue);
    });

    test('R5 多选 AC 对 ACD → 错误（少选）', () async {
      if (!available) return markTestSkipped('真实 Core 不可用：UNRUN');
      expect(await gradeOnce(response: '02', answerIndices: [0, 2, 3]), isFalse);
    });

    test('R6 多选 ABCD 对 ACD → 错误（多选）', () async {
      if (!available) return markTestSkipped('真实 Core 不可用：UNRUN');
      expect(await gradeOnce(response: '0123', answerIndices: [0, 2, 3]), isFalse);
    });

    test('R7 非法编码 "ACD" → Core 不判分', () async {
      if (!available) return markTestSkipped('真实 Core 不可用：UNRUN');
      final r = await gradeOnce(response: 'ACD', answerIndices: [0, 2, 3]);
      expect(r, isNull, reason: 'Core 应拒绝非数字编码');
    });
  });

  group('fake', () {
    test('F1 单选正确 → committed / correct=true', () async {
      final flow = await freshFlow(FakeCore(answerIndex: 1));
      final r = await flow.submit(
        learnerId: 'demo',
        itemId: 'q1',
        itemVersion: 'v1',
        response: QixueAnswerCodec.encode(opts4, ['B']),
        questionKey: QuestionKeyDto(system: 's', optionCount: 4, answerIndex: 1),
        confidence: Confidence.certain,
        occurredAtMs: 1000,
      );
      expect(r.status, 'committed');
      expect(r.correct, isTrue);
    });

    test('F2 单选错误 → committed / correct=false / 生成复测', () async {
      final flow = await freshFlow(FakeCore(answerIndex: 1));
      final r = await flow.submit(
        learnerId: 'demo',
        itemId: 'q1',
        itemVersion: 'v1',
        response: QixueAnswerCodec.encode(opts4, ['A']),
        questionKey: QuestionKeyDto(system: 's', optionCount: 4, answerIndex: 1),
        confidence: Confidence.unknown,
        occurredAtMs: 1000,
      );
      expect(r.correct, isFalse);
      expect(r.reviewReason, 'WRONG');
      expect(r.dueAtMs, 1000 + 24 * 60 * 60 * 1000);
    });
  });
}
