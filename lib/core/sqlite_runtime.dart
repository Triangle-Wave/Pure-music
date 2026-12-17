import 'dart:ffi' as ffi;
import 'dart:io';

import 'package:path/path.dart' as path;
import 'package:sqlite3/open.dart';

/// 系统自带的 winsqlite3.dll 只给 Windows 组件自己用，ABI 与版本都不受保证，
/// 大事务写入时可能把堆写坏（进程级 0xC0000374）。程序目录里带了官方
/// sqlite3.dll（由 sqlite3_flutter_libs 打进产物）时优先用它。
///
/// 所有打开 SQLite 的地方都必须先调一次，保证整个进程只加载同一个库，
/// 避免一份数据被两个不同版本的 SQLite 同时持有。
void ensureSqliteRuntime() {
  if (_applied) return;
  _applied = true;
  if (!Platform.isWindows) return;
  final exeDir = File(Platform.resolvedExecutable).parent.path;
  // 打包后所有根目录 DLL 移入 dll\ 子目录，优先查那里，其次兼容旧布局的
  // exe 同目录；两处都不存在时保持默认解析。
  final bundled = File(path.join(exeDir, 'dll', 'sqlite3.dll'));
  final fallback = File(path.join(exeDir, 'sqlite3.dll'));
  final target = bundled.existsSync() ? bundled : fallback;
  if (!target.existsSync()) return;
  open.overrideFor(
    OperatingSystem.windows,
    () => ffi.DynamicLibrary.open(target.path),
  );
}

bool _applied = false;
