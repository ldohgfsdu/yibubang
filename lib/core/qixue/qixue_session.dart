// 奇学会话（G0.4）
//
// 职责：
//   1 判断当前是否奇学模式（读设置项 spaced_algorithm == 'qixue'）
//   2 持有唯一的 QixueAnswerFlow（进程内单例）
//   3 提供给题目页 / 复习页调用
//
// 边界：
//   - 本文件不实现任何业务规则，规则在 Rust Core
//   - Core 不可用时 isAvailable=false，调用方必须阻断反馈而非降级
import 'package:shared_preferences/shared_preferences.dart';

import '../../services/spaced_repetition_engine.dart';
import 'qixue_answer_flow.dart';
import 'qixue_bridge.dart';
import 'qixue_store.dart';

class QixueSession {
  QixueSession._();

  static final QixueSession instance = QixueSession._();

  static const String engineId = 'qixue';
  static const String engineVersion = 'g03c-v1';

  QixueAnswerFlow? _flow;
  bool _coreTried = false;
  String? _coreError;

  /// 设置项的内存缓存：null 表示尚未读取。
  /// 题目页在 build 期间需要同步判断，不能等异步读盘。
  bool? _selectedCache;

  /// 启动时预热一次（main 调用，不阻塞首帧）
  Future<void> warmUp() async {
    _selectedCache = await isSelected();
  }

  /// 同步读设置。null 表示尚未预热，调用方必须按「可能开启」处理（fail-closed）。
  bool? get selectedSync => _selectedCache;

  /// 当前设置是否选择了奇学
  Future<bool> isSelected() async {
    final prefs = await SharedPreferences.getInstance();
    final on = prefs.getString('spaced_algorithm') == engineId;
    _selectedCache = on;
    return on;
  }

  /// 当前引擎枚举（供设置页显示）
  Future<SpacedAlgorithmType> currentEngine() async {
    final prefs = await SharedPreferences.getInstance();
    return SpacedAlgorithmType.fromString(prefs.getString('spaced_algorithm'));
  }

  /// Core 是否可用。不可用时返回 false，调用方必须阻断反馈。
  bool get isAvailable => _flow != null;

  /// 最近一次 Core 加载失败原因（供 UI 提示）
  String? get coreError => _coreError;

  /// 懒加载：打开 qixue.db + 加载 libstudy_ffi.so
  Future<QixueAnswerFlow?> ensureReady() async {
    if (_flow != null) return _flow;
    if (_coreTried) return null;
    _coreTried = true;
    try {
      final store = await QixueStore.open();
      final bridge = QixueBridge.open();
      _flow = QixueAnswerFlow(store: store, bridge: bridge);
      _coreError = null;
      return _flow;
    } on QixueUnavailable catch (e) {
      _coreError = e.message;
      return null;
    } catch (e) {
      _coreError = 'Core 初始化失败：$e';
      return null;
    }
  }

  /// 重置（仅测试用）
  void resetForTesting() {
    _flow = null;
    _coreTried = false;
    _coreError = null;
  }
}
