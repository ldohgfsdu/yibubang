// 奇学答案编码契约（G0.4）
//
// 这是 Dart ↔ Rust 之间唯一的编码约定，题目页与复习页必须共用本文件，
// 禁止各自实现一份（历史上曾因拼原始 key 导致所有题目判分失败）。
//
// 契约：
//   UI 层持有的是选项 key（"A"/"B"/…）
//   Core 只接受数字索引串（"0"/"1"/"023"），用 parse_index_set() 解析
//   本文件负责双向转换，且保证：
//     encode(select)  → Core 输入
//     decode(encoded) → UI 展示用字母串
//   完整往返 encode→Core→decode 必须还原为排序后的字母串
//
// 与 Rust 侧的对应关系（study-core/src/lib.rs）：
//   QuestionKey.answer_indices: Vec<i32>   ← 标准答案索引
//   QuestionKey.grade(response)            ← 解析 response 为索引集合后比对
//   parse_index_set(s)                     ← 只接受 '0'..='9'
class QixueAnswerCodec {
  QixueAnswerCodec._();

  /// 从选项 JSON 提取 key 列表（顺序即索引）
  static List<String> keysOf(List<Map<String, dynamic>> options) =>
      options.map((o) => (o['key'] as String? ?? '').toUpperCase()).toList();

  /// 选项 key → 索引；找不到返回 -1
  static int indexOfKey(List<Map<String, dynamic>> options, String key) {
    final k = key.toUpperCase();
    final keys = keysOf(options);
    for (var i = 0; i < keys.length; i++) {
      if (keys[i] == k) return i;
    }
    return -1;
  }

  /// 字母集合 → Core 输入（索引升序拼接）
  ///   ["A","C","D"] → "023"
  ///   未知 key 被丢弃；空结果返回 ""
  static String encode(List<Map<String, dynamic>> options, Iterable<String> keys) {
    final idx = keys
        .map((k) => indexOfKey(options, k))
        .where((i) => i >= 0)
        .toList()
      ..sort();
    return idx.join();
  }

  /// Core 输出 / 旧库字母答案 → 字母串（升序）
  ///   "023" → "ACD"
  static String decode(List<Map<String, dynamic>> options, String encoded) {
    final keys = keysOf(options);
    final out = <String>[];
    for (final ch in encoded.split('')) {
      final d = int.tryParse(ch);
      if (d == null || d < 0 || d >= keys.length) continue;
      out.add(keys[d]);
    }
    return out.join();
  }

  /// 标准答案（字母串）→ Core 的 answer_indices
  ///   "ACD" → [0, 2, 3]
  static List<int> answerIndices(List<Map<String, dynamic>> options, String answer) {
    final a = answer.trim().toUpperCase();
    if (a.isEmpty) return const [];
    final out = <int>[];
    for (var i = 0; i < options.length; i++) {
      final k = (options[i]['key'] as String? ?? '').toUpperCase();
      if (a.contains(k)) out.add(i);
    }
    out.sort();
    return out;
  }

  /// 是否是 Core 能接受的编码（仅数字字符，非空）
  static bool isValidEncoded(String s) =>
      s.isNotEmpty && s.split('').every((c) => int.tryParse(c) != null);
}
