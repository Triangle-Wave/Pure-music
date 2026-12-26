import 'dart:convert';
import 'dart:io';

import 'package:archive/archive_io.dart';
import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:dio/io.dart';
import 'package:path/path.dart' as p;
import 'package:pure_music/core/app_http.dart';
import 'package:pure_music/core/log/log_format.dart';
import 'package:pure_music/core/preference.dart';
import 'package:pure_music/core/settings.dart';
import 'package:pure_music/core/update_checker.dart';
import 'package:pure_music/core/update_route.dart';
import 'package:pure_music/core/utils.dart';
import 'package:pure_music/core/window_lifecycle.dart';

enum UpdateInstallOutcome { installerStarted, portableStarted }

class UpdateInstallException implements Exception {
  UpdateInstallException(this.message);

  final String message;

  @override
  String toString() => message;
}

typedef UpdateProgressCallback = void Function(int received, int total);

typedef UpdatePhaseCallback = void Function(String phase);

void ensureUpdateHasChecksum({
  required UpdateInfo info,
  required UpdateChannel channel,
  required bool portableBuild,
}) {
  if (!info.hasChecksum(channel: channel, portableBuild: portableBuild)) {
    throw UpdateInstallException('缺少更新校验信息，已停止安装');
  }
}

bool isSafePortableEntryPath(String root, String relative) {
  final unified = relative.trim().replaceAll('\\', '/');
  if (unified.isEmpty || p.isAbsolute(unified)) return false;
  final normalized = p.posix.normalize(unified);
  if (normalized == '.' ||
      normalized == '..' ||
      normalized.startsWith('../')) {
    return false;
  }
  final dest = p.normalize(p.join(root, normalized.split('/').join(p.separator)));
  return p.isWithin(p.normalize(root), dest);
}

/// 安装日志是否在本次启动后产生：文件长度增长，或最后写入时间不早于启动时刻。
bool installerLogShowsStart({
  required DateTime startedAt,
  required DateTime? modified,
  required int? baselineLength,
  required int currentLength,
}) {
  if (baselineLength != null && currentLength > baselineLength) return true;
  return modified != null && !modified.isBefore(startedAt);
}

/// 启动安装程序并返回进程 pid；启动失败时抛出原始异常。
///
/// [arguments] 为调用方生成的完整静默更新参数，实现直接传给安装程序即可。
typedef InstallerProcessLauncher =
    Future<int> Function(
      String executable,
      List<String> arguments, {
      required String workingDirectory,
    });

/// 退出当前程序；由安装程序接管后续文件替换与重启。
typedef InstallerExitApp = Future<void> Function();

Future<void> verifyExtractedPortablePackage(String appDir) async {
  final manifestFile = File(
    p.join(appDir, '.update', 'package_manifest.json'),
  );
  if (!await manifestFile.exists()) {
    throw UpdateInstallException('便携版更新包缺少校验清单');
  }
  final decoded = jsonDecode(await manifestFile.readAsString());
  if (decoded is! Map || decoded['files'] is! List) {
    throw UpdateInstallException('便携版更新包校验清单无效');
  }
  final files = decoded['files'] as List;
  var checked = 0;
  for (final entry in files) {
    if (entry is! Map) continue;
    final relative = entry['path'];
    final digest = entry['sha256'];
    if (relative is! String || digest is! String) continue;
    if (!isSafePortableEntryPath(appDir, relative)) {
      throw UpdateInstallException('便携版更新包校验清单无效');
    }
    final file = File(
      p.join(appDir, relative.replaceAll('/', p.separator)),
    );
    if (!await file.exists()) {
      throw UpdateInstallException('便携版更新包不完整');
    }
    if (!RegExp(r'^[0-9a-fA-F]{64}$').hasMatch(digest)) {
      throw UpdateInstallException('便携版更新包校验清单无效');
    }
    final actual = (await sha256.bind(file.openRead()).first).toString();
    if (actual.toLowerCase() != digest.toLowerCase()) {
      throw UpdateInstallException('便携版更新包校验失败');
    }
    checked += 1;
  }
  if (checked == 0) {
    throw UpdateInstallException('便携版更新包校验清单无效');
  }
}

const updateDownloadDirectoryName = 'updates';
const updateDownloadStateFileName = 'download.json';

enum UpdateResumeAction { append, overwrite, alreadyComplete, restart }

class ContentRange {
  const ContentRange(this.start, this.total);

  final int start;
  final int? total;
}

ContentRange? parseContentRange(String? header) {
  if (header == null || header.isEmpty) return null;
  final match = RegExp(
    r'bytes\s+(\d+)-\d+/(\d+|\*)',
  ).firstMatch(header.trim());
  if (match == null) return null;
  final start = int.tryParse(match.group(1)!);
  if (start == null) return null;
  final totalRaw = match.group(2)!;
  if (totalRaw == '*') return ContentRange(start, null);
  final total = int.tryParse(totalRaw);
  if (total == null) return null;
  return ContentRange(start, total);
}

/// 200 表示服务器给了整包，必须覆盖。只有明确的 206 才能接到已有字节后面。
UpdateResumeAction decideUpdateResumeAction({
  required int statusCode,
  required int existingBytes,
  required int? contentRangeStart,
  required int? expectedSize,
}) {
  if (statusCode == HttpStatus.requestedRangeNotSatisfiable) {
    if (expectedSize != null &&
        existingBytes == expectedSize &&
        existingBytes > 0) {
      return UpdateResumeAction.alreadyComplete;
    }
    return UpdateResumeAction.restart;
  }
  if (statusCode == HttpStatus.partialContent) {
    if (contentRangeStart == null || contentRangeStart != existingBytes) {
      return UpdateResumeAction.restart;
    }
    return existingBytes > 0
        ? UpdateResumeAction.append
        : UpdateResumeAction.overwrite;
  }
  if (statusCode == HttpStatus.ok) return UpdateResumeAction.overwrite;
  return UpdateResumeAction.restart;
}

int updateDownloadTotal({
  required UpdateResumeAction action,
  required int existingBytes,
  required int? contentRangeTotal,
  required int? contentLength,
  required int? expectedSize,
}) {
  if (expectedSize != null && expectedSize > 0) return expectedSize;
  if (contentRangeTotal != null && contentRangeTotal > 0) {
    return contentRangeTotal;
  }
  if (contentLength != null && contentLength > 0) {
    if (action == UpdateResumeAction.append) {
      return existingBytes + contentLength;
    }
    return contentLength;
  }
  return existingBytes > 0 ? existingBytes : 0;
}

class UpdateDownloadRecord {
  const UpdateDownloadRecord({
    required this.tagName,
    required this.portable,
    required this.url,
    required this.fileName,
    this.sha256,
    this.expectedSize,
    this.verified = false,
    this.channelName,
    this.updateInfo,
  });

  final String tagName;
  final bool portable;
  final String url;
  final String fileName;
  final String? sha256;
  final int? expectedSize;
  final bool verified;
  final String? channelName;
  final Map<String, dynamic>? updateInfo;

  Map<String, Object?> toJson() => {
    'tagName': tagName,
    'portable': portable,
    'url': url,
    'fileName': fileName,
    if (sha256 != null) 'sha256': sha256,
    if (expectedSize != null) 'expectedSize': expectedSize,
    if (verified) 'verified': true,
    if (channelName != null) 'channel': channelName,
    if (updateInfo != null) 'updateInfo': updateInfo,
  };

  UpdateDownloadRecord withNotice({
    required bool verified,
    required String channelName,
    required Map<String, dynamic> updateInfo,
  }) {
    return UpdateDownloadRecord(
      tagName: tagName,
      portable: portable,
      url: url,
      fileName: fileName,
      sha256: sha256,
      expectedSize: expectedSize,
      verified: verified,
      channelName: channelName,
      updateInfo: updateInfo,
    );
  }

  static UpdateDownloadRecord? tryParse(Object? value) {
    if (value is! Map) return null;
    final tagName = _recordString(value['tagName']);
    final url = _recordString(value['url']);
    final fileName = _recordString(value['fileName']);
    final portable = value['portable'];
    if (tagName == null ||
        url == null ||
        fileName == null ||
        portable is! bool ||
        !_isUpdatePayloadName(fileName)) {
      return null;
    }
    final sha256 = _recordString(value['sha256'])?.toLowerCase();
    if (sha256 != null && !RegExp(r'^[0-9a-f]{64}$').hasMatch(sha256)) {
      return null;
    }
    final expectedSize = value['expectedSize'];
    if (expectedSize != null && expectedSize is! int) return null;
    final updateInfoRaw = value['updateInfo'];
    Map<String, dynamic>? updateInfo;
    if (updateInfoRaw is Map) {
      updateInfo = Map<String, dynamic>.from(updateInfoRaw);
    }
    return UpdateDownloadRecord(
      tagName: tagName,
      portable: portable,
      url: url,
      fileName: fileName,
      sha256: sha256,
      expectedSize: expectedSize,
      verified: value['verified'] == true,
      channelName: _recordString(value['channel']),
      updateInfo: updateInfo,
    );
  }

  bool matches({
    required String tagName,
    required bool portable,
    required String url,
    required String fileName,
    required String? sha256,
    required int? expectedSize,
  }) {
    if (this.tagName != tagName ||
        this.portable != portable ||
        this.fileName != fileName) {
      return false;
    }
    // 不同线路的残余字节不能续接：代理、Gitee 与直连的主机必须一致。
    final savedHost = _recordUrlHost(this.url);
    final nextHost = _recordUrlHost(url);
    if (savedHost.isEmpty || nextHost.isEmpty || savedHost != nextHost) {
      return false;
    }
    if (expectedSize != null &&
        this.expectedSize != null &&
        this.expectedSize != expectedSize) {
      return false;
    }
    final nextSha = sha256?.trim().toLowerCase();
    final savedSha = this.sha256?.trim().toLowerCase();
    if (nextSha != null &&
        savedSha != null &&
        nextSha.isNotEmpty &&
        savedSha.isNotEmpty) {
      return nextSha == savedSha;
    }
    return this.url == url;
  }
}

bool shouldRemoveCachedUpdate(String cachedTag, String currentVersion) {
  return UpdateChecker.compareSemVer(cachedTag, currentVersion) <= 0;
}

bool _isUpdatePayloadName(String fileName) {
  if (fileName.isEmpty ||
      fileName == '.' ||
      fileName == '..' ||
      fileName == updateDownloadStateFileName) {
    return false;
  }
  return fileName == p.basename(fileName) &&
      !fileName.contains('/') &&
      !fileName.contains('\\');
}

String? _recordString(Object? value) {
  if (value is! String) return null;
  final normalized = value.trim();
  return normalized.isEmpty ? null : normalized;
}

String _recordUrlHost(String value) {
  final uri = Uri.tryParse(value.trim());
  return uri?.host.toLowerCase() ?? '';
}

String? updatePayloadPath(Directory directory, String fileName) {
  if (!_isUpdatePayloadName(fileName)) return null;
  final path = p.normalize(p.join(directory.path, fileName));
  if (!p.isWithin(p.normalize(directory.path), path)) return null;
  return path;
}

Future<void> cleanupCachedUpdateDownload({
  Directory? directory,
  String? currentVersion,
}) async {
  final dir =
      directory ??
      Directory(
        p.join((await getAppDataDir()).path, updateDownloadDirectoryName),
      );
  if (!await dir.exists()) return;
  final stateFile = File(p.join(dir.path, updateDownloadStateFileName));
  final record = await _readUpdateDownloadRecord(stateFile);
  if (record == null) {
    if (await stateFile.exists()) await _deleteUpdateFile(stateFile.path);
    return;
  }
  final version = currentVersion ?? AppSettings.version;
  if (!shouldRemoveCachedUpdate(record.tagName, version)) return;

  final again = await _readUpdateDownloadRecord(stateFile);
  if (again == null ||
      again.tagName != record.tagName ||
      again.fileName != record.fileName) {
    return;
  }
  final payload = updatePayloadPath(dir, again.fileName);
  if (payload != null) await _deleteUpdateFile(payload);
  if (payload != null && await File(payload).exists()) return;
  await _deleteUpdateFile(stateFile.path);
}

class VerifiedUpdateNotice {
  const VerifiedUpdateNotice({
    required this.info,
    required this.channel,
    required this.path,
  });

  final UpdateInfo info;
  final UpdateChannel channel;
  final String path;
}

Future<void> rememberVerifiedUpdatePackage({
  required String savePath,
  required UpdateInfo info,
  required UpdateChannel channel,
}) async {
  final stateFile = File(
    p.join(p.dirname(savePath), updateDownloadStateFileName),
  );
  final existing = await _readUpdateDownloadRecord(stateFile);
  if (existing == null) return;
  final next = existing.withNotice(
    verified: true,
    channelName: channel.name,
    updateInfo: info.toJson(),
  );
  await writeTextFileAtomically(stateFile.path, jsonEncode(next.toJson()));
}

Future<VerifiedUpdateNotice?> readVerifiedUpdateNotice({
  Directory? directory,
  String? currentVersion,
}) async {
  final dir =
      directory ??
      Directory(
        p.join((await getAppDataDir()).path, updateDownloadDirectoryName),
      );
  if (!await dir.exists()) return null;
  final record = await _readUpdateDownloadRecord(
    File(p.join(dir.path, updateDownloadStateFileName)),
  );
  final saved = record?.updateInfo;
  if (record == null || !record.verified || saved == null) return null;
  final version = currentVersion ?? AppSettings.version;
  if (shouldRemoveCachedUpdate(record.tagName, version)) return null;
  final payload = updatePayloadPath(dir, record.fileName);
  if (payload == null) return null;
  final file = File(payload);
  if (!await file.exists()) return null;
  if (record.expectedSize != null &&
      await file.length() != record.expectedSize) {
    return null;
  }
  final info = UpdateInfo.fromJson(saved);
  if (info.tagName.isEmpty) return null;
  return VerifiedUpdateNotice(
    info: info,
    // 历史下载记录统一按 GitHub 渠道处理。
    channel: UpdateChannel.supported,
    path: payload,
  );
}

Future<UpdateDownloadRecord?> _readUpdateDownloadRecord(File file) async {
  if (!await file.exists()) return null;
  try {
    return UpdateDownloadRecord.tryParse(jsonDecode(await file.readAsString()));
  } catch (_) {
    return null;
  }
}

Future<void> _deleteUpdateFile(String path) async {
  try {
    final file = File(path);
    if (await file.exists()) await file.delete();
  } catch (_) {}
}

class UpdateInstaller {
  UpdateInstaller._();

  static const _portableSupportDirectory = '.update';

  /// Dart 侧安装步骤日志文件名，位于 `<数据根>\updates\`。
  static const _installerUpdateLogFileName = 'installer_update.log';

  /// Inno Setup 安装日志文件名，仅用于 `/LOG=`，位于 `<数据根>\updates\`。
  static const _installerSetupLogFileName = 'installer_setup.log';

  static Future<UpdateInstallOutcome> run({
    required UpdateInfo info,
    required UpdateChannel channel,
    required CancelToken cancelToken,
    required UpdateProgressCallback onProgress,
    required UpdatePhaseCallback onPhase,
  }) async {
    final savePath = await downloadVerified(
      info: info,
      channel: channel,
      cancelToken: cancelToken,
      onProgress: onProgress,
      onPhase: onPhase,
    );
    return installDownloaded(savePath: savePath, onPhase: onPhase);
  }

  /// 下载并按 version.json 的 SHA256 校验更新包。
  ///
  /// [channel] 仅保留调用方语义；实际下载线路由设置决定。
  static Future<String> downloadVerified({
    required UpdateInfo info,
    required UpdateChannel channel,
    required CancelToken cancelToken,
    required UpdateProgressCallback onProgress,
    required UpdatePhaseCallback onPhase,
  }) async {
    final candidates = updateDownloadCandidates(
      route: AppPreference.instance.updateDownloadRoute,
      directUrl: info.downloadUrl(
        channel: UpdateChannel.github,
        portableBuild: portableBuild,
      ),
      giteeUrl: info.downloadUrl(
        channel: UpdateChannel.gitee,
        portableBuild: portableBuild,
      ),
    );
    log.update.debug(
      'legacy',
      '[UpdateInstaller] 下载线路 '
      '${AppPreference.instance.updateDownloadRoute.name}',
      fields: {
        'channel': channel.name,
        'candidates': candidates.length,
      },
    );
    if (candidates.isEmpty) {
      throw UpdateInstallException('缺少下载地址');
    }
    ensureUpdateHasChecksum(
      info: info,
      channel: UpdateChannel.github,
      portableBuild: portableBuild,
    );

    // 校验值只取官方清单的 sha256（或官方源上的独立校验文件），与安装包
    // 下载线路无关；下载代理仅作用于 HTTP 传输，不改期望值。
    final proxy = AppPreference.instance.downloadProxy;
    final customProxy = proxy != null && proxy.isNotEmpty ? proxy : null;
    final dio = _buildDio(customProxy);
    try {
      final expectedSha = await _resolveExpectedSha256ForDownload(
        info: info,
        portableBuild: portableBuild,
        cancelToken: cancelToken,
        dio: dio,
      );
      final expectedSize = info.downloadSize(portableBuild: portableBuild);

      try {
        final savePath = await runUpdateDownloadAttempts<String>(
          candidates: candidates,
          attempt: (candidate) => _downloadCandidate(
            candidate: candidate,
            tagName: info.tagName,
            expectedSha: expectedSha,
            expectedSize: expectedSize,
            cancelToken: cancelToken,
            onProgress: onProgress,
            onPhase: onPhase,
            dio: dio,
          ),
          onFailure: (failure) {
            log.update.warn(
              'legacy',
              '[UpdateInstaller] 下载线路失败：${failure.candidate.label} '
              '${failure.detail}',
              fields: {
                'source': failure.candidate.source.name,
                'host': failure.candidate.host,
                'reason': failure.reason.name,
                if (failure.statusCode != null) 'status': failure.statusCode,
              },
            );
          },
        );
        return savePath;
      } on UpdateDownloadAggregateException catch (error) {
        throw UpdateInstallException(error.message);
      }
    } finally {
      if (customProxy != null) {
        _closeDioQuietly(dio);
      }
    }
  }

  /// 单条线路：下载、长度检查、SHA256 校验；任一步失败都只让该线路失败。
  static Future<String> _downloadCandidate({
    required UpdateDownloadCandidate candidate,
    required String tagName,
    required String expectedSha,
    required int? expectedSize,
    required CancelToken cancelToken,
    required UpdateProgressCallback onProgress,
    required UpdatePhaseCallback onPhase,
    required Dio dio,
  }) async {
    try {
      if (!isAllowedUpdateDownloadUrlForRoute(candidate.url)) {
        throw const UpdateDownloadAttemptException(
          UpdateDownloadFailureReason.invalidUrl,
        );
      }
      final savePath = await _prepareResumeSave(
        tagName: tagName,
        url: candidate.url,
        sha256: expectedSha,
        expectedSize: expectedSize,
      );

      onPhase('正在下载');
      await _downloadResumable(
        url: candidate.url,
        savePath: savePath,
        expectedSize: expectedSize,
        cancelToken: cancelToken,
        onProgress: onProgress,
        dio: dio,
      );

      final downloaded = File(savePath);
      final downloadedLength = await downloaded.exists()
          ? await downloaded.length()
          : 0;
      if (downloadedLength == 0) {
        await _discardDownloadedUpdate(savePath);
        throw const UpdateDownloadAttemptException(
          UpdateDownloadFailureReason.empty,
        );
      }
      if (expectedSize != null && downloadedLength > expectedSize) {
        await _discardDownloadedUpdate(savePath);
        throw const UpdateDownloadAttemptException(
          UpdateDownloadFailureReason.unknown,
        );
      }
      if (expectedSize != null && downloadedLength < expectedSize) {
        throw const UpdateDownloadAttemptException(
          UpdateDownloadFailureReason.incomplete,
        );
      }

      onPhase('正在校验');
      final ok = await _verifySha256(savePath, expectedSha);
      if (!ok) {
        await _discardDownloadedUpdate(savePath);
        log.update.warn(
          'legacy',
          '[UpdateInstaller] 线路 SHA256 校验不通过，标记为不可信：'
          '${candidate.label}',
          fields: {
            'source': candidate.source.name,
            'host': candidate.host,
            'sha256': expectedSha,
          },
        );
        throw const UpdateDownloadAttemptException(
          UpdateDownloadFailureReason.checksum,
        );
      }
      log.update.info(
        'legacy',
        '[UpdateInstaller] 线路 SHA256 校验通过：${candidate.label}',
        fields: {
          'source': candidate.source.name,
          'host': candidate.host,
        },
      );
      return savePath;
    } on UpdateDownloadAttemptException {
      rethrow;
    } on DioException catch (error) {
      throw UpdateDownloadAttemptException(
        _failureReasonForDio(error),
        statusCode: error.response?.statusCode,
        cause: error,
      );
    } on UpdateInstallException catch (error) {
      throw UpdateDownloadAttemptException(
        _failureReasonForInstallMessage(error.message),
        cause: error,
      );
    } on FileSystemException catch (error) {
      log.update.warn(
        'legacy',
        '[UpdateInstaller] 写入更新文件失败：${error.message}',
        fields: {
          'host': candidate.host,
          'path': error.path ?? '',
        },
        error: error,
      );
      throw UpdateDownloadAttemptException(
        UpdateDownloadFailureReason.disk,
        cause: error,
      );
    } catch (error) {
      log.update.warn(
        'legacy',
        '[UpdateInstaller] 下载线路异常：${error.runtimeType}',
        fields: {'host': candidate.host},
        error: error,
      );
      throw UpdateDownloadAttemptException(
        UpdateDownloadFailureReason.unknown,
        cause: error,
      );
    }
  }

  static UpdateDownloadFailureReason _failureReasonForDio(
    DioException error,
  ) {
    final type = error.type;
    if (type == DioExceptionType.connectionTimeout ||
        type == DioExceptionType.receiveTimeout ||
        type == DioExceptionType.sendTimeout) {
      return UpdateDownloadFailureReason.timeout;
    }
    if (type == DioExceptionType.cancel) {
      return UpdateDownloadFailureReason.cancelled;
    }
    if (type == DioExceptionType.badResponse) {
      final status = error.response?.statusCode;
      if (status == HttpStatus.notFound || status == HttpStatus.gone) {
        return UpdateDownloadFailureReason.notFound;
      }
      if (status != null && status >= 500) {
        return UpdateDownloadFailureReason.server;
      }
      return UpdateDownloadFailureReason.unknown;
    }
    return UpdateDownloadFailureReason.connection;
  }

  static UpdateDownloadFailureReason _failureReasonForInstallMessage(
    String message,
  ) {
    if (message.contains('校验')) return UpdateDownloadFailureReason.checksum;
    if (message.contains('路径非法') || message.contains('缺少下载地址')) {
      return UpdateDownloadFailureReason.invalidUrl;
    }
    if (message.contains('为空')) return UpdateDownloadFailureReason.empty;
    if (message.contains('未完成')) {
      return UpdateDownloadFailureReason.incomplete;
    }
    return UpdateDownloadFailureReason.unknown;
  }

  static Future<UpdateInstallOutcome> installDownloaded({
    required String savePath,
    required UpdatePhaseCallback onPhase,
  }) async {
    if (portableBuild) {
      return _startPortableUpdate(archivePath: savePath, onPhase: onPhase);
    }
    return _startInstallerUpdate(installerPath: savePath, onPhase: onPhase);
  }

  /// 安装版更新：以静默参数启动 Inno Setup 安装程序，由安装器关闭当前程序。
  /// 安装完成后安装器的 Run 段在 `/AUTOSTART` 下启动新版，这里不额外重启。
  static Future<UpdateInstallOutcome> _startInstallerUpdate({
    required String installerPath,
    required UpdatePhaseCallback onPhase,
  }) async {
    Directory updateDirectory;
    try {
      updateDirectory = await _updateSupportDirectory();
    } catch (error, stackTrace) {
      log.update.warn(
        'legacy',
        '[UpdateInstaller] 创建更新目录失败：$error',
        error: error,
        stackTrace: stackTrace,
      );
      throw UpdateInstallException(
        '准备安装程序失败：无法创建更新目录。可手动运行：$installerPath',
      );
    }
    return startInstallerUpdate(
      installerPath: installerPath,
      executablePath: Platform.resolvedExecutable,
      logPath: p.join(updateDirectory.path, _installerUpdateLogFileName),
      onPhase: onPhase,
    );
  }

  /// 静默启动安装程序：安装器按 CloseApplications 关闭当前程序并静默覆盖
  /// 上次安装目录；启动成功后退出现有进程，启动失败保留安装包供手动运行。
  static Future<UpdateInstallOutcome> startInstallerUpdate({
    required String installerPath,
    required String executablePath,
    required String logPath,
    required UpdatePhaseCallback onPhase,
    InstallerProcessLauncher? launchProcess,
    InstallerExitApp? exitApp,
  }) async {
    final appDir = p.dirname(executablePath);
    final installerDir = p.dirname(installerPath);
    final logDirectory = p.dirname(logPath);
    final launch = launchProcess ?? _launchInstallerProcess;
    final exitApplication = exitApp ?? _exitCurrentApplication;

    await _ensureInstallerLogDirectory(logDirectory);
    await _recordInstallerStep(
      logPath,
      '进入安装：installerPath=$installerPath, appDir=$appDir, '
      'exe=$executablePath',
    );
    final installerArguments = _installerArguments(logDirectory);
    await _recordInstallerStep(
      logPath,
      '静默启动安装程序：$installerPath ${installerArguments.join(' ')}, '
      'workingDirectory=$installerDir',
    );

    onPhase('正在启动安装程序');
    final int processId;
    try {
      processId = await launch(
        installerPath,
        installerArguments,
        workingDirectory: installerDir,
      );
    } catch (error, stackTrace) {
      await _recordInstallerStep(
        logPath,
        '启动安装程序失败：$installerPath',
        error: error,
        stackTrace: stackTrace,
      );
      throw UpdateInstallException(
        '启动安装程序失败：$error。可手动运行：$installerPath',
      );
    }
    await _recordInstallerStep(
      logPath,
      '安装程序 Process.start 返回 pid=$processId',
    );
    if (processId <= 0) {
      await _recordInstallerStep(
        logPath,
        '启动安装程序失败：进程未创建，保留安装包：$installerPath',
        isError: true,
      );
      throw UpdateInstallException(
        '启动安装程序失败：安装程序进程未创建。可手动运行：$installerPath',
      );
    }

    await _recordInstallerStep(
      logPath,
      '安装程序已启动（pid=$processId），准备退出当前程序',
    );
    try {
      await exitApplication();
    } catch (error, stackTrace) {
      await _recordInstallerStep(
        logPath,
        '退出当前程序失败',
        error: error,
        stackTrace: stackTrace,
      );
      throw UpdateInstallException(
        '安装程序已启动，但无法退出当前程序，请手动关闭。可手动运行：$installerPath',
      );
    }
    return UpdateInstallOutcome.installerStarted;
  }

  /// 当前安装器的基础开关：关闭正在运行的应用，由安装器替换文件。
  static const List<String> _installerBaseArguments = ['/CLOSEAPPLICATIONS'];

  /// 静默覆盖安装的完整命令行参数。
  ///
  /// `/LOG=` 写入 [logDirectory] 下的 `installer_setup.log`；Dart 步骤日志
  /// `installer_update.log` 与它同目录但分属两个文件，安装器不会覆盖应用侧
  /// 记录。安装完成后仅在命令行带 `/AUTOSTART` 时启动新版，CI 的静默安装
  /// 不会拉起应用。
  static List<String> _installerArguments(String logDirectory) {
    final installerLogPath = p.join(logDirectory, _installerSetupLogFileName);
    return <String>[
      '/VERYSILENT',
      '/SUPPRESSMSGBOXES',
      '/NORESTART',
      '/SP-',
      ..._installerBaseArguments,
      '/AUTOSTART',
      '/LOG=$installerLogPath',
    ];
  }

  /// 以分离进程直接运行安装程序，返回其 pid。
  ///
  /// [arguments] 由调用方生成完整静默更新参数，这里原样传入。
  static Future<int> _launchInstallerProcess(
    String executable,
    List<String> arguments, {
    required String workingDirectory,
  }) async {
    final process = await Process.start(
      executable,
      arguments,
      workingDirectory: workingDirectory,
      mode: ProcessStartMode.detached,
    );
    return process.pid;
  }

  static Future<void> _exitCurrentApplication() =>
      WindowLifecycleService.instance.exitApp();

  /// 确保步骤日志与 Inno 安装日志所在目录存在；失败只记录警告，
  /// 后续写入各自兜底，不阻断安装启动。
  static Future<void> _ensureInstallerLogDirectory(String path) async {
    try {
      await Directory(path).create(recursive: true);
    } catch (error, stackTrace) {
      log.update.warn(
        'legacy',
        '[UpdateInstaller] 创建安装日志目录失败：$error',
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  /// 同时写入应用日志与安装日志；安装日志失败不阻断安装流程。
  static Future<void> _recordInstallerStep(
    String logPath,
    String message, {
    Object? error,
    StackTrace? stackTrace,
    bool isError = false,
  }) async {
    if (error != null || isError) {
      log.update.error(
        'legacy',
        '[UpdateInstaller] $message',
        error: error,
        stackTrace: stackTrace,
      );
    } else {
      log.update.info('legacy', '[UpdateInstaller] $message');
    }

    final failed = error != null || isError;
    final marker = failed ? ' [ERROR]' : '';
    final buffer = StringBuffer(
      '[${formatLogTime(DateTime.now())}] [Dart]$marker $message',
    );
    if (error != null) buffer.write('\n  error: $error');
    final lines = stackTrace?.toString().split('\n');
    if (lines != null) {
      for (final line in lines) {
        if (line.trim().isEmpty) continue;
        buffer.write('\n  $line');
      }
    }
    try {
      await File(logPath).writeAsString(
        '$buffer\n',
        mode: FileMode.append,
        flush: true,
      );
    } catch (writeError, writeStackTrace) {
      log.update.warn(
        'legacy',
        '[UpdateInstaller] 写入安装日志失败：$writeError',
        error: writeError,
        stackTrace: writeStackTrace,
      );
    }
  }

  static Future<UpdateInstallOutcome> _startPortableUpdate({
    required String archivePath,
    required UpdatePhaseCallback onPhase,
  }) async {
    final executablePath = Platform.resolvedExecutable;
    if (!Platform.isWindows ||
        p.basename(executablePath).toLowerCase() != 'pure_music.exe') {
      throw UpdateInstallException('当前运行环境不支持便携版应用内更新');
    }

    final previousAppDir = p.dirname(executablePath);
    final newAppDir = await _createPortableUpdateDirectory(previousAppDir);
    var helperStarted = false;
    String? helperPath;
    try {
      onPhase('正在解压更新');
      await extractFileToDisk(archivePath, newAppDir.path);
      onPhase('正在校验');
      await verifyExtractedPortablePackage(newAppDir.path);

      final newExecutable = File(p.join(newAppDir.path, 'pure_music.exe'));
      final migrationScript = File(
        p.join(
          newAppDir.path,
          _portableSupportDirectory,
          'upgrade_from_previous.ps1',
        ),
      );
      final applyScript = File(
        p.join(
          newAppDir.path,
          _portableSupportDirectory,
          'apply_portable_update.ps1',
        ),
      );
      if (!await newExecutable.exists() ||
          !await migrationScript.exists() ||
          !await applyScript.exists()) {
        throw UpdateInstallException('便携版更新包不完整');
      }

      final updateDirectory = await _updateSupportDirectory();
      helperPath = p.join(
        updateDirectory.path,
        'pure_music_apply_update_${DateTime.now().microsecondsSinceEpoch}.ps1',
      );
      await applyScript.copy(helperPath);

      onPhase('正在切换版本');
      final process = await Process.start(
        'powershell.exe',
        [
          '-NoProfile',
          '-NonInteractive',
          '-ExecutionPolicy',
          'Bypass',
          '-File',
          helperPath,
          '-PreviousPath',
          previousAppDir,
          '-NewPath',
          newAppDir.path,
          '-ProcessId',
          '$pid',
        ],
        workingDirectory: updateDirectory.path,
        mode: ProcessStartMode.detached,
      );
      if (process.pid <= 0) {
        throw UpdateInstallException('启动便携版更新程序失败');
      }
      helperStarted = true;
      await _discardDownloadedUpdate(archivePath);
      await WindowLifecycleService.instance.exitApp();
      return UpdateInstallOutcome.portableStarted;
    } catch (error, stackTrace) {
      if (!helperStarted) {
        await _deleteDirectoryQuietly(newAppDir.path);
        if (helperPath != null) await _deleteQuietly(helperPath);
      }
      if (error is UpdateInstallException) {
        log.update.warn(
          'legacy',
          '便携版更新准备失败：${error.message}',
          error: error,
          stackTrace: stackTrace,
        );
        rethrow;
      }
      log.update.warn(
        'legacy',
        '便携版更新准备失败',
        error: error,
        stackTrace: stackTrace,
      );
      throw UpdateInstallException('准备便携版更新失败');
    }
  }

  /// 更新助手脚本所在目录：`<数据根>\updates`，与更新包下载目录一致。
  static Future<Directory> _updateSupportDirectory() async {
    final root = await getAppDataDir();
    return Directory(
      p.join(root.path, updateDownloadDirectoryName),
    ).create(recursive: true);
  }

  static Future<Directory> _createPortableUpdateDirectory(
    String previousAppDir,
  ) async {
    final parent = Directory(p.dirname(previousAppDir));
    await parent.create(recursive: true);
    for (var attempt = 0; attempt < 5; attempt++) {
      final candidate = Directory(
        p.join(
          parent.path,
          '.pure_music_update_${DateTime.now().microsecondsSinceEpoch}_$attempt',
        ),
      );
      if (await candidate.exists()) continue;
      await candidate.create(recursive: true);
      return candidate;
    }
    throw UpdateInstallException('无法创建便携版更新目录');
  }

  static Future<String> _resolveExpectedSha256({
    required UpdateInfo info,
    required UpdateChannel channel,
    required bool portableBuild,
    required CancelToken cancelToken,
    required Dio dio,
  }) async {
    ensureUpdateHasChecksum(
      info: info,
      channel: channel,
      portableBuild: portableBuild,
    );

    final direct = info.sha256(portableBuild: portableBuild)?.trim();
    if (direct != null && direct.isNotEmpty) {
      if (!_isSha256(direct)) {
        throw UpdateInstallException('更新校验值无效');
      }
      return direct.toLowerCase();
    }

    final checksumUrl = info.checksumUrl(
      channel: channel,
      portableBuild: portableBuild,
    );
    if (checksumUrl == null || checksumUrl.isEmpty) {
      throw UpdateInstallException('缺少更新校验信息，已停止安装');
    }
    if (!isAllowedUpdateDownloadUrl(checksumUrl, channel)) {
      throw UpdateInstallException('校验地址不可信');
    }

    try {
      final response = await dio.get<String>(
        checksumUrl,
        cancelToken: cancelToken,
        options: Options(
          connectTimeout: const Duration(seconds: 15),
          receiveTimeout: const Duration(seconds: 15),
          responseType: ResponseType.plain,
        ),
      );
      final match = RegExp(
        r'\b([0-9a-fA-F]{64})\b',
      ).firstMatch(response.data ?? '');
      final hash = match?.group(1);
      if (hash == null) {
        throw UpdateInstallException('更新校验值无效');
      }
      return hash.toLowerCase();
    } on DioException catch (error) {
      if (error.response?.statusCode == 404) {
        throw UpdateInstallException('无法获取更新校验值');
      }
      rethrow;
    } on UpdateInstallException {
      rethrow;
    } catch (_) {
      throw UpdateInstallException('获取更新校验值失败');
    }
  }

  /// 校验值的获取与下载线路无关；网络与读取异常统一转为可展示的安装错误。
  static Future<String> _resolveExpectedSha256ForDownload({
    required UpdateInfo info,
    required bool portableBuild,
    required CancelToken cancelToken,
    required Dio dio,
  }) async {
    try {
      final sha = await _resolveExpectedSha256(
        info: info,
        channel: UpdateChannel.github,
        portableBuild: portableBuild,
        cancelToken: cancelToken,
        dio: dio,
      );
      return sha;
    } on UpdateInstallException {
      rethrow;
    } on DioException catch (error) {
      log.update.warn(
        'legacy',
        '[UpdateInstaller] 获取更新校验值失败：${error.type.name}',
        fields: {'status': error.response?.statusCode ?? 0},
        error: error,
      );
      throw UpdateInstallException('获取更新校验值失败');
    } catch (error) {
      log.update.warn(
        'legacy',
        '[UpdateInstaller] 读取更新校验值异常：${error.runtimeType}',
        error: error,
      );
      throw UpdateInstallException('获取更新校验值失败');
    }
  }

  static bool _isSha256(String value) =>
      RegExp(r'^[0-9a-fA-F]{64}$').hasMatch(value);

  static Future<bool> _verifySha256(String path, String expected) async {
    final file = File(path);
    if (!await file.exists()) return false;
    final digest = await sha256.bind(file.openRead()).first;
    final actual = digest.toString().toLowerCase();
    final target = expected.trim().toLowerCase();
    log.update.info('legacy', '[UpdateInstaller] sha256 match=${actual == target}');
    return actual == target;
  }

  static Future<String> _prepareResumeSave({
    required String tagName,
    required String url,
    required String sha256,
    required int? expectedSize,
  }) async {
    final dir = Directory(
      p.join((await getAppDataDir()).path, updateDownloadDirectoryName),
    );
    await dir.create(recursive: true);
    final fileName = _fileNameFromUrl(url);
    final savePath = updatePayloadPath(dir, fileName);
    if (savePath == null) throw UpdateInstallException('下载路径非法');

    final stateFile = File(p.join(dir.path, updateDownloadStateFileName));
    final existing = await _readUpdateDownloadRecord(stateFile);
    final record = UpdateDownloadRecord(
      tagName: tagName,
      portable: portableBuild,
      url: url,
      fileName: fileName,
      sha256: sha256.toLowerCase(),
      expectedSize: expectedSize,
    );
    final file = File(savePath);
    final reusable =
        existing != null &&
        existing.matches(
          tagName: tagName,
          portable: portableBuild,
          url: url,
          fileName: fileName,
          sha256: sha256,
          expectedSize: expectedSize,
        );
    if (!reusable) {
      if (existing != null) {
        final oldPath = updatePayloadPath(dir, existing.fileName);
        if (oldPath != null) await _deleteQuietly(oldPath);
      }
      if (await file.exists()) await _deleteQuietly(savePath);
    } else if (await file.exists()) {
      final length = await file.length();
      if (expectedSize != null && length > expectedSize) {
        await _deleteQuietly(savePath);
      }
    }
    await writeTextFileAtomically(stateFile.path, jsonEncode(record.toJson()));
    return savePath;
  }

  static Future<void> _downloadResumable({
    required String url,
    required String savePath,
    required int? expectedSize,
    required CancelToken cancelToken,
    required UpdateProgressCallback onProgress,
    required Dio dio,
  }) async {
    final file = File(savePath);
    var startAt = await file.exists() ? await file.length() : 0;
    if (expectedSize != null && startAt > expectedSize) {
      await _deleteQuietly(savePath);
      startAt = 0;
    }
    if (expectedSize != null && startAt == expectedSize && startAt > 0) {
      onProgress(startAt, expectedSize);
      return;
    }
    if (startAt > 0) {
      log.update.info('legacy', '[UpdateInstaller] resume bytes=$startAt');
      onProgress(startAt, expectedSize ?? 0);
    }

    var useRange = startAt > 0;
    for (var attempt = 0; attempt < 2; attempt++) {
      final restart = await _transferUpdate(
        url: url,
        savePath: savePath,
        existingBytes: useRange ? startAt : 0,
        expectedSize: expectedSize,
        useRange: useRange,
        cancelToken: cancelToken,
        onProgress: onProgress,
        dio: dio,
      );
      if (!restart) return;
      await _deleteQuietly(savePath);
      startAt = 0;
      useRange = false;
    }
    throw UpdateInstallException('下载失败');
  }

  /// 按「下载代理」设置选择客户端：未配置时复用共享 [AppHttp.instance.dio]，
  /// 配置了则构造带系统代理的专用实例，由调用方负责关闭。
  static Dio _buildDio(String? proxy) {
    if (proxy == null) {
      return AppHttp.instance.dio;
    }
    final dio = Dio();
    dio.httpClientAdapter = IOHttpClientAdapter(
      createHttpClient: () {
        final client = HttpClient();
        client.findProxy = (uri) => 'PROXY $proxy';
        return client;
      },
    );
    return dio;
  }

  static void _closeDioQuietly(Dio dio) {
    try {
      dio.close(force: false);
    } catch (error, trace) {
      log.update.warn(
        'legacy',
        '[UpdateInstaller] 关闭下载客户端失败',
        error: error,
        stackTrace: trace,
      );
    }
  }

  static Future<bool> _transferUpdate({
    required String url,
    required String savePath,
    required int existingBytes,
    required int? expectedSize,
    required bool useRange,
    required CancelToken cancelToken,
    required UpdateProgressCallback onProgress,
    required Dio dio,
  }) async {
    final response = await dio.get<ResponseBody>(
      url,
      cancelToken: cancelToken,
      options: Options(
        responseType: ResponseType.stream,
        followRedirects: true,
        maxRedirects: 5,
        connectTimeout: const Duration(seconds: 15),
        receiveTimeout: const Duration(minutes: 5),
        headers: {
          'User-Agent': 'Pure-Music-Updater',
          if (useRange && existingBytes > 0) 'Range': 'bytes=$existingBytes-',
        },
        validateStatus: (code) =>
            code == HttpStatus.ok ||
            code == HttpStatus.partialContent ||
            code == HttpStatus.requestedRangeNotSatisfiable,
      ),
    );
    final stream = response.data?.stream;
    final status = response.statusCode ?? 0;
    final range = parseContentRange(
      response.headers.value(HttpHeaders.contentRangeHeader),
    );
    final action = decideUpdateResumeAction(
      statusCode: status,
      existingBytes: existingBytes,
      contentRangeStart: range?.start,
      expectedSize: expectedSize,
    );
    if (action == UpdateResumeAction.alreadyComplete) {
      if (stream != null) await stream.drain<void>();
      onProgress(existingBytes, expectedSize ?? existingBytes);
      return false;
    }
    if (action == UpdateResumeAction.restart) {
      if (stream != null) await stream.drain<void>();
      return true;
    }
    final contentType =
        response.headers.value(Headers.contentTypeHeader)?.toLowerCase() ?? '';
    if (contentType.startsWith('text/')) {
      if (stream != null) await stream.drain<void>();
      throw UpdateInstallException('下载失败');
    }

    final contentLength = int.tryParse(
      response.headers.value(Headers.contentLengthHeader) ?? '',
    );
    final total = updateDownloadTotal(
      action: action,
      existingBytes: action == UpdateResumeAction.append ? existingBytes : 0,
      contentRangeTotal: range?.total,
      contentLength: contentLength,
      expectedSize: expectedSize,
    );
    if (stream == null) throw UpdateInstallException('下载失败');
    final base = action == UpdateResumeAction.append ? existingBytes : 0;
    var received = base;
    final handle = await File(savePath).open(
      mode: action == UpdateResumeAction.append
          ? FileMode.append
          : FileMode.write,
    );
    try {
      await for (final chunk in stream) {
        await handle.writeFrom(chunk);
        received += chunk.length.toInt();
        onProgress(received, total);
      }
    } finally {
      await handle.close();
    }
    return false;
  }

  static Future<void> _discardDownloadedUpdate(String savePath) async {
    await _deleteQuietly(savePath);
    try {
      if (await File(savePath).exists()) return;
    } on FileSystemException {
      // 无法确认删除结果时保留下载记录，避免下次续传错位。
      return;
    }
    await _deleteQuietly(
      p.join(p.dirname(savePath), updateDownloadStateFileName),
    );
  }

  static String _fileNameFromUrl(String url) {
    final uri = Uri.tryParse(url);
    final segment = uri?.pathSegments.isNotEmpty == true
        ? uri!.pathSegments.last
        : '';
    final name = p.basename(segment);
    if (name.isEmpty || name == '.' || name == '..') {
      return 'pure_music_update.bin';
    }
    return name;
  }

  static Future<void> _deleteQuietly(String path) async {
    try {
      final file = File(path);
      if (await file.exists()) await file.delete();
    } catch (_) {}
  }

  static Future<void> _deleteDirectoryQuietly(String path) async {
    try {
      final directory = Directory(path);
      if (await directory.exists()) {
        await directory.delete(recursive: true);
      }
    } catch (_) {}
  }
}
