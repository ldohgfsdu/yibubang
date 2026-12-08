// 阶段 0 门禁 2 的 Dart 侧验证：不依赖 package:ffi，自包含 malloc/free
// 用法：dart run test_ffi.dart [库路径]
//   Linux  : ./target/release/libqixue_probe.so
//   Android: libqixue_probe.so（打进 jniLibs 后在设备上跑）
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

// ---------- libc ----------
final DynamicLibrary _libc = Platform.isAndroid || Platform.isLinux
    ? DynamicLibrary.process()
    : DynamicLibrary.process();

final _malloc = _libc.lookupFunction<Pointer<Void> Function(IntPtr), Pointer<Void> Function(int)>('malloc');
final _free = _libc.lookupFunction<Void Function(Pointer<Void>), void Function(Pointer<Void>)>('free');

Pointer<Uint8> toC(String s) {
  final bytes = utf8.encode(s);
  final p = _malloc(bytes.length + 1).cast<Uint8>();
  for (var i = 0; i < bytes.length; i++) {
    p[i] = bytes[i];
  }
  p[bytes.length] = 0;
  return p;
}

String fromC(Pointer<Uint8> p) {
  if (p.address == 0) return '<null>';
  final buf = <int>[];
  var i = 0;
  while (true) {
    final b = p[i];
    if (b == 0) break;
    buf.add(b);
    i++;
  }
  return utf8.decode(buf);
}

// ---------- 库 ----------
typedef _VerC = Uint32 Function();
typedef _VerD = int Function();
typedef _EvalC = Pointer<Uint8> Function(Pointer<Uint8>);
typedef _EvalD = Pointer<Uint8> Function(Pointer<Uint8>);
typedef _FreeNative = Void Function(Pointer<Uint8>);
typedef _FreeDart = void Function(Pointer<Uint8>);

late final DynamicLibrary lib;
late final int Function() abiVersion;
late final Pointer<Uint8> Function(Pointer<Uint8>) evaluate;
late final void Function(Pointer<Uint8>) qxFree;

int pass = 0, fail = 0;
void check(String name, bool cond, [String? detail]) {
  if (cond) {
    pass++;
    print('  [PASS] $name${detail == null ? '' : '  $detail'}');
  } else {
    fail++;
    print('  [FAIL] $name${detail == null ? '' : '  $detail'}');
  }
}

String call(String input) {
  final req = toC(input);
  final res = evaluate(req);
  final out = fromC(res);
  qxFree(res);
  _free(req.cast<Void>());
  return out;
}

void main(List<String> args) {
  final path = args.isNotEmpty
      ? args[0]
      : (Platform.isLinux ? 'target/release/libqixue_probe.so' : 'libqixue_probe.so');
  print('加载 $path');
  lib = DynamicLibrary.open(path);

  abiVersion = lib.lookupFunction<_VerC, _VerD>('qx_abi_version');
  evaluate = lib.lookupFunction<_EvalC, _EvalD>('qx_evaluate');
  qxFree = lib.lookupFunction<_FreeNative, _FreeDart>('qx_free');

  print('\n=== 1 ABI 版本 ===');
  final v = abiVersion();
  print('  abi = 0x${v.toRadixString(16).padLeft(8, '0')}  (主 ${v >> 16} 次 ${v & 0xffff})');
  check('主版本 == 1', (v >> 16) == 1);

  print('\n=== 2 正常输入 ===');
  check('sum([1,2,3]) == 6', call('{"op":"sum","xs":[1,2,3]}').contains('"value":6'));
  check('sum([]) == 0', call('{"op":"sum","xs":[]}').contains('"value":0'));
  check('echo 计数', call('{"op":"echo","xs":[5,6]}').contains('"value":2'));
  check('大输入 10k 元素', call('{"op":"sum","xs":${jsonEncode(List.filled(10000, 1))}}').contains('"value":10000'));

  print('\n=== 3 异常输入 ===');
  check('空串', call('').contains('empty_input'));
  check('非法 JSON', call('{oops').contains('invalid_json'));
  check('未知 op', call('{"op":"nope"}').contains('unknown_op'));
  check('字段类型错', call('{"op":"sum","xs":"abc"}').contains('invalid_json'));
  {
    final res = evaluate(Pointer<Uint8>.fromAddress(0));
    final out = fromC(res);
    qxFree(res);
    check('空指针', out.contains('null_pointer'), out);
  }
  {
    // 非法 UTF-8：0xFF 0xFE
    final p = _malloc(3).cast<Uint8>();
    p[0] = 0xFF;
    p[1] = 0xFE;
    p[2] = 0;
    final res = evaluate(p);
    final out = fromC(res);
    qxFree(res);
    _free(p.cast<Void>());
    check('非法 UTF-8', out.contains('invalid_utf8'), out);
  }
  check('qx_free(null) 不崩', () {
    qxFree(Pointer<Uint8>.fromAddress(0));
    return true;
  }());

  print('\n=== 4 内存释放（100k 次循环）===');
  final rssBefore = ProcessInfo.currentRss;
  for (var i = 0; i < 100000; i++) {
    call('{"op":"sum","xs":[1,2,3]}');
  }
  final rssAfter = ProcessInfo.currentRss;
  final growMb = (rssAfter - rssBefore) / (1024 * 1024);
  print('  RSS ${(rssBefore / 1048576).toStringAsFixed(1)} MB → ${(rssAfter / 1048576).toStringAsFixed(1)} MB  增长 ${growMb.toStringAsFixed(2)} MB');
  check('10 万次调用后 RSS 增长 < 8 MB', growMb < 8, '${growMb.toStringAsFixed(2)} MB');

  print('\n=== 结果 ===');
  print('PASS $pass  FAIL $fail');
  exit(fail == 0 ? 0 : 1);
}
