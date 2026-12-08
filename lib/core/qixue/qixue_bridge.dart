// 奇学 Core 的 Dart 侧桥接（G0.3-C）
//
// 边界约定：
//   - 本文件只做「Dart ↔ C ABI」的数据搬运，不含任何业务判定
//   - 规则全部在 study-core（Rust）
//   - 返回 COMMITTED 只表示规则通过，**不代表已持久化**
//
// 调用方式：DynamicLibrary.open('libstudy_ffi.so')
import 'dart:convert';
import 'dart:ffi';
import 'dart:isolate';

// ---------- C ABI 声明 ----------
typedef _VerC = Uint32 Function();
typedef _VerD = int Function();
typedef _StrFnC = Pointer<Uint8> Function(Pointer<Uint8>);
typedef _StrFnD = Pointer<Uint8> Function(Pointer<Uint8>);
typedef _FreeC = Void Function(Pointer<Uint8>);
typedef _FreeD = void Function(Pointer<Uint8>);

/// Core 抽象：便于公开 CI 用 Fake 测试流程逻辑，
/// 与真实 FFI 结果严格区分（报告里分别标注 mock / real）。
abstract class QixueCore {
  Future<QixueVerdict> attemptSubmit(Map<String, dynamic> draft);
  Future<Map<String, dynamic>> project({
    required List<MapEntry<String, Map<String, dynamic>>> index,
    required List<Map<String, dynamic>> events,
  });
}

class QixueBridge implements QixueCore {
  QixueBridge._(DynamicLibrary lib)
      : _version = lib.lookupFunction<_VerC, _VerD>('qx_abi_version'),
        _submit = lib.lookupFunction<_StrFnC, _StrFnD>('qx_attempt_submit'),
        _project = lib.lookupFunction<_StrFnC, _StrFnD>('qx_project'),
        _free = lib.lookupFunction<_FreeC, _FreeD>('qx_free');

  final int Function() _version;
  final Pointer<Uint8> Function(Pointer<Uint8>) _submit;
  final Pointer<Uint8> Function(Pointer<Uint8>) _project;
  final void Function(Pointer<Uint8>) _free;

  static QixueBridge? _instance;

  /// 打开库并校验 ABI 主版本。失败抛 QixueUnavailable。
  static QixueBridge open() {
    if (_instance != null) return _instance!;
    try {
      final lib = DynamicLibrary.open('libstudy_ffi.so');
      final b = QixueBridge._(lib);
      final v = b._version();
      if ((v >> 16) != 2) {
        throw QixueUnavailable('ABI 主版本不符：期望 2，实际 ${v >> 16}');
      }
      _instance = b;
      return b;
    } catch (e) {
      throw QixueUnavailable('无法加载 libstudy_ffi.so: $e');
    }
  }

  int get abiVersion => _version();

  /// 提交作答。返回规则判定结果，**不代表持久化**。
  @override
  Future<QixueVerdict> attemptSubmit(Map<String, dynamic> draft) async {
    final raw = await Isolate.run(() => _call(_submit, _free, jsonEncode(draft)));
    final m = jsonDecode(raw) as Map<String, dynamic>;
    return QixueVerdict(
      ok: m['ok'] == true,
      outcome: (m['outcome'] ?? 'ERROR') as String,
      eventId: (m['event_id'] ?? '') as String,
      payloadHash: m['payload_hash'] as String?,
      error: m['error'] as String?,
    );
  }

  /// 重投影。
  @override
  Future<Map<String, dynamic>> project({
    required List<MapEntry<String, Map<String, dynamic>>> index,
    required List<Map<String, dynamic>> events,
  }) async {
    final payload = jsonEncode({
      'index': index.map((e) => [e.key, e.value]).toList(),
      'events': events,
    });
    final raw = await Isolate.run(() => _call(_project, _free, payload));
    return jsonDecode(raw) as Map<String, dynamic>;
  }

  // 静态顶层函数，供 Isolate 调用（不能捕获 this）
  /// 调用 FFI 并保证资源释放。
  ///
  /// 所有权约定：
  ///   - 入参 buf 由 Dart malloc 分配，Dart 负责 free
  ///   - 返回值 res 由 Rust CString 分配，必须交回 qx_free
  /// 任一环节抛异常都必须释放已分配资源，因此用 try/finally 包裹。
  static String _call(
    Pointer<Uint8> Function(Pointer<Uint8>) fn,
    void Function(Pointer<Uint8>) freeFn,
    String input,
  ) {
    final bytes = utf8.encode(input);
    Pointer<Uint8>? buf;
    Pointer<Uint8>? res;
    try {
      buf = _Malloc.allocate<Uint8>(bytes.length + 1);
      for (var i = 0; i < bytes.length; i++) {
        buf[i] = bytes[i];
      }
      buf[bytes.length] = 0;
      res = fn(buf);
      return _readCString(res);
    } finally {
      // 先释放 Rust 侧返回串，再释放入参缓冲
      if (res != null) {
        try {
          freeFn(res);
        } catch (_) {
          // 释放失败不掩盖原始异常
        }
      }
      if (buf != null) {
        _Malloc.free(buf);
      }
    }
  }

  static String _readCString(Pointer<Uint8> p) {
    if (p.address == 0) return '{"ok":false,"outcome":"ERROR","error":"null_result"}';
    final list = <int>[];
    var i = 0;
    while (true) {
      final b = p[i];
      if (b == 0) break;
      list.add(b);
      i++;
    }
    return utf8.decode(list);
  }
}

class QixueVerdict {
  const QixueVerdict({
    required this.ok,
    required this.outcome,
    required this.eventId,
    this.payloadHash,
    this.error,
  });

  final bool ok;
  final String outcome; // COMMITTED / DUPLICATE / CONFLICT / REJECTED / ERROR
  final String eventId;
  final String? payloadHash;
  final String? error;

  bool get isCommitted => outcome == 'COMMITTED';
  bool get isDuplicate => outcome == 'DUPLICATE';
  bool get isConflict => outcome == 'CONFLICT';
  bool get isRejected => outcome == 'REJECTED' || outcome == 'ERROR';
}

class QixueUnavailable implements Exception {
  QixueUnavailable(this.message);
  final String message;
  @override
  String toString() => 'QixueUnavailable: $message';
}

/// 最小 malloc 封装（避免引入 package:ffi）
class _Malloc {
  static final DynamicLibrary _libc = DynamicLibrary.process();
  static final _m = _libc.lookupFunction<Pointer<Void> Function(IntPtr), Pointer<Void> Function(int)>('malloc');
  static final _f = _libc.lookupFunction<Void Function(Pointer<Void>), void Function(Pointer<Void>)>('free');

  static Pointer<T> allocate<T extends NativeType>(int bytes) => _m(bytes).cast<T>();
  static void free(Pointer p) => _f(p.cast<Void>());
}
