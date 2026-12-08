// 测试工具：每个用例独立临时数据库 + 自动清理
//
// 原则：
//   1 每个用例从干净库开始（唯一临时文件，不用共享 inMemoryDatabasePath）
//   2 databaseFactory 只初始化一次（setUpAll）
//   3 addTearDown 关闭并删除
//   4 复用 QixueStore.createSchema，杜绝测试 schema 漂移
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:yibubang/core/qixue/qixue_answer_flow.dart';
import 'package:yibubang/core/qixue/qixue_bridge.dart';
import 'package:yibubang/core/qixue/qixue_store.dart';

int _seq = 0;

/// 只在 setUpAll 调用一次
void initSqflite() {
  databaseFactory = databaseFactoryFfi;
}

/// 打开一个全新的临时库；调用方无需手动关闭（addTearDown 已注册）
Future<QixueStore> freshStore({String tag = 'qixue'}) async {
  final path =
      '${Directory.systemTemp.path}/${tag}_${DateTime.now().microsecondsSinceEpoch}_${_seq++}.db';
  final db = await databaseFactory.openDatabase(
    path,
    options: OpenDatabaseOptions(
      version: QixueStore.schemaVersion,
      onCreate: QixueStore.createSchema,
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
  return QixueStore.forTesting(db);
}

/// 打开 flow；每次都是全新库
Future<QixueAnswerFlow> freshFlow(QixueCore? core, {String tag = 'qixue'}) async {
  final store = await freshStore(tag: tag);
  return QixueAnswerFlow(store: store, bridge: core);
}

/// 打开一个可复用同一文件路径的库（用于 T14 关闭重开）
Future<(QixueStore, String)> freshStoreWithPath({String tag = 'qixue'}) async {
  final path =
      '${Directory.systemTemp.path}/${tag}_${DateTime.now().microsecondsSinceEpoch}_${_seq++}.db';
  final db = await databaseFactory.openDatabase(
    path,
    options: OpenDatabaseOptions(
      version: QixueStore.schemaVersion,
      onCreate: QixueStore.createSchema,
    ),
  );
  addTearDown(() {
    final f = File(path);
    if (f.existsSync()) {
      try {
        f.deleteSync();
      } catch (_) {}
    }
  });
  return (QixueStore.forTesting(db), path);
}

/// 重开同一路径
Future<QixueStore> reopenStore(String path) async {
  final db = await databaseFactory.openDatabase(
    path,
    options: OpenDatabaseOptions(
      version: QixueStore.schemaVersion,
      onCreate: QixueStore.createSchema,
    ),
  );
  return QixueStore.forTesting(db);
}
