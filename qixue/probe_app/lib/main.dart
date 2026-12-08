// 阶段 0 · 门禁 G0.2 真机验证载体（v2）
// 按审查意见补充：
//   1 预热后连续三轮各 10 万次，逐轮记录 RSS，判断是否趋于稳定
//   2 单次调用延迟 p50 / p95 / p99
//   3 JSON 序列化与反序列化耗时单独计量
//   4 连续调用吞吐量
//   5 Dart FFI 触发 Rust panic 后应用存活、后续调用正常
//   6 Android Release 模式实测（本工程以 release 构建安装）
//
// 输出：界面 + logcat（adb logcat -s flutter | grep QX）
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';

final DynamicLibrary _libc = DynamicLibrary.process();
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

typedef _VerC = Uint32 Function();
typedef _VerD = int Function();
typedef _EvalC = Pointer<Uint8> Function(Pointer<Uint8>);
typedef _EvalD = Pointer<Uint8> Function(Pointer<Uint8>);
typedef _FreeN = Void Function(Pointer<Uint8>);
typedef _FreeD = void Function(Pointer<Uint8>);

late final int Function() abiVersion;
late final Pointer<Uint8> Function(Pointer<Uint8>) evaluate;
late final void Function(Pointer<Uint8>) qxFree;

int pass = 0, fail = 0;
final lines = <String>[];

void log(String s) {
  lines.add(s);
  // ignore: avoid_print
  print('QX $s');
}

void check(String name, bool ok, [String? detail]) {
  if (ok) {
    pass++;
    log('[PASS] $name${detail == null ? '' : '  $detail'}');
  } else {
    fail++;
    log('[FAIL] $name${detail == null ? '' : '  $detail'}');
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

double mb(int bytes) => bytes / (1024 * 1024);

double pct(List<int> sortedUs, double p) {
  if (sortedUs.isEmpty) return 0;
  final idx = ((sortedUs.length - 1) * p).round();
  return sortedUs[idx].toDouble();
}


/// 读 /proc/self/status 的 VmRSS / VmSize，用于区分整体 RSS 与虚拟内存
Map<String, double> readProcMem() {
  try {
    final s = File('/proc/self/status').readAsStringSync();
    double grab(String k) {
      final m = RegExp('^' + k + r':\s+(\d+)\s+kB', multiLine: true).firstMatch(s);
      return m == null ? -1 : int.parse(m.group(1)!) / 1024.0;
    }
    return {'rss': grab('VmRSS'), 'vmsize': grab('VmSize'), 'vmdata': grab('VmData')};
  } catch (_) {
    return {'rss': -1, 'vmsize': -1, 'vmdata': -1};
  }
}

void main() {
  runApp(const MaterialApp(home: ProbePage()));
}

class ProbePage extends StatefulWidget {
  const ProbePage({super.key});
  @override
  State<ProbePage> createState() => _ProbePageState();
}

class _ProbePageState extends State<ProbePage> {
  bool done = false;
  String? _runId;

  @override
  void initState() {
    super.initState();
    Future(() => _run());
  }

  void _run() {
    final startedAt = DateTime.now().toIso8601String();
    _runId = startedAt;
    log('=== G0.2 真机 FFI 验证 v3 ===');
    log('run_id=$startedAt');
    log('platform=${Platform.operatingSystem} version=${Platform.version}');
    log('locale=${Platform.localeName}');

    // 0 dlopen
    try {
      final lib = DynamicLibrary.open('libqixue_probe.so');
      abiVersion = lib.lookupFunction<_VerC, _VerD>('qx_abi_version');
      evaluate = lib.lookupFunction<_EvalC, _EvalD>('qx_evaluate');
      qxFree = lib.lookupFunction<_FreeN, _FreeD>('qx_free');
      pass++;
      log('[PASS] dlopen libqixue_probe.so');
    } catch (e) {
      fail++;
      log('[FAIL] dlopen: $e');
      setState(() => done = true);
      return;
    }

    // 1 ABI
    final v = abiVersion();
    log('abi=0x${v.toRadixString(16).padLeft(8, '0')} (主 ${v >> 16} 次 ${v & 0xffff})');
    check('ABI 主版本 == 1', (v >> 16) == 1);

    // 2 功能
    check('sum([1,2,3])==6', call('{"op":"sum","xs":[1,2,3]}').contains('"value":6'));
    check('sum([])==0', call('{"op":"sum","xs":[]}').contains('"value":0'));
    check('echo 计数', call('{"op":"echo","xs":[5,6]}').contains('"value":2'));
    check('大输入 10k', call('{"op":"sum","xs":${jsonEncode(List.filled(10000, 1))}}').contains('"value":10000'));

    // 3 异常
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
    qxFree(Pointer<Uint8>.fromAddress(0));
    check('qx_free(null) 不崩', true);

    // 4 panic 恢复（要求 4）
    log('--- panic 恢复测试 ---');
    final panicOut = call('{"op":"boom"}');
    check('panic 被 catch_unwind 拦截', panicOut.contains('panic_caught'), panicOut);
    var afterOk = true;
    for (var i = 0; i < 100; i++) {
      if (!call('{"op":"sum","xs":[1,2,3]}').contains('"value":6')) {
        afterOk = false;
        break;
      }
    }
    check('panic 后连续 100 次调用正常', afterOk);
    check('应用存活（执行到此行）', true);

    // 5 预热
    log('--- 预热 5000 次 ---');
    for (var i = 0; i < 5000; i++) {
      call('{"op":"sum","xs":[1,2,3]}');
    }
    final rssAfterWarm = ProcessInfo.currentRss;
    log('预热后 RSS=${mb(rssAfterWarm).toStringAsFixed(1)} MB');

    // 6 内存专项：10 轮正常路径 + 5 轮异常路径（要求 1）
    log('--- 正常路径 10 轮 × 100k ---');
    final normalRss = <double>[];
    for (var r = 1; r <= 10; r++) {
      for (var i = 0; i < 100000; i++) {
        call('{"op":"sum","xs":[1,2,3]}');
      }
      final m = readProcMem();
      normalRss.add(m['rss'] ?? -1);
      log('N$r rss=${(m['rss'] ?? -1).toStringAsFixed(2)} vmsize=${(m['vmsize'] ?? -1).toStringAsFixed(0)} vmdata=${(m['vmdata'] ?? -1).toStringAsFixed(0)}');
    }
    final nDrift = normalRss.last - normalRss.first;
    final nMaxStep = () {
      double mx = 0;
      for (var i = 1; i < normalRss.length; i++) {
        final d = normalRss[i] - normalRss[i - 1];
        if (d > mx) mx = d;
      }
      return mx;
    }();
    log('正常路径 N1→N10 漂移 ${nDrift.toStringAsFixed(2)} MB，单轮最大跳变 ${nMaxStep.toStringAsFixed(2)} MB');
    // 判据（原 4MB 判据保留，另加趋势判据）
    check('正常路径 N1→N3 漂移 < 4MB（原判据）', (normalRss[2] - normalRss[0]).abs() < 4,
        '${(normalRss[2] - normalRss[0]).toStringAsFixed(2)} MB');
    check('正常路径 N8→N10 趋于稳定（末段漂移 < 2MB）',
        (normalRss[9] - normalRss[7]).abs() < 2, '${(normalRss[9] - normalRss[7]).toStringAsFixed(2)} MB');

    log('--- 异常路径 5 轮 × 10k ---');
    final errRss = <double>[];
    for (var r = 1; r <= 5; r++) {
      for (var i = 0; i < 10000; i++) {
        call('{oops');
        call('{"op":"nope"}');
      }
      final m = readProcMem();
      errRss.add(m['rss'] ?? -1);
      log('E$r rss=${(m['rss'] ?? -1).toStringAsFixed(2)}');
    }
    final eDrift = errRss.last - errRss.first;
    log('异常路径 E1→E5 漂移 ${eDrift.toStringAsFixed(2)} MB（2 万次异常调用/轮）');
    check('异常路径漂移 < 3MB', eDrift.abs() < 3, '${eDrift.toStringAsFixed(2)} MB');

    // 7 延迟分位数（要求 2）
    log('--- 延迟采样 20000 次 ---');
    final samples = <int>[];
    final swAll = Stopwatch()..start();
    for (var i = 0; i < 20000; i++) {
      final sw = Stopwatch()..start();
      call('{"op":"sum","xs":[1,2,3]}');
      sw.stop();
      samples.add(sw.elapsedMicroseconds);
    }
    swAll.stop();
    samples.sort();
    final p50 = pct(samples, 0.50);
    final p95 = pct(samples, 0.95);
    final p99 = pct(samples, 0.99);
    final throughput = 20000 / (swAll.elapsedMicroseconds / 1e6);
    log('p50=${p50.toStringAsFixed(1)}µs p95=${p95.toStringAsFixed(1)}µs p99=${p99.toStringAsFixed(1)}µs');
    log('吞吐 ${throughput.toStringAsFixed(0)} 次/秒');
    check('p99 < 1000µs', p99 < 1000, '${p99.toStringAsFixed(1)} µs');
    check('吞吐 > 2000 次/秒', throughput > 2000, '${throughput.toStringAsFixed(0)}/s');

    // 8 JSON 编解码开销（要求 3）
    log('--- JSON 编解码单独计量 ---');
    final payload = '{"op":"sum","xs":${jsonEncode(List.filled(100, 1))}}';
    final swEnc = Stopwatch()..start();
    for (var i = 0; i < 20000; i++) {
      jsonEncode({'op': 'sum', 'xs': List.filled(100, 1)});
    }
    swEnc.stop();
    final encUs = swEnc.elapsedMicroseconds / 20000;
    final swDec = Stopwatch()..start();
    for (var i = 0; i < 20000; i++) {
      jsonDecode(payload);
    }
    swDec.stop();
    final decUs = swDec.elapsedMicroseconds / 20000;
    log('jsonEncode(100 元素)=${encUs.toStringAsFixed(1)}µs  jsonDecode=${decUs.toStringAsFixed(1)}µs');

    log('=== 结果 PASS $pass FAIL $fail ===');
    setState(() => done = true);
    _dumpToFile();
  }

  String _runIdSafe() => (_runId ?? 'unknown').replaceAll(RegExp(r'[^0-9A-Za-z]'), '');

  Future<void> _dumpToFile() async {
    final text = lines.join('\n');
    // 应用专属外部目录，通过官方 API 获取，不申请任何存储权限
    try {
      final dir = await getExternalStorageDirectory();
      if (dir != null) {
        final f = File('${dir.path}/probe_result_${_runIdSafe()}.txt');
        await f.writeAsString(text);
        log('[DUMP] ok ${f.path}');
        return;
      }
    } catch (e) {
      log('[DUMP] externalFilesDir 失败：$e');
    }
    try {
      final dir = await getApplicationSupportDirectory();
      final f = File('${dir.path}/probe_result_${_runIdSafe()}.txt');
      await f.writeAsString(text);
      log('[DUMP] ok(内部) ${f.path}');
    } catch (e) {
      log('[DUMP] 内部目录失败：$e');
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text(done ? 'G0.2 P$pass/F$fail' : 'G0.2 运行中')),
      body: ListView(
        padding: const EdgeInsets.all(8),
        children: [
          for (final l in lines)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 1),
              child: Text(l, style: const TextStyle(fontFamily: 'monospace', fontSize: 10)),
            ),
        ],
      ),
    );
  }
}
