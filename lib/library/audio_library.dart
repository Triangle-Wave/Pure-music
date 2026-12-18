import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:convert';
import 'dart:isolate';
import 'dart:typed_data';
import 'package:path/path.dart' as p;
import 'package:pure_music/core/enums.dart';
import 'package:pure_music/core/list_action_state.dart';
import 'package:pure_music/core/settings.dart';
import 'package:pure_music/core/preference.dart';
import 'package:pure_music/core/cache.dart';
import 'package:pure_music/core/workload_policy.dart';
import 'package:pure_music/core/page_sort.dart';
import 'package:pure_music/native/rust/api/library_db.dart' as library_db;
import 'package:pure_music/native/rust/api/tag_reader.dart';
import 'package:pure_music/library/album_artwork.dart';
import 'package:pure_music/library/audio_sort.dart';
import 'package:pure_music/library/cue_segment_path.dart';
import 'package:pure_music/library/track_override.dart';
import 'package:pure_music/library/library_page_order_cache.dart';
import 'package:pure_music/core/utils.dart';
import 'package:pure_music/core/search_action_state.dart';
import 'package:pure_music/play_service/play_service.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';
import 'package:pure_music/library/library_page_snapshot_coordinator.dart';

String _audioPathLookupKey(String value) {
  var normalized = value.trim().replaceAll('\\', '/');
  while (normalized.endsWith('/') && normalized.length > 1) {
    normalized = normalized.substring(0, normalized.length - 1);
  }
  return normalized.toLowerCase();
}

Set<String> _folderPathKeySet(Iterable<String> paths) {
  final result = <String>{};
  for (final path in paths) {
    final key = pendingFolderKey(path);
    if (key.isNotEmpty) result.add(key);
  }
  return result;
}

String _folderCoverLookupKey(String directory, String? sourcePath) {
  final directoryKey = _audioPathLookupKey(directory);
  if (sourcePath == null || sourcePath.isEmpty) {
    return '$directoryKey\u0001';
  }
  final baseName = p.basenameWithoutExtension(sourcePath).toLowerCase();
  if (baseName.isEmpty) return '$directoryKey\u0001';
  return '$directoryKey\u0000$baseName';
}

/// 同目录封面候选文件名，按优先级从高到低排列。
/// 匹配目录项时统一转小写，覆盖 Windows 路径大小写不一致的情况。
const List<String> folderCoverFileNames = <String>[
  'cover.jpg',
  'cover.jpeg',
  'cover.png',
  'cover.webp',
  'cover.bmp',
  'folder.jpg',
  'folder.jpeg',
  'folder.png',
  'folder.webp',
  'folder.bmp',
  'front.jpg',
  'front.jpeg',
  'front.png',
  'front.webp',
  'front.bmp',
];

/// 封面图片扩展名，按同名图片候选的匹配顺序排列。
const List<String> folderCoverImageExtensions = <String>[
  'jpg',
  'jpeg',
  'png',
  'webp',
  'bmp',
];

/// 存放扫描图的常见子目录名，匹配时大小写不敏感。
const List<String> folderCoverSubdirectoryNames = <String>['jacket', 'scans'];

/// 已解析的目录封面：图片路径与修改时间（秒）。
typedef FolderCoverFile = ({String path, int modified});

/// 多图候选基名（不含扩展名），按角色分组。
const List<String> folderArtworkFrontBaseNames = <String>[
  'cover',
  'folder',
  'front',
];
const List<String> folderArtworkBackBaseNames = <String>[
  'back',
  'backcover',
  'rear',
];
const List<String> folderArtworkDiscBaseNames = <String>[
  'disc',
  'cd',
  'media',
  'tray',
];
const List<String> folderArtworkBookletBaseNames = <String>[
  'booklet',
  'inlay',
  'leaflet',
  'page',
  'scan',
  'inside',
];

/// 全部多图候选文件名，按封面、封底、碟片、内页顺序展开扩展名。
final List<String> folderArtworkFileNames = List<String>.unmodifiable(
  <String>[
    for (final base in <String>[
      ...folderArtworkFrontBaseNames,
      ...folderArtworkBackBaseNames,
      ...folderArtworkDiscBaseNames,
      ...folderArtworkBookletBaseNames,
    ])
      for (final extension in folderCoverImageExtensions) '$base.$extension',
  ],
);

/// 候选名在排序中的位置；不在通用候选名中的文件排在后面。
final Map<String, int> folderArtworkFileNameRanks =
    Map<String, int>.unmodifiable(<String, int>{
      for (var index = 0; index < folderArtworkFileNames.length; index++)
        folderArtworkFileNames[index]: index,
    });

/// 按文件名启发式判断图片角色：封底、碟片、内页、封面，其余归为其他。
///
/// 比较时忽略扩展名、大小写与结尾的序号，`backcover01.jpg`、
/// `CD 2.png`、`scan-03.webp` 都能识别。
AlbumArtworkRole albumArtworkRoleForFile(String filePath) {
  final name = p.basenameWithoutExtension(filePath).toLowerCase().trim();
  if (name.isEmpty) return AlbumArtworkRole.other;
  final stem = name.replaceAll(RegExp(r'[\s_\-.]*\d+$'), '');
  if (_matchesArtworkBaseName(stem, folderArtworkBackBaseNames)) {
    return AlbumArtworkRole.back;
  }
  if (_matchesArtworkBaseName(stem, folderArtworkDiscBaseNames)) {
    return AlbumArtworkRole.disc;
  }
  if (_matchesArtworkBaseName(stem, folderArtworkBookletBaseNames)) {
    return AlbumArtworkRole.booklet;
  }
  if (_matchesArtworkBaseName(stem, folderArtworkFrontBaseNames)) {
    return AlbumArtworkRole.front;
  }
  return AlbumArtworkRole.other;
}

bool _matchesArtworkBaseName(String stem, List<String> baseNames) {
  for (final baseName in baseNames) {
    if (stem == baseName || stem.startsWith(baseName)) return true;
  }
  return false;
}

bool _isFolderCoverImageName(String lowerName) {
  final extension = p.extension(lowerName);
  if (extension.length < 2) return false;
  return folderCoverImageExtensions.contains(extension.substring(1));
}

bool _isCommonCoverName(String path) {
  return folderCoverFileNames.contains(p.basename(path).toLowerCase());
}

/// 把目录项排成封面候选顺序：通用名、与音源文件同名的图片、扫描子目录。
List<File> _rankFolderCoverCandidates({
  required Map<String, File> files,
  required Map<String, Map<String, File>> subdirectoryFiles,
  String? sourcePath,
}) {
  final candidates = <File>[];
  final seen = <String>{};

  void add(File file) {
    if (seen.add(file.path.toLowerCase())) candidates.add(file);
  }

  for (final name in folderCoverFileNames) {
    final file = files[name];
    if (file != null) add(file);
  }

  final sourceName = sourcePath == null
      ? null
      : p.basenameWithoutExtension(sourcePath).toLowerCase();
  if (sourceName != null && sourceName.isNotEmpty) {
    for (final extension in folderCoverImageExtensions) {
      final file = files['$sourceName.$extension'];
      if (file != null) add(file);
    }
  }

  for (final directoryName in folderCoverSubdirectoryNames) {
    final subdirectory = subdirectoryFiles[directoryName];
    if (subdirectory == null) continue;
    for (final name in folderCoverFileNames) {
      final file = subdirectory[name];
      if (file != null) add(file);
    }
    final rest = subdirectory.keys
        .where((name) => !folderCoverFileNames.contains(name))
        .toList()
      ..sort();
    for (final name in rest) {
      final file = subdirectory[name];
      if (file != null) add(file);
    }
  }

  return candidates;
}

/// 一次目录枚举的结果：根目录文件与扫描子目录内的图片。
///
/// 同一目录下所有曲目共用同一份清单，只按各自的音源文件名挑选候选，
/// 避免每首歌都重复枚举根目录与 Jacket/Scans。
class _FolderCoverDirectory {
  const _FolderCoverDirectory({
    required this.files,
    required this.subdirectoryFiles,
  });

  static const _FolderCoverDirectory empty = _FolderCoverDirectory(
    files: <String, File>{},
    subdirectoryFiles: <String, Map<String, File>>{},
  );

  final Map<String, File> files;
  final Map<String, Map<String, File>> subdirectoryFiles;
}

/// 目录多图候选的缓存条目：文件清单、目录修改时间与解析时刻。
class _FolderArtworkEntry {
  const _FolderArtworkEntry({
    required this.files,
    required this.directoryStamp,
    required this.resolvedAt,
  });

  final List<FolderCoverFile> files;
  final int directoryStamp;
  final DateTime resolvedAt;
}

/// 枚举目录项；失败时记录日志并返回空清单，由调用方降级为无目录封面。
Future<_FolderCoverDirectory> _scanFolderCoverDirectory(
  String directory,
) async {
  try {
    final root = Directory(directory);
    final files = <String, File>{};
    final subdirectories = <String, Directory>{};
    await for (final entity in root.list(followLinks: false)) {
      final name = p.basename(entity.path).toLowerCase();
      if (entity is File) {
        files.putIfAbsent(name, () => entity);
      } else if (entity is Directory) {
        subdirectories.putIfAbsent(name, () => entity);
      }
    }
    final subdirectoryFiles = <String, Map<String, File>>{};
    for (final directoryName in folderCoverSubdirectoryNames) {
      final subdirectory = subdirectories[directoryName];
      if (subdirectory == null) continue;
      final matches = <String, File>{};
      try {
        await for (final entity in subdirectory.list(followLinks: false)) {
          if (entity is! File) continue;
          final name = p.basename(entity.path).toLowerCase();
          if (!_isFolderCoverImageName(name)) continue;
          matches.putIfAbsent(name, () => entity);
        }
      } catch (error, trace) {
        log.app.debug(
          'legacy',
          '[cover] failed to scan cover directory ${subdirectory.path}: $error',
          stackTrace: trace,
        );
        continue;
      }
      subdirectoryFiles[directoryName] = matches;
    }
    return _FolderCoverDirectory(
      files: files,
      subdirectoryFiles: subdirectoryFiles,
    );
  } catch (error, trace) {
    log.app.debug(
      'legacy',
      '[cover] failed to scan folder cover in $directory: $error',
      stackTrace: trace,
    );
    return _FolderCoverDirectory.empty;
  }
}

/// 按优先级逐个校验候选文件，返回全部可读取的封面来源。
///
/// 逐个尝试而不是只取第一个，调用方可以在前一个文件读取或解码失败时
/// 继续使用后面的候选。
Future<List<FolderCoverFile>> _statFolderCoverCandidates(
  _FolderCoverDirectory listing, {
  String? sourcePath,
}) async {
  final result = <FolderCoverFile>[];
  final candidates = _rankFolderCoverCandidates(
    files: listing.files,
    subdirectoryFiles: listing.subdirectoryFiles,
    sourcePath: sourcePath,
  );
  for (final file in candidates) {
    try {
      final stat = await file.stat();
      if (stat.type == FileSystemEntityType.notFound) continue;
      result.add((
        path: file.path,
        modified: stat.modified.millisecondsSinceEpoch ~/ 1000,
      ));
    } catch (error, trace) {
      log.app.debug(
        'legacy',
        '[cover] failed to stat folder cover ${file.path}: $error',
        stackTrace: trace,
      );
    }
  }
  return result;
}

/// 多图候选排序：先按角色，再按通用候选名，最后按文件名。
int _compareFolderArtworkFiles(File a, File b) {
  final roleA = albumArtworkRoleForFile(a.path);
  final roleB = albumArtworkRoleForFile(b.path);
  final byRole = roleA.order.compareTo(roleB.order);
  if (byRole != 0) return byRole;

  final nameA = p.basename(a.path).toLowerCase();
  final nameB = p.basename(b.path).toLowerCase();
  final rankA = folderArtworkFileNameRanks[nameA];
  final rankB = folderArtworkFileNameRanks[nameB];
  if (rankA != null || rankB != null) {
    if (rankA == null) return 1;
    if (rankB == null) return -1;
    final byRank = rankA.compareTo(rankB);
    if (byRank != 0) return byRank;
  }
  return nameA.compareTo(nameB);
}

/// 同步解析目录封面，供不能 await 的缓存路径使用。
FolderCoverFile? findFolderCoverFileSync(
  String directory, {
  String? sourcePath,
}) {
  try {
    final root = Directory(directory);
    final files = <String, File>{};
    final subdirectories = <String, Directory>{};
    for (final entity in root.listSync(followLinks: false)) {
      final name = p.basename(entity.path).toLowerCase();
      if (entity is File) {
        files.putIfAbsent(name, () => entity);
      } else if (entity is Directory) {
        subdirectories.putIfAbsent(name, () => entity);
      }
    }
    final subdirectoryFiles = <String, Map<String, File>>{};
    for (final directoryName in folderCoverSubdirectoryNames) {
      final subdirectory = subdirectories[directoryName];
      if (subdirectory == null) continue;
      final matches = <String, File>{};
      try {
        for (final entity in subdirectory.listSync(followLinks: false)) {
          if (entity is! File) continue;
          final name = p.basename(entity.path).toLowerCase();
          if (!_isFolderCoverImageName(name)) continue;
          matches.putIfAbsent(name, () => entity);
        }
      } catch (error, trace) {
        log.app.debug(
          'legacy',
          '[cover] failed to scan cover directory ${subdirectory.path}: $error',
          stackTrace: trace,
        );
        continue;
      }
      subdirectoryFiles[directoryName] = matches;
    }
    final candidates = _rankFolderCoverCandidates(
      files: files,
      subdirectoryFiles: subdirectoryFiles,
      sourcePath: sourcePath,
    );
    for (final file in candidates) {
      try {
        final stat = file.statSync();
        if (stat.type == FileSystemEntityType.notFound) continue;
        return (
          path: file.path,
          modified: stat.modified.millisecondsSinceEpoch ~/ 1000,
        );
      } catch (error, trace) {
        log.app.debug(
          'legacy',
          '[cover] failed to stat folder cover ${file.path}: $error',
          stackTrace: trace,
        );
      }
    }
  } catch (error, trace) {
    log.app.debug(
      'legacy',
      '[cover] failed to scan folder cover in $directory: $error',
      stackTrace: trace,
    );
  }
  return null;
}

/// 解析目录封面：通用名优先，其次是音源同名图片，最后是扫描子目录。
Future<FolderCoverFile?> findFolderCoverFile(
  String directory, {
  String? sourcePath,
}) async {
  final listing = await _scanFolderCoverDirectory(directory);
  final candidates = await _statFolderCoverCandidates(
    listing,
    sourcePath: sourcePath,
  );
  return candidates.firstOrNull;
}

int? _optionalInt(Object? value) {
  if (value is int) return value;
  if (value is num) return value.isFinite ? value.toInt() : null;
  return int.tryParse(value?.toString().trim() ?? '');
}

typedef _AudioSlotMerge = ({
  List<Audio>? mergedAudios,
  bool collectionsChanged,
  bool pageOrderChanged,
  bool canReuseExistingAudios,
});

class _AudioLoadPool {
  _AudioLoadPool();

  static const int _maxTexts = 65536;
  static const int _maxArtistLists = 32768;
  final Map<String, String> _texts = <String, String>{};
  final Map<String, List<String>> _artistLists = <String, List<String>>{};

  int get textCount => _texts.length;
  int get artistListCount => _artistLists.length;

  String text(String value) {
    if (value.isEmpty) return '';
    final existing = _texts[value];
    if (existing != null) return existing;
    if (_texts.length >= _maxTexts) return value;
    _texts[value] = value;
    return value;
  }

  String? optionalText(String? value) => value == null ? null : text(value);

  List<String> artistList(String value) {
    if (value.isEmpty) return const <String>[];
    final canonicalValue = text(value);
    final existing = _artistLists[canonicalValue];
    if (existing != null) return existing;
    final parts = Audio._splitArtistNames(canonicalValue);
    for (var index = 0; index < parts.length; index++) {
      parts[index] = text(parts[index]);
    }
    if (_artistLists.length >= _maxArtistLists) return parts;
    final result = List<String>.unmodifiable(parts);
    _artistLists[canonicalValue] = result;
    return result;
  }

  void release() {
    _artistLists.clear();
    _texts.clear();
  }
}

Audio _audioFromIndex(library_db.IndexAudio audio, _AudioLoadPool pool) =>
    Audio._fromLoaded(
      audio.title,
      audio.artist,
      audio.album,
      audio.albumArtist,
      audio.track,
      audio.duration.toInt(),
      audio.bitrate,
      audio.sampleRate,
      audio.path,
      audio.modified.toInt(),
      audio.created.toInt(),
      audio.by,
      pool,
      disc: audio.disc,
      playCount: audio.playCount,
      bitDepth: audio.bitDepth,
    );

Audio _audioFromMap(Map<String, dynamic> map, _AudioLoadPool pool) =>
    Audio._fromLoaded(
      map['title'] ?? '',
      map['artist'] ?? '',
      map['album'] ?? '',
      map['album_artist'],
      map['track'] ?? 0,
      map['duration'] ?? 0,
      map['bitrate'],
      map['sample_rate'],
      map['path'] ?? '',
      map['modified'] ?? 0,
      map['created'] ?? 0,
      map['by'],
      pool,
      disc: _optionalInt(map['disc']),
      playCount: map['play_count'] ?? 0,
      bitDepth: _optionalInt(map['bit_depth']),
    );

String _rssMegabytes(int bytes) => (bytes / (1024 * 1024)).toStringAsFixed(1);

Uint32List _sortLibraryPageIndexes({
  required int length,
  required bool descending,
  List<String>? naturalValues,
  List<int>? integerValues,
  List<String>? integerTieBreaks,
  bool reuseEqualKeys = false,
}) {
  final indexes = List<int>.generate(length, (index) => index);
  if (naturalValues != null) {
    sortNaturallyBy(
      indexes,
      (index) => naturalValues[index],
      descending: descending,
      reuseEqualKeys: reuseEqualKeys,
    );
    return Uint32List.fromList(indexes);
  }
  sortByIntegerThenNatural(
    indexes,
    valueOf: (index) => integerValues![index],
    tieBreakOf: (index) => integerTieBreaks?[index] ?? '',
    descending: descending,
  );
  return Uint32List.fromList(indexes);
}

typedef _SecondaryPrepareInputs = ({
  bool prepareArtists,
  bool prepareAlbums,
  List<Artist> artists,
  List<Album> albums,
  int artistSortMethod,
  int albumSortMethod,
  SortOrder artistSortOrder,
  SortOrder albumSortOrder,
  bool artistDescending,
  bool albumDescending,
  List<String>? artistNaturalValues,
  List<int>? artistIntegerValues,
  List<String>? artistIntegerTieBreaks,
  List<String>? albumNaturalValues,
  List<int>? albumIntegerValues,
  List<String>? albumIntegerTieBreaks,
});

typedef _SecondaryPageSortRequest = ({
  SendPort sendPort,
  int artistCount,
  List<String>? artistNaturalValues,
  List<int>? artistIntegerValues,
  List<String>? artistIntegerTieBreaks,
  bool artistDescending,
  int albumCount,
  List<String>? albumNaturalValues,
  List<int>? albumIntegerValues,
  List<String>? albumIntegerTieBreaks,
  bool albumDescending,
});

TransferableTypedData _transferPageOrder(Uint32List order) {
  return TransferableTypedData.fromList([
    order.buffer.asUint8List(order.offsetInBytes, order.lengthInBytes),
  ]);
}

Uint32List _materializeTransferredPageOrder(TransferableTypedData data) {
  final bytes = data.materialize().asUint8List();
  return bytes.buffer.asUint32List(
    bytes.offsetInBytes,
    bytes.lengthInBytes ~/ Uint32List.bytesPerElement,
  );
}

void _sortSecondaryPageIndexes(_SecondaryPageSortRequest request) {
  try {
    final artistOrder = _sortLibraryPageIndexes(
      length: request.artistCount,
      naturalValues: request.artistNaturalValues,
      integerValues: request.artistIntegerValues,
      integerTieBreaks: request.artistIntegerTieBreaks,
      descending: request.artistDescending,
    );
    request.sendPort.send(<Object?>[0, _transferPageOrder(artistOrder)]);
    final albumOrder = _sortLibraryPageIndexes(
      length: request.albumCount,
      naturalValues: request.albumNaturalValues,
      integerValues: request.albumIntegerValues,
      integerTieBreaks: request.albumIntegerTieBreaks,
      descending: request.albumDescending,
    );
    request.sendPort.send(<Object?>[1, _transferPageOrder(albumOrder)]);
    request.sendPort.send(const <Object?>[2]);
  } catch (error, trace) {
    request.sendPort.send(<Object?>[3, error.toString(), trace.toString()]);
  }
}

Future<List<T>> _materializeSortedItems<T>(
  List<T> source,
  List<int> indexes,
) async {
  if (indexes.isEmpty) return <T>[];
  final stopwatch = Stopwatch()..start();
  try {
    final result = List<T>.filled(
      indexes.length,
      source[indexes.first],
      growable: false,
    );
    for (var index = 1; index < indexes.length; index++) {
      result[index] = source[indexes[index]];
      if ((index + 1) % AudioLibrary._pageSnapshotMaterializeBatchSize == 0) {
        await Future<void>.delayed(Duration.zero);
      }
    }
    return result;
  } finally {
    stopwatch.stop();
    pageSortPhaseObserver?.call('LibraryMaterialize', stopwatch.elapsed);
  }
}

class _CollectionBuildState {
  _CollectionBuildState(this.generation);

  final int generation;
  final Set<Album> albumsUsingAlbumArtists = <Album>{};
}

class PreparedLibraryPage<T> {
  const PreparedLibraryPage({
    required this.items,
    required this.sortMethod,
    required this.sortOrder,
  });

  final List<T> items;
  final int sortMethod;
  final SortOrder sortOrder;
}

class _LibraryInstallMetrics {
  const _LibraryInstallMetrics({
    required this.collectionsMilliseconds,
    required this.pagePreparationMilliseconds,
  });

  final int collectionsMilliseconds;
  final int pagePreparationMilliseconds;
}

class _FolderConversionResult {
  const _FolderConversionResult({
    required this.folders,
    required this.pooledTextCount,
    required this.pooledArtistListCount,
    required this.convertMilliseconds,
    required this.rssAfterConversion,
  });

  final List<AudioFolder> folders;
  final int pooledTextCount;
  final int pooledArtistListCount;
  final int convertMilliseconds;
  final int rssAfterConversion;
}

Future<(List<Audio>, int)> _fillConvertedAudios<T>(
  List<T> sourceAudios,
  Audio Function(T source, _AudioLoadPool pool) convert,
  _AudioLoadPool loadPool, {
  required int convertedAudioCount,
  required int objectBatchSize,
}) async {
  final audioCount = sourceAudios.length;
  if (audioCount == 0) {
    return (<Audio>[], convertedAudioCount);
  }
  final lastIndex = audioCount - 1;
  final lastAudio = convert(sourceAudios.removeLast(), loadPool);
  final audios = List<Audio>.filled(audioCount, lastAudio, growable: false);
  convertedAudioCount++;
  if (convertedAudioCount % objectBatchSize == 0) {
    await Future<void>.delayed(Duration.zero);
  }
  for (var index = lastIndex - 1; index >= 0; index--) {
    audios[index] = convert(sourceAudios.removeLast(), loadPool);
    convertedAudioCount++;
    if (convertedAudioCount % objectBatchSize == 0) {
      await Future<void>.delayed(Duration.zero);
    }
  }
  return (audios, convertedAudioCount);
}

/// 采集虚拟轨覆盖的容器路径键。
Set<String> _containerTrackKeys(Iterable<Audio> audios) {
  final keys = <String>{};
  for (final audio in audios) {
    final segment = audio.cueSegment;
    if (segment != null) {
      keys.add(_audioPathLookupKey(segment.sourcePath));
    }
  }
  return keys;
}

/// 同目录存在虚拟轨时，剔除其覆盖的容器整轨条目；加载与聚合入口共用。
List<Audio> _dropContainerTracksShadowedByVirtualTracks(
  List<Audio> audios, {
  Set<String>? containerKeys,
}) {
  if (containerKeys == null && audios.length < 2) return audios;
  final keys = containerKeys ?? _containerTrackKeys(audios);
  if (keys.isEmpty) return audios;
  final kept = <Audio>[];
  for (final audio in audios) {
    if (!audio.isVirtualTrack && keys.contains(audio._pathLookupKey)) {
      continue;
    }
    kept.add(audio);
  }
  if (kept.length == audios.length) return audios;
  log.library.debug(
    'legacy',
    '[library] 剔除被虚拟轨覆盖的整轨条目 ${audios.length - kept.length} 条',
  );
  return kept;
}

Future<_FolderConversionResult> _convertSqliteFolders(
  List<library_db.IndexFolder> dbFolders, {
  required int objectBatchSize,
}) async {
  final conversionStopwatch = Stopwatch()..start();
  final folders = <AudioFolder>[];
  final loadPool = _AudioLoadPool();
  var convertedAudioCount = 0;
  for (final folder in dbFolders) {
    final converted = await _fillConvertedAudios(
      folder.audios,
      _audioFromIndex,
      loadPool,
      convertedAudioCount: convertedAudioCount,
      objectBatchSize: objectBatchSize,
    );
    convertedAudioCount = converted.$2;
    folders.add(
      AudioFolder(
        converted.$1,
        folder.path,
        folder.modified.toInt(),
        folder.latest.toInt(),
      ),
    );
  }
  final pooledTextCount = loadPool.textCount;
  final pooledArtistListCount = loadPool.artistListCount;
  loadPool.release();
  dbFolders.clear();
  conversionStopwatch.stop();
  return _FolderConversionResult(
    folders: folders,
    pooledTextCount: pooledTextCount,
    pooledArtistListCount: pooledArtistListCount,
    convertMilliseconds: conversionStopwatch.elapsedMilliseconds,
    rssAfterConversion: ProcessInfo.currentRss,
  );
}

Future<_FolderConversionResult> _convertJsonFolders(
  List<dynamic> foldersJson, {
  required int objectBatchSize,
}) async {
  final conversionStopwatch = Stopwatch()..start();
  final folders = <AudioFolder>[];
  final loadPool = _AudioLoadPool();
  var convertedAudioCount = 0;
  for (final folderMap in foldersJson) {
    final map = folderMap as Map<String, dynamic>;
    final List<dynamic> audiosJson = map['audios'];
    final converted = await _fillConvertedAudios<dynamic>(
      audiosJson,
      (source, pool) => _audioFromMap(source as Map<String, dynamic>, pool),
      loadPool,
      convertedAudioCount: convertedAudioCount,
      objectBatchSize: objectBatchSize,
    );
    convertedAudioCount = converted.$2;
    folders.add(AudioFolder.fromMap(map, converted.$1));
    map.clear();
  }
  final pooledTextCount = loadPool.textCount;
  final pooledArtistListCount = loadPool.artistListCount;
  loadPool.release();
  foldersJson.clear();
  conversionStopwatch.stop();
  return _FolderConversionResult(
    folders: folders,
    pooledTextCount: pooledTextCount,
    pooledArtistListCount: pooledArtistListCount,
    convertMilliseconds: conversionStopwatch.elapsedMilliseconds,
    rssAfterConversion: ProcessInfo.currentRss,
  );
}

/// from index.json
class AudioLibrary {
  static const int _pageSnapshotMaterializeBatchSize = 8192;
  List<AudioFolder> folders;

  AudioLibrary._(this.folders);

  /// 所有音乐
  List<Audio> audioCollection = [];
  final Map<String, Audio> _audioByPath = {};

  Map<String, Artist> artistCollection = {};

  Map<String, Album> albumCollection = {};

  /// 小封面字节缓存数量硬上限。
  /// 超出时按 LRU 逐出最旧的，避免大曲库快速浏览时 Uint8List 堆积。
  /// 200 × ~5KB ≈ 1MB 封顶。
  static const int _maxCachedSmallCovers = 200;

  /// 访问顺序追踪队列：最近访问的 path 在末尾，最旧的在开头。
  /// 仅用于 _smallCoverBytes 的 LRU 逐出，不涵盖 ImageProvider 缓存。
  final LinkedHashSet<String> _smallCoverOrder = LinkedHashSet<String>();
  final LinkedHashSet<String> _coverCachePaths = LinkedHashSet<String>();

  /// 目录封面缓存条目上限。
  static const int _maxFolderCoverLookups = 4096;

  /// 目录级首选封面缓存；值为 null 表示该目录已确认没有通用封面文件。
  final LinkedHashMap<String, FolderCoverFile?> _folderCoverFiles =
      LinkedHashMap<String, FolderCoverFile?>();

  /// 按音源文件名缓存的完整候选列表；前一个读取失败时仍可回退到后续候选。
  final LinkedHashMap<String, List<FolderCoverFile>> _folderCoverCandidates =
      LinkedHashMap<String, List<FolderCoverFile>>();

  /// 目录项清单按目录共享：同目录 N 首歌只枚举一次根目录与扫描子目录。
  final Map<String, Future<_FolderCoverDirectory>> _folderCoverDirectories =
      <String, Future<_FolderCoverDirectory>>{};
  final Map<String, Future<List<FolderCoverFile>>> _folderCoverPending =
      <String, Future<List<FolderCoverFile>>>{};

  /// 目录多图候选缓存：按目录 mtime 与短 TTL 失效，避免每次进详情页重扫。
  final LinkedHashMap<String, _FolderArtworkEntry> _folderArtworkFiles =
      LinkedHashMap<String, _FolderArtworkEntry>();
  final Map<String, Future<List<FolderCoverFile>>> _folderArtworkPending =
      <String, Future<List<FolderCoverFile>>>{};

  /// 目录 mtime 不变时也用这个间隔复核一次，覆盖文件内容被替换的情况。
  static const Duration _folderArtworkCacheTtl = Duration(seconds: 60);
  int _folderCoverLookupGeneration = 0;

  /// 目录枚举次数，供测试确认同目录只枚举一次。
  @visibleForTesting
  int folderCoverDirectoryScanCount = 0;
  static const int _maxRetainedCollectionThumbnails = 160;
  final LinkedHashMap<(Object, int), void Function()>
  _collectionThumbnailRetention =
      LinkedHashMap<(Object, int), void Function()>();

  /// must call [initFromIndex]
  static AudioLibrary get instance {
    _instance ??= AudioLibrary._([]);
    return _instance!;
  }

  static AudioLibrary? _instance;

  /// 曲库首次就绪信号：audioCollection 非空时 libraryReady 立即完成；
  /// 否则挂起，直到 initFromIndex 成功装入曲库后完成一次（持久，不置空）。
  /// initFromIndex 失败不完成本信号，由等待方超时兜底。
  /// 运行期曲库重建的清空窗口内信号保持已完成，等待方靠复查 audioCollection
  /// 保守放行（空库则不恢复）；冷启动与曲库重建几乎不重叠。
  static final Completer<void> _libraryReadyCompleter = Completer<void>();

  /// 曲库首次就绪：曲库非空时立即完成，否则挂起到首次加载成功。
  /// 恢复等待方需在 signal 后复查 audioCollection 确认曲库真正可用。
  static Future<void> get libraryReady => instance.audioCollection.isNotEmpty
      ? Future<void>.value()
      : _libraryReadyCompleter.future;

  /// 仅用于测试驱动曲库就绪信号，生产路径由 initFromIndex 成功时调用。
  @visibleForTesting
  static void signalLibraryReadyForTesting() {
    if (!_libraryReadyCompleter.isCompleted) _libraryReadyCompleter.complete();
  }

  /// Incremented when the core library objects are installed.
  static final libraryVersion = ValueNotifier<int>(0);

  /// Incremented after artist and album page data is ready for display.
  static final artistAlbumVersion = ValueNotifier<int>(0);
  static final artistPageVersion = ValueNotifier<int>(0);
  static final albumPageVersion = ValueNotifier<int>(0);
  static Future<void>? _collectionInstallInProgress;
  int _collectionGeneration = 0;
  int _publishedArtistAlbumGeneration = -1;
  int _publishedArtistPageGeneration = -1;
  int _publishedAlbumPageGeneration = -1;
  PreparedLibraryPage<Audio>? _preparedAudiosPage;
  PreparedLibraryPage<Artist>? _preparedArtistsPage;
  PreparedLibraryPage<Album>? _preparedAlbumsPage;
  Future<void>? _secondaryPagePreparation;
  int? _secondaryPagePreparationGeneration;
  Future<void>? _audioPagePreparation;
  int? _audioPagePreparationGeneration;
  late final LibraryPageSnapshotCoordinator _pageSnapshotCoordinator =
      LibraryPageSnapshotCoordinator(contextProvider: _pageOrderCacheContext);
  List<AudioFolder>? _aggregatedRootFoldersCache;
  List<AudioFolder>? _aggregatedRootFoldersSource;
  int _aggregatedRootFoldersSourceLength = -1;
  List<String> _aggregatedRootFoldersUserPaths = const <String>[];

  static Future<void> _awaitPendingCollectionInstall() async {
    while (true) {
      final pending = _collectionInstallInProgress;
      if (pending == null) break;
      await pending;
    }
  }

  static Future<_LibraryInstallMetrics> _installLoadedFolders(
    List<AudioFolder> loadedFolders, {
    required String pageCacheSourcePath,
    required String pageCachePath,
    required int objectBatchSize,
  }) async {
    await _awaitPendingCollectionInstall();
    final completer = Completer<void>();
    _collectionInstallInProgress = completer.future;
    try {
      return await _runLoadedFolderInstall(
        loadedFolders,
        pageCacheSourcePath: pageCacheSourcePath,
        pageCachePath: pageCachePath,
        objectBatchSize: objectBatchSize,
      );
    } finally {
      _collectionInstallInProgress = null;
      completer.complete();
    }
  }

  static Future<_LibraryInstallMetrics> _runLoadedFolderInstall(
    List<AudioFolder> loadedFolders, {
    required String pageCacheSourcePath,
    required String pageCachePath,
    required int objectBatchSize,
  }) async {
    _instance ??= AudioLibrary._([]);
    final initialLoad = instance.folders.isEmpty;
    final collectionStopwatch = Stopwatch()..start();
    if (initialLoad) {
      await instance._replaceFoldersForInitialLoad(
        loadedFolders,
        objectBatchSize,
      );
    } else {
      instance.replaceFolders(loadedFolders);
    }
    collectionStopwatch.stop();
    final pagePreparationStopwatch = Stopwatch()..start();
    final cacheSpec = await instance._resolvePageOrderCacheSpec(
      sourcePath: pageCacheSourcePath,
      cachePath: pageCachePath,
    );
    final restored = cacheSpec == null
        ? (audios: false, artists: false, albums: false)
        : await instance._restorePreferredPageSnapshots(cacheSpec);
    final restoredAll = restored.audios && restored.artists && restored.albums;
    await instance._preparePagesForLoad(
      initialLoad: initialLoad,
      cacheSpec: cacheSpec,
      restoredAll: restoredAll,
    );
    CoverImageCache.instance.preloadPersistent(
      List<Audio>.of(instance.audioCollection),
    );
    pagePreparationStopwatch.stop();
    return _LibraryInstallMetrics(
      collectionsMilliseconds: collectionStopwatch.elapsedMilliseconds,
      pagePreparationMilliseconds: pagePreparationStopwatch.elapsedMilliseconds,
    );
  }

  /// 目前 index 结构：
  /// ```json
  /// {
  ///     "folders": [
  ///         {
  ///             "audios": [
  ///                 {...},
  ///                 ...
  ///             ],
  ///             ...
  ///         },
  ///         ...
  ///     ],
  ///     "version": 110
  /// }
  /// ```
  /// 把 Rust 读出的索引条目转成内存 Audio 对象（隐藏曲目列表用，不带页码索引）。
  static List<Audio> audioFromIndexList(List<library_db.IndexAudio> items) {
    final pool = _AudioLoadPool();
    final result = items.map((item) => _audioFromIndex(item, pool)).toList();
    pool.release();
    return result;
  }

  static Future<void> initFromIndex() async {
    final stopwatch = Stopwatch()..start();
    var loaded = false;
    try {
      final supportPath = (await getAppDataDir()).path;
      final indexPath = p.join(supportPath, 'index.json');
      final sqlitePath = p.join(supportPath, 'library.sqlite');
      final pageCachePath = p.join(
        supportPath,
        'cache',
        'library_page_orders.bin',
      );
      final objectBatchSize = libraryObjectBatchSizeFor(
        processorBudget: applicationProcessorBudget,
        hasPlaybackSession: PlayService.hasInitializedPlaybackSession,
      );

      if (!File(sqlitePath).existsSync() && File(indexPath).existsSync()) {
        try {
          await library_db.migrateIndexJsonToSqlite(indexPath: supportPath);
        } catch (err, trace) {
          log.library.error('legacy', err.toString(), stackTrace: trace);
        }
      }

      final loadedFromSqlite = await _tryInitFromSqlite(
        supportPath: supportPath,
        indexPath: indexPath,
        pageCachePath: pageCachePath,
        objectBatchSize: objectBatchSize,
        totalStopwatch: stopwatch,
      );
      if (loadedFromSqlite) {
        loaded = true;
        await _applyTrackOverrides();
        return;
      }

      if (!File(indexPath).existsSync()) {
        // 既没有 SQLite 索引也没有 JSON 索引：全新配置。
        // 当成空库继续启动，否则会卡在「音乐库读取失败」。
        log.library.info('legacy', '本地索引不存在，按空库启动');
        await _installLoadedFolders(
          const <AudioFolder>[],
          pageCacheSourcePath: indexPath,
          pageCachePath: pageCachePath,
          objectBatchSize: objectBatchSize,
        );
        return;
      }

      await _initFromJsonIndex(
        indexPath: indexPath,
        pageCachePath: pageCachePath,
        objectBatchSize: objectBatchSize,
        totalStopwatch: stopwatch,
      );
      loaded = true;
      await _applyTrackOverrides();
    } catch (err, trace) {
      log.library.error('legacy', err.toString(), stackTrace: trace);
      rethrow;
    } finally {
      // 仅成功装入曲库才完成就绪信号；失败路径不完成，
      // 由等待方（恢复流程）的 120s 超时兜底，避免误报就绪。
      if (loaded && !_libraryReadyCompleter.isCompleted) {
        _libraryReadyCompleter.complete();
      }
    }
  }

  /// 把本地覆盖值合并到虚拟轨（CUE/SACD）；读取失败只降级为未覆盖。
  static Future<void> _applyTrackOverrides() async {
    final Map<String, TrackOverride> overrides;
    try {
      overrides = await TrackOverrideStore.instance.loadAll();
    } catch (err, trace) {
      log.library.warn(
        'legacy',
        '读取虚拟轨覆盖标签失败',
        error: err,
        stackTrace: trace,
      );
      return;
    }
    if (overrides.isEmpty) return;

    var applied = 0;
    for (final audio in instance.audioCollection) {
      final segment = audio.cueSegment;
      if (segment == null) continue;
      final override = overrides[segment.trackUid];
      if (override == null) continue;
      audio.applyTrackOverride(override);
      applied++;
    }
    if (applied == 0) return;

    instance._buildCollections();
    libraryVersion.value++;
    artistPageVersion.value++;
    albumPageVersion.value++;
  }

  static Future<bool> _tryInitFromSqlite({
    required String supportPath,
    required String indexPath,
    required String pageCachePath,
    required int objectBatchSize,
    required Stopwatch totalStopwatch,
  }) async {
    try {
      final sqliteReadStopwatch = Stopwatch()..start();
      final dbFolders = await library_db.readIndexFromSqlite(
        indexPath: supportPath,
      );
      sqliteReadStopwatch.stop();
      final rssAfterRead = ProcessInfo.currentRss;
      final converted = await _convertSqliteFolders(
        dbFolders,
        objectBatchSize: objectBatchSize,
      );
      final installMetrics = await _installLoadedFolders(
        converted.folders,
        pageCacheSourcePath: indexPath,
        pageCachePath: pageCachePath,
        objectBatchSize: objectBatchSize,
      );
      _logSqliteLoad(
        totalStopwatch: totalStopwatch,
        sqliteReadStopwatch: sqliteReadStopwatch,
        converted: converted,
        installMetrics: installMetrics,
        objectBatchSize: objectBatchSize,
        rssAfterRead: rssAfterRead,
      );
      _publishLoadedLibrary();
      return true;
    } catch (err, trace) {
      log.library.warn(
        'legacy',
        'SQLite 曲库读取失败，回退到 JSON 索引',
        error: err,
        stackTrace: trace,
      );
      if (!File(p.join(supportPath, 'library.sqlite')).existsSync()) {
        return false;
      }
      if (!File(indexPath).existsSync()) {
        // 没有 JSON 索引可回退（库文件是空壳：只有表结构没有签名）。
        // 按空库启动。
        log.library.info('legacy', 'SQLite 索引为空且无 JSON 索引，按空库启动');
        await _installLoadedFolders(
          const <AudioFolder>[],
          pageCacheSourcePath: indexPath,
          pageCachePath: pageCachePath,
          objectBatchSize: objectBatchSize,
        );
        return true;
      }
      try {
        final hidden = await library_db.readHiddenAudios(
          indexPath: supportPath,
        );
        await _initFromJsonIndex(
          indexPath: indexPath,
          pageCachePath: pageCachePath,
          objectBatchSize: objectBatchSize,
          totalStopwatch: totalStopwatch,
          hiddenPaths: hidden.map((audio) => audio.path).toSet(),
        );
        return true;
      } catch (fallbackError, fallbackTrace) {
        log.library.error(
          'legacy',
          'SQLite 曲库读取失败且无法保留隐藏状态',
          error: fallbackError,
          stackTrace: fallbackTrace,
        );
        rethrow;
      }
    }
  }

  static Future<void> _initFromJsonIndex({
    required String indexPath,
    required String pageCachePath,
    required int objectBatchSize,
    required Stopwatch totalStopwatch,
    Set<String> hiddenPaths = const <String>{},
  }) async {
    final jsonReadStopwatch = Stopwatch()..start();
    var indexStr = await File(indexPath).readAsString();
    jsonReadStopwatch.stop();
    final jsonDecodeStopwatch = Stopwatch()..start();
    final Map<String, dynamic> indexJson = json.decode(indexStr);
    indexStr = '';
    jsonDecodeStopwatch.stop();
    final rssAfterDecode = ProcessInfo.currentRss;
    final List<dynamic> foldersJson = _filterHiddenJsonFolders(
      indexJson['folders'],
      hiddenPaths,
    );
    final converted = await _convertJsonFolders(
      foldersJson,
      objectBatchSize: objectBatchSize,
    );
    indexJson.clear();
    final installMetrics = await _installLoadedFolders(
      converted.folders,
      pageCacheSourcePath: indexPath,
      pageCachePath: pageCachePath,
      objectBatchSize: objectBatchSize,
    );
    _logJsonLoad(
      totalStopwatch: totalStopwatch,
      jsonReadStopwatch: jsonReadStopwatch,
      jsonDecodeStopwatch: jsonDecodeStopwatch,
      converted: converted,
      installMetrics: installMetrics,
      objectBatchSize: objectBatchSize,
      rssAfterDecode: rssAfterDecode,
    );
    _publishLoadedLibrary();
  }

  static List<dynamic> _filterHiddenJsonFolders(
    dynamic foldersValue,
    Set<String> hiddenPaths,
  ) {
    if (hiddenPaths.isEmpty || foldersValue is! List) {
      return foldersValue as List<dynamic>;
    }
    return foldersValue.map((folder) {
      if (folder is! Map || folder['audios'] is! List) return folder;
      final filtered = Map<String, dynamic>.from(folder);
      filtered['audios'] = (folder['audios'] as List)
          .where(
            (audio) => audio is! Map || !hiddenPaths.contains(audio['path']),
          )
          .toList();
      return filtered;
    }).toList();
  }

  static void _publishLoadedLibrary() {
    libraryVersion.value++;
    instance._publishArtistAlbumVersionIfReady(instance._collectionGeneration);
  }

  static void _logSqliteLoad({
    required Stopwatch totalStopwatch,
    required Stopwatch sqliteReadStopwatch,
    required _FolderConversionResult converted,
    required _LibraryInstallMetrics installMetrics,
    required int objectBatchSize,
    required int rssAfterRead,
  }) {
    log.library.debug(
      'legacy',
      '[perf] library sqlite total=${totalStopwatch.elapsedMilliseconds}ms '
          'read=${sqliteReadStopwatch.elapsedMilliseconds}ms '
          'convert=${converted.convertMilliseconds}ms '
          'collections=${installMetrics.collectionsMilliseconds}ms '
          'pages=${installMetrics.pagePreparationMilliseconds}ms '
          'batch=$objectBatchSize '
          'audios=${instance.audioCollection.length} '
          'pooledTexts=${converted.pooledTextCount} '
          'pooledArtistLists=${converted.pooledArtistListCount} '
          'rssRead=${_rssMegabytes(rssAfterRead)}MB '
          'rssConvert=${_rssMegabytes(converted.rssAfterConversion)}MB',
    );
  }

  static void _logJsonLoad({
    required Stopwatch totalStopwatch,
    required Stopwatch jsonReadStopwatch,
    required Stopwatch jsonDecodeStopwatch,
    required _FolderConversionResult converted,
    required _LibraryInstallMetrics installMetrics,
    required int objectBatchSize,
    required int rssAfterDecode,
  }) {
    log.library.debug(
      'legacy',
      '[perf] library json total=${totalStopwatch.elapsedMilliseconds}ms '
          'read=${jsonReadStopwatch.elapsedMilliseconds}ms '
          'decode=${jsonDecodeStopwatch.elapsedMilliseconds}ms '
          'convert=${converted.convertMilliseconds}ms '
          'collections=${installMetrics.collectionsMilliseconds}ms '
          'pages=${installMetrics.pagePreparationMilliseconds}ms '
          'batch=$objectBatchSize '
          'audios=${instance.audioCollection.length} '
          'pooledTexts=${converted.pooledTextCount} '
          'pooledArtistLists=${converted.pooledArtistListCount} '
          'rssDecode=${_rssMegabytes(rssAfterDecode)}MB '
          'rssConvert=${_rssMegabytes(converted.rssAfterConversion)}MB',
    );
  }

  void _filterExcludedFolders() {
    final excluded = AppPreference.instance.excludedFolderPaths;
    if (excluded.isEmpty) return;
    final excludedKeys = _folderPathKeySet(excluded);
    if (excludedKeys.isEmpty) return;
    folders.removeWhere((folder) {
      final key = folder._pathLookupKey;
      return key.isNotEmpty && excludedKeys.contains(key);
    });
  }

  _CollectionBuildState _beginCollectionBuild() {
    _collectionGeneration++;
    _publishedArtistAlbumGeneration = -1;
    _publishedArtistPageGeneration = -1;
    _publishedAlbumPageGeneration = -1;
    _preparedAudiosPage = null;
    _preparedArtistsPage = null;
    _preparedAlbumsPage = null;
    _pageSnapshotCoordinator.reset();
    _folderCoverLookupGeneration++;
    _folderCoverFiles.clear();
    _folderCoverCandidates.clear();
    _folderCoverDirectories.clear();
    _folderCoverPending.clear();
    _folderArtworkFiles.clear();
    _folderArtworkPending.clear();
    final generation = _collectionGeneration;
    for (final artist in artistCollection.values) {
      artist.works.clear();
      artist.albumsMap.clear();
    }
    for (final album in albumCollection.values) {
      album.works.clear();
      album.artistsMap.clear();
    }
    audioCollection.clear();
    _audioByPath.clear();
    return _CollectionBuildState(generation);
  }

  Artist _resolveArtist(String name, int generation) {
    var artist = artistCollection[name];
    if (artist == null) {
      artist = Artist(name: name);
      artistCollection[name] = artist;
    }
    artist._collectionGeneration = generation;
    return artist;
  }

  void _addAudioToCollections(Audio audio, _CollectionBuildState state) {
    audio._libraryIndex = audioCollection.length;
    audioCollection.add(audio);
    final pathKey = audio._pathLookupKey;
    if (pathKey.isNotEmpty && _audioByPath[pathKey] == null) {
      _audioByPath[pathKey] = audio;
    }
    final album = _albumForAudio(audio, state.generation);
    album.works.add(audio);
    _linkArtistsToAudio(audio, album, state.generation);
    _linkAlbumArtists(audio, album, state);
  }

  Album _albumForAudio(Audio audio, int generation) {
    var album = albumCollection[audio.album];
    if (album == null) {
      album = Album(name: audio.album);
      albumCollection[audio.album] = album;
    }
    album._collectionGeneration = generation;
    return album;
  }

  void _linkArtistsToAudio(Audio audio, Album album, int generation) {
    for (final artistName in audio.splitedArtists) {
      final artist = _resolveArtist(artistName, generation);
      artist.works.add(audio);
      artist.albumsMap.putIfAbsent(audio.album, () => album);
    }
    for (final artistName in audio.splitedAlbumArtists) {
      if (audio.splitedArtists.contains(artistName)) continue;
      final artist = _resolveArtist(artistName, generation);
      artist.works.add(audio);
      artist.albumsMap.putIfAbsent(audio.album, () => album);
    }
  }

  void _linkAlbumArtists(
    Audio audio,
    Album album,
    _CollectionBuildState state,
  ) {
    final albumArtistNames = audio.splitedAlbumArtists;
    if (albumArtistNames.isNotEmpty) {
      if (state.albumsUsingAlbumArtists.add(album)) {
        album.artistsMap.clear();
      }
      _putAlbumArtists(album, albumArtistNames);
      return;
    }
    if (state.albumsUsingAlbumArtists.contains(album)) return;
    _putAlbumArtists(album, audio.splitedArtists);
  }

  void _putAlbumArtists(Album album, Iterable<String> artistNames) {
    for (final artistName in artistNames) {
      final artist = artistCollection[artistName];
      if (artist != null) {
        album.artistsMap.putIfAbsent(artistName, () => artist);
      }
    }
  }

  void _finishCollectionBuild(_CollectionBuildState state) {
    artistCollection.removeWhere(
      (_, artist) => artist._collectionGeneration != state.generation,
    );
    albumCollection.removeWhere(
      (_, album) => album._collectionGeneration != state.generation,
    );
    var index = 0;
    for (final artist in artistCollection.values) {
      artist._libraryIndex = index++;
    }
    index = 0;
    for (final album in albumCollection.values) {
      album._libraryIndex = index++;
    }
  }

  void _buildCollections() {
    final state = _beginCollectionBuild();
    final containerKeys = _containerTrackKeys(
      folders.expand((folder) => folder.audios),
    );
    for (final folder in folders) {
      final audios = _dropContainerTracksShadowedByVirtualTracks(
        folder.audios,
        containerKeys: containerKeys,
      );
      for (final audio in audios) {
        _addAudioToCollections(audio, state);
      }
    }
    _finishCollectionBuild(state);
  }

  Future<void> _buildCollectionsForInitialLoad(int objectBatchSize) async {
    final state = _beginCollectionBuild();
    final containerKeys = _containerTrackKeys(
      folders.expand((folder) => folder.audios),
    );
    var processed = 0;
    for (final folder in folders) {
      final audios = _dropContainerTracksShadowedByVirtualTracks(
        folder.audios,
        containerKeys: containerKeys,
      );
      for (final audio in audios) {
        _addAudioToCollections(audio, state);
        processed++;
        if (processed % objectBatchSize == 0) {
          await Future<void>.delayed(Duration.zero);
        }
      }
    }
    _finishCollectionBuild(state);
  }

  Future<void> _replaceFoldersForInitialLoad(
    List<AudioFolder> refreshedFolders,
    int objectBatchSize,
  ) async {
    _invalidateAggregatedRootFolders();
    folders = refreshedFolders;
    _filterExcludedFolders();
    await _buildCollectionsForInitialLoad(objectBatchSize);
  }

  PreparedLibraryPage<Audio>? get preparedAudiosPage {
    final prepared = _preparedAudiosPage;
    final preference = AppPreference.instance.audiosPagePref;
    if (prepared == null ||
        prepared.sortMethod !=
            preference.sortMethod.clamp(0, audiosPageSortMethodMax).toInt() ||
        prepared.sortOrder != preference.sortOrder) {
      return null;
    }
    return prepared;
  }

  PreparedLibraryPage<Artist>? get preparedArtistsPage {
    final prepared = _preparedArtistsPage;
    final preference = AppPreference.instance.artistsPagePref;
    if (prepared == null ||
        prepared.sortMethod != preference.sortMethod.clamp(0, 1).toInt() ||
        prepared.sortOrder != preference.sortOrder) {
      return null;
    }
    return prepared;
  }

  PreparedLibraryPage<Album>? get preparedAlbumsPage {
    final prepared = _preparedAlbumsPage;
    final preference = AppPreference.instance.albumsPagePref;
    if (prepared == null ||
        prepared.sortMethod != preference.sortMethod.clamp(0, 1).toInt() ||
        prepared.sortOrder != preference.sortOrder) {
      return null;
    }
    return prepared;
  }

  String _pageOrderCacheContext() {
    final excluded =
        AppPreference.instance.excludedFolderPaths
            .map(_audioPathLookupKey)
            .toList(growable: false)
          ..sort();
    return json.encode({
      'appVersion': AppSettings.version,
      'artistSplitPattern': AppSettings.instance.artistSplitPattern,
      'artistSplitRules': AppSettings.instance.artistSplitSignature,
      'excludedFolders': excluded,
    });
  }

  Future<LibraryPageOrderCacheSpec?> _resolvePageOrderCacheSpec({
    required String sourcePath,
    required String cachePath,
  }) {
    return _pageSnapshotCoordinator.resolve(
      sourcePath: sourcePath,
      cachePath: cachePath,
    );
  }

  bool _cachedPageMatches(
    PageOrderSnapshot cached,
    PagePreference preference,
    int maxSortMethod,
  ) {
    final sortMethod = preference.sortMethod.clamp(0, maxSortMethod).toInt();
    return cached.sortMethod == sortMethod &&
        cached.sortOrderIndex == preference.sortOrder.index;
  }

  Future<bool> _installPreparedAudioOrder({
    required List<Audio> source,
    required List<int> indexes,
    required int sortMethod,
    required SortOrder sortOrder,
    required int generation,
  }) async {
    final preparedAudios = await _materializeSortedItems(source, indexes);
    final preference = AppPreference.instance.audiosPagePref;
    if (generation != _collectionGeneration ||
        preference.sortMethod.clamp(0, audiosPageSortMethodMax).toInt() !=
            sortMethod ||
        preference.sortOrder != sortOrder) {
      return false;
    }
    for (var position = 0; position < preparedAudios.length; position++) {
      preparedAudios[position]._audiosPageIndex = position;
    }
    _preparedAudiosPage = PreparedLibraryPage(
      items: preparedAudios,
      sortMethod: sortMethod,
      sortOrder: sortOrder,
    );
    return true;
  }

  Future<({bool audios, bool artists, bool albums})>
  _restorePreferredPageSnapshots(LibraryPageOrderCacheSpec spec) async {
    final stopwatch = Stopwatch()..start();
    final generation = _collectionGeneration;
    final cached = await _pageSnapshotCoordinator.read(
      spec: spec,
      audioCount: audioCollection.length,
      artistCount: artistCollection.length,
      albumCount: albumCollection.length,
    );
    if (cached == null ||
        generation != _collectionGeneration ||
        spec.context != _pageOrderCacheContext()) {
      log.library.debug(
        'legacy',
        '[perf] page order cache miss elapsed=${stopwatch.elapsedMilliseconds}ms',
      );
      return (audios: false, artists: false, albums: false);
    }
    final restoredAudios = await _restoreAudiosSnapshot(
      cached.audios,
      generation,
    );
    final restoredArtists = await _restoreCollectionSnapshot(
      cached: cached.artists,
      preferenceOf: () => AppPreference.instance.artistsPagePref,
      generation: generation,
      sourceOf: () => artistCollection.values.toList(growable: false),
      install: (page) => _preparedArtistsPage = page,
    );
    final restoredAlbums = await _restoreCollectionSnapshot(
      cached: cached.albums,
      preferenceOf: () => AppPreference.instance.albumsPagePref,
      generation: generation,
      sourceOf: () => albumCollection.values.toList(growable: false),
      install: (page) => _preparedAlbumsPage = page,
    );
    stopwatch.stop();
    log.library.debug(
      'legacy',
      '[perf] page order cache hit audios=$restoredAudios '
          'artists=$restoredArtists albums=$restoredAlbums '
          'elapsed=${stopwatch.elapsedMilliseconds}ms',
    );
    return (
      audios: restoredAudios,
      artists: restoredArtists,
      albums: restoredAlbums,
    );
  }

  Future<bool> _restoreAudiosSnapshot(
    PageOrderSnapshot cached,
    int generation,
  ) async {
    final audioPreference = AppPreference.instance.audiosPagePref;
    if (!_cachedPageMatches(cached, audioPreference, audiosPageSortMethodMax)) {
      return false;
    }
    return _installPreparedAudioOrder(
      source: audioCollection,
      indexes: cached.indexes,
      sortMethod: cached.sortMethod,
      sortOrder: SortOrder.values[cached.sortOrderIndex],
      generation: generation,
    );
  }

  Future<bool> _restoreCollectionSnapshot<T>({
    required PageOrderSnapshot cached,
    required PagePreference Function() preferenceOf,
    required int generation,
    required List<T> Function() sourceOf,
    required void Function(PreparedLibraryPage<T> page) install,
  }) async {
    if (generation != _collectionGeneration ||
        !_cachedPageMatches(cached, preferenceOf(), 1)) {
      return false;
    }
    final items = await _materializeSortedItems(sourceOf(), cached.indexes);
    if (generation != _collectionGeneration) return false;
    final currentPreference = preferenceOf();
    if (currentPreference.sortMethod.clamp(0, 1).toInt() != cached.sortMethod ||
        currentPreference.sortOrder.index != cached.sortOrderIndex) {
      return false;
    }
    install(
      PreparedLibraryPage(
        items: items,
        sortMethod: cached.sortMethod,
        sortOrder: SortOrder.values[cached.sortOrderIndex],
      ),
    );
    return true;
  }

  Future<bool> preparePreferredPageSnapshotsUsingCache({
    required String sourcePath,
    required String cachePath,
    bool initialLoad = true,
  }) async {
    final spec = await _resolvePageOrderCacheSpec(
      sourcePath: sourcePath,
      cachePath: cachePath,
    );
    final restored = spec == null
        ? (audios: false, artists: false, albums: false)
        : await _restorePreferredPageSnapshots(spec);
    final restoredAll = restored.audios && restored.artists && restored.albums;
    await _preparePagesForLoad(
      initialLoad: initialLoad,
      cacheSpec: spec,
      restoredAll: restoredAll,
    );
    return restoredAll;
  }

  Future<void> _preparePagesForLoad({
    required bool initialLoad,
    required LibraryPageOrderCacheSpec? cacheSpec,
    required bool restoredAll,
  }) async {
    final protectPlayback = PlayService.hasInitializedPlaybackSession;
    if (shouldDeferSecondaryPagePreparation(
      processorBudget: applicationProcessorBudget,
      initialLoad: initialLoad,
      hasPlaybackSession: protectPlayback,
    )) {
      await preparePreferredAudioPageSnapshot();
      if (preparedArtistsPage == null || preparedAlbumsPage == null) {
        unawaited(_prepareSecondaryPagesAndCache(cacheSpec));
      } else if (!restoredAll && cacheSpec != null) {
        _schedulePageOrderCacheWrite(cacheSpec);
      }
      return;
    }
    await preparePreferredPageSnapshots();
    if (!restoredAll && cacheSpec != null) {
      _schedulePageOrderCacheWrite(cacheSpec);
    }
  }

  Future<void> waitForPreferredPageOrderCacheWrite() async {
    await _pageSnapshotCoordinator.waitForWrite();
  }

  Future<void> _prepareSecondaryPagesAndCache(
    LibraryPageOrderCacheSpec? spec,
  ) async {
    final generation = _collectionGeneration;
    try {
      final delay = deferredSecondaryPagePreparationDelayFor(
        processorBudget: applicationProcessorBudget,
        hasPlaybackSession: PlayService.hasInitializedPlaybackSession,
      );
      if (delay > Duration.zero) {
        log.library.debug(
          'legacy',
          '[perf] secondary page preparation deferred=${delay.inMilliseconds}ms '
              'playback=${PlayService.hasInitializedPlaybackSession}',
        );
        await Future<void>.delayed(delay);
      }
      if (generation != _collectionGeneration) return;
      await preparePreferredSecondaryPageSnapshots();
      _publishArtistAlbumVersion(generation);
      if (generation == _collectionGeneration && spec != null) {
        _schedulePageOrderCacheWrite(spec);
      }
    } catch (error, trace) {
      log.library.warn('legacy', '后台页面顺序准备失败', error: error, stackTrace: trace);
    }
  }

  void _schedulePageOrderCacheWrite(LibraryPageOrderCacheSpec spec) {
    _pageSnapshotCoordinator.scheduleWrite(
      spec: spec,
      generation: _collectionGeneration,
      isGenerationCurrent: (generation) => generation == _collectionGeneration,
      buildOrders: (isCurrent) => _buildPageOrderCacheOrders(spec, isCurrent),
    );
  }

  Future<LibraryPageOrders?> _buildPageOrderCacheOrders(
    LibraryPageOrderCacheSpec spec,
    bool Function() isCurrent,
  ) async {
    final audios = preparedAudiosPage;
    final artists = preparedArtistsPage;
    final albums = preparedAlbumsPage;
    if (audios == null || artists == null || albums == null) return null;
    final audioIndexes = await _pageIndexes(
      audios.items,
      (audio) => audio._libraryIndex,
      isCurrent,
    );
    if (audioIndexes == null) return null;
    final artistIndexes = await _pageIndexes(
      artists.items,
      (artist) => artist._libraryIndex,
      isCurrent,
    );
    if (artistIndexes == null) return null;
    final albumIndexes = await _pageIndexes(
      albums.items,
      (album) => album._libraryIndex,
      isCurrent,
    );
    if (albumIndexes == null) return null;
    return LibraryPageOrders(
      sourceSignature: spec.sourceSignature,
      context: spec.context,
      audios: PageOrderSnapshot(
        sortMethod: audios.sortMethod,
        sortOrderIndex: audios.sortOrder.index,
        indexes: audioIndexes,
      ),
      artists: PageOrderSnapshot(
        sortMethod: artists.sortMethod,
        sortOrderIndex: artists.sortOrder.index,
        indexes: artistIndexes,
      ),
      albums: PageOrderSnapshot(
        sortMethod: albums.sortMethod,
        sortOrderIndex: albums.sortOrder.index,
        indexes: albumIndexes,
      ),
    );
  }

  Future<Uint32List?> _pageIndexes<T>(
    List<T> items,
    int Function(T item) indexOf,
    bool Function() isCurrent,
  ) async {
    if (!isCurrent()) return null;
    final result = Uint32List(items.length);
    var batchRemaining = libraryObjectBatchSizeFor(
      processorBudget: applicationProcessorBudget,
      hasPlaybackSession: PlayService.hasInitializedPlaybackSession,
    );
    for (var position = 0; position < items.length; position++) {
      final index = indexOf(items[position]);
      if (index < 0 || index >= items.length) {
        throw const FormatException('Invalid library page source index');
      }
      result[position] = index;
      batchRemaining--;
      if (batchRemaining == 0) {
        await Future<void>.delayed(Duration.zero);
        if (!isCurrent()) return null;
        batchRemaining = libraryObjectBatchSizeFor(
          processorBudget: applicationProcessorBudget,
          hasPlaybackSession: PlayService.hasInitializedPlaybackSession,
        );
      }
    }
    return isCurrent() ? result : null;
  }

  Future<void> preparePreferredPageSnapshots() async {
    final concurrency = libraryPagePreparationConcurrencyFor(
      processorBudget: applicationProcessorBudget,
      hasPlaybackSession: PlayService.hasInitializedPlaybackSession,
    );
    final prepareAudio = preparedAudiosPage == null;
    if (prepareAudio && concurrency >= 2) {
      await Future.wait([
        preparePreferredAudioPageSnapshot(),
        preparePreferredSecondaryPageSnapshots(
          concurrencyLimit: concurrency - 1,
        ),
      ]);
    } else {
      await preparePreferredAudioPageSnapshot();
      await preparePreferredSecondaryPageSnapshots(
        concurrencyLimit: concurrency,
      );
    }
  }

  Future<void> preparePreferredAudioPageSnapshot() {
    if (preparedAudiosPage != null) return Future<void>.value();
    final generation = _collectionGeneration;
    final pending = _audioPagePreparation;
    if (pending != null && _audioPagePreparationGeneration == generation) {
      return pending;
    }

    late final Future<void> future;
    future = () async {
      try {
        await _preparePreferredAudioPageSnapshot(generation);
      } finally {
        if (identical(_audioPagePreparation, future)) {
          _audioPagePreparation = null;
          _audioPagePreparationGeneration = null;
        }
      }
    }();
    _audioPagePreparation = future;
    _audioPagePreparationGeneration = generation;
    return future;
  }

  Future<void> _preparePreferredAudioPageSnapshot(int generation) async {
    final audios = List<Audio>.from(audioCollection);
    final preference = AppPreference.instance.audiosPagePref;
    final sortMethod = preference.sortMethod
        .clamp(0, audiosPageSortMethodMax)
        .toInt();
    final sortOrder = preference.sortOrder;
    final descending = sortOrder == SortOrder.decending;
    final naturalValues = switch (sortMethod) {
      0 => audios.map(audioTitleSortValue).toList(growable: false),
      1 => audios.map(audioArtistSortValue).toList(growable: false),
      2 => audios.map(audioAlbumSortValue).toList(growable: false),
      _ => null,
    };
    final integerValues = switch (sortMethod) {
      3 => audios.map((audio) => audio.created).toList(growable: false),
      4 => audios.map((audio) => audio.modified).toList(growable: false),
      5 => audios.map((audio) => audio.duration).toList(growable: false),
      6 => audios.map((audio) => audio.playCount).toList(growable: false),
      _ => null,
    };
    final integerTieBreaks = integerValues == null
        ? null
        : audios.map(audioTitleSortValue).toList(growable: false);
    final audioCount = audios.length;
    final order = await Isolate.run(
      () => _sortLibraryPageIndexes(
        length: audioCount,
        naturalValues: naturalValues,
        integerValues: integerValues,
        integerTieBreaks: integerTieBreaks,
        descending: descending,
        reuseEqualKeys: false,
      ),
    );
    if (generation != _collectionGeneration) return;
    await _installPreparedAudioOrder(
      source: audios,
      indexes: order,
      sortMethod: sortMethod,
      sortOrder: sortOrder,
      generation: generation,
    );
  }

  void rememberPreparedPageOrder<T>(
    List<T> items, {
    required int sortMethod,
    required SortOrder sortOrder,
  }) {
    if (items is List<Audio> && items.length == audioCollection.length) {
      final audios = items.cast<Audio>();
      updateAudiosPageIndexes(audios);
      _preparedAudiosPage = PreparedLibraryPage(
        items: audios,
        sortMethod: sortMethod.clamp(0, audiosPageSortMethodMax).toInt(),
        sortOrder: sortOrder,
      );
    } else if (items is List<Artist> &&
        items.length == artistCollection.length) {
      final artists = items.cast<Artist>();
      _preparedArtistsPage = PreparedLibraryPage(
        items: artists,
        sortMethod: sortMethod.clamp(0, 1).toInt(),
        sortOrder: sortOrder,
      );
    } else if (items is List<Album> && items.length == albumCollection.length) {
      final albums = items.cast<Album>();
      _preparedAlbumsPage = PreparedLibraryPage(
        items: albums,
        sortMethod: sortMethod.clamp(0, 1).toInt(),
        sortOrder: sortOrder,
      );
    } else {
      return;
    }
    final cacheSpec = _pageSnapshotCoordinator.activeSpec;
    if (cacheSpec != null) {
      _schedulePageOrderCacheWrite(cacheSpec);
    }
  }

  Future<void> preparePreferredSecondaryPageSnapshots({int? concurrencyLimit}) {
    if (preparedArtistsPage != null && preparedAlbumsPage != null) {
      return Future<void>.value();
    }
    final generation = _collectionGeneration;
    final concurrency =
        (concurrencyLimit ??
                libraryPagePreparationConcurrencyFor(
                  processorBudget: applicationProcessorBudget,
                  hasPlaybackSession: PlayService.hasInitializedPlaybackSession,
                ))
            .clamp(1, 2)
            .toInt();
    final pending = _secondaryPagePreparation;
    if (pending != null && _secondaryPagePreparationGeneration == generation) {
      return pending;
    }

    late final Future<void> future;
    future = () async {
      try {
        await _preparePreferredSecondaryPageSnapshots(generation, concurrency);
      } finally {
        if (identical(_secondaryPagePreparation, future)) {
          _secondaryPagePreparation = null;
          _secondaryPagePreparationGeneration = null;
        }
      }
    }();
    _secondaryPagePreparation = future;
    _secondaryPagePreparationGeneration = generation;
    return future;
  }

  Future<void> _preparePreferredSecondaryPageSnapshots(
    int generation,
    int concurrency,
  ) async {
    final inputs = _secondaryPrepareInputs();
    if (inputs == null) return;
    final orders = await _sortSecondaryPageOrders(
      inputs,
      generation: generation,
      concurrency: concurrency,
    );
    if (orders.serialDone) return;
    await _installPreparedSecondaryPages(
      inputs,
      artistOrder: orders.artistOrder,
      albumOrder: orders.albumOrder,
      generation: generation,
    );
  }

  _SecondaryPrepareInputs? _secondaryPrepareInputs() {
    final prepareArtists = preparedArtistsPage == null;
    final prepareAlbums = preparedAlbumsPage == null;
    if (!prepareArtists && !prepareAlbums) return null;
    final artists = prepareArtists
        ? artistCollection.values.toList(growable: false)
        : const <Artist>[];
    final albums = prepareAlbums
        ? albumCollection.values.toList(growable: false)
        : const <Album>[];
    final artistPreference = AppPreference.instance.artistsPagePref;
    final albumPreference = AppPreference.instance.albumsPagePref;
    final artistSortMethod = artistPreference.sortMethod.clamp(0, 1).toInt();
    final albumSortMethod = albumPreference.sortMethod.clamp(0, 1).toInt();
    final artistSortOrder = artistPreference.sortOrder;
    final albumSortOrder = albumPreference.sortOrder;
    return (
      prepareArtists: prepareArtists,
      prepareAlbums: prepareAlbums,
      artists: artists,
      albums: albums,
      artistSortMethod: artistSortMethod,
      albumSortMethod: albumSortMethod,
      artistSortOrder: artistSortOrder,
      albumSortOrder: albumSortOrder,
      artistDescending: artistSortOrder == SortOrder.decending,
      albumDescending: albumSortOrder == SortOrder.decending,
      artistNaturalValues: prepareArtists && artistSortMethod == 0
          ? artists.map((artist) => artist.name).toList(growable: false)
          : null,
      artistIntegerValues: prepareArtists && artistSortMethod == 1
          ? artists.map((artist) => artist.works.length).toList(growable: false)
          : null,
      artistIntegerTieBreaks: prepareArtists && artistSortMethod == 1
          ? artists.map((artist) => artist.name).toList(growable: false)
          : null,
      albumNaturalValues: prepareAlbums && albumSortMethod == 0
          ? albums.map((album) => album.name).toList(growable: false)
          : null,
      albumIntegerValues: prepareAlbums && albumSortMethod == 1
          ? albums.map((album) => album.works.length).toList(growable: false)
          : null,
      albumIntegerTieBreaks: prepareAlbums && albumSortMethod == 1
          ? albums.map((album) => album.name).toList(growable: false)
          : null,
    );
  }

  Future<Uint32List> _sortPageIndexesInIsolate({
    required int length,
    required List<String>? naturalValues,
    required List<int>? integerValues,
    List<String>? integerTieBreaks,
    required bool descending,
  }) {
    return Isolate.run(
      () => _sortLibraryPageIndexes(
        length: length,
        naturalValues: naturalValues,
        integerValues: integerValues,
        integerTieBreaks: integerTieBreaks,
        descending: descending,
      ),
    );
  }

  Future<({Uint32List? artistOrder, Uint32List? albumOrder, bool serialDone})>
  _sortSecondaryPageOrders(
    _SecondaryPrepareInputs inputs, {
    required int generation,
    required int concurrency,
  }) async {
    if (inputs.prepareArtists && inputs.prepareAlbums && concurrency >= 2) {
      final orders = await Future.wait<Uint32List>([
        _sortPageIndexesInIsolate(
          length: inputs.artists.length,
          naturalValues: inputs.artistNaturalValues,
          integerValues: inputs.artistIntegerValues,
          integerTieBreaks: inputs.artistIntegerTieBreaks,
          descending: inputs.artistDescending,
        ),
        _sortPageIndexesInIsolate(
          length: inputs.albums.length,
          naturalValues: inputs.albumNaturalValues,
          integerValues: inputs.albumIntegerValues,
          integerTieBreaks: inputs.albumIntegerTieBreaks,
          descending: inputs.albumDescending,
        ),
      ]);
      return (artistOrder: orders[0], albumOrder: orders[1], serialDone: false);
    }
    if (inputs.prepareArtists && inputs.prepareAlbums) {
      await _prepareSecondaryPageSnapshotsSerially(
        generation: generation,
        inputs: inputs,
      );
      return (artistOrder: null, albumOrder: null, serialDone: true);
    }
    if (inputs.prepareArtists) {
      final artistOrder = await _sortPageIndexesInIsolate(
        length: inputs.artists.length,
        naturalValues: inputs.artistNaturalValues,
        integerValues: inputs.artistIntegerValues,
        integerTieBreaks: inputs.artistIntegerTieBreaks,
        descending: inputs.artistDescending,
      );
      return (artistOrder: artistOrder, albumOrder: null, serialDone: false);
    }
    final albumOrder = await _sortPageIndexesInIsolate(
      length: inputs.albums.length,
      naturalValues: inputs.albumNaturalValues,
      integerValues: inputs.albumIntegerValues,
      integerTieBreaks: inputs.albumIntegerTieBreaks,
      descending: inputs.albumDescending,
    );
    return (artistOrder: null, albumOrder: albumOrder, serialDone: false);
  }

  Future<void> _installPreparedSecondaryPages(
    _SecondaryPrepareInputs inputs, {
    required Uint32List? artistOrder,
    required Uint32List? albumOrder,
    required int generation,
  }) async {
    final preparedArtists = artistOrder == null
        ? null
        : await _materializeSortedItems(inputs.artists, artistOrder);
    final preparedAlbums = albumOrder == null
        ? null
        : await _materializeSortedItems(inputs.albums, albumOrder);
    if (generation != _collectionGeneration) return;
    _maybeInstallArtistsPage(
      preparedArtists,
      inputs.artistSortMethod,
      inputs.artistSortOrder,
      generation,
    );
    _maybeInstallAlbumsPage(
      preparedAlbums,
      inputs.albumSortMethod,
      inputs.albumSortOrder,
      generation,
    );
  }

  void _maybeInstallArtistsPage(
    List<Artist>? preparedArtists,
    int artistSortMethod,
    SortOrder artistSortOrder,
    int generation,
  ) {
    final currentArtistPreference = AppPreference.instance.artistsPagePref;
    if (preparedArtists == null ||
        currentArtistPreference.sortMethod.clamp(0, 1).toInt() !=
            artistSortMethod ||
        currentArtistPreference.sortOrder != artistSortOrder) {
      return;
    }
    _preparedArtistsPage = PreparedLibraryPage(
      items: preparedArtists,
      sortMethod: artistSortMethod,
      sortOrder: artistSortOrder,
    );
    _publishArtistPageVersion(generation);
  }

  void _maybeInstallAlbumsPage(
    List<Album>? preparedAlbums,
    int albumSortMethod,
    SortOrder albumSortOrder,
    int generation,
  ) {
    final currentAlbumPreference = AppPreference.instance.albumsPagePref;
    if (preparedAlbums == null ||
        currentAlbumPreference.sortMethod.clamp(0, 1).toInt() !=
            albumSortMethod ||
        currentAlbumPreference.sortOrder != albumSortOrder) {
      return;
    }
    _preparedAlbumsPage = PreparedLibraryPage(
      items: preparedAlbums,
      sortMethod: albumSortMethod,
      sortOrder: albumSortOrder,
    );
    _publishAlbumPageVersion(generation);
  }

  Future<void> _prepareSecondaryPageSnapshotsSerially({
    required int generation,
    required _SecondaryPrepareInputs inputs,
  }) async {
    final receivePort = ReceivePort();
    final isolate = await Isolate.spawn(_sortSecondaryPageIndexes, (
      sendPort: receivePort.sendPort,
      artistCount: inputs.artists.length,
      artistNaturalValues: inputs.artistNaturalValues,
      artistIntegerValues: inputs.artistIntegerValues,
      artistIntegerTieBreaks: inputs.artistIntegerTieBreaks,
      artistDescending: inputs.artistDescending,
      albumCount: inputs.albums.length,
      albumNaturalValues: inputs.albumNaturalValues,
      albumIntegerValues: inputs.albumIntegerValues,
      albumIntegerTieBreaks: inputs.albumIntegerTieBreaks,
      albumDescending: inputs.albumDescending,
    ));
    try {
      await _consumeSecondarySortMessages(
        receivePort,
        inputs: inputs,
        generation: generation,
      );
    } finally {
      receivePort.close();
      isolate.kill(priority: Isolate.immediate);
    }
  }

  Future<void> _consumeSecondarySortMessages(
    ReceivePort receivePort, {
    required _SecondaryPrepareInputs inputs,
    required int generation,
  }) async {
    messageLoop:
    await for (final rawMessage in receivePort) {
      if (generation != _collectionGeneration) break messageLoop;
      final message = rawMessage as List<Object?>;
      switch (message.first as int) {
        case 0:
          await _installArtistOrderMessage(
            message,
            inputs: inputs,
            generation: generation,
          );
        case 1:
          await _installAlbumOrderMessage(
            message,
            inputs: inputs,
            generation: generation,
          );
        case 2:
          break messageLoop;
        case 3:
          throw StateError(
            'Secondary page sort failed: ${message[1]}\n${message[2]}',
          );
      }
    }
  }

  Future<void> _installArtistOrderMessage(
    List<Object?> message, {
    required _SecondaryPrepareInputs inputs,
    required int generation,
  }) async {
    if (preparedArtistsPage != null) return;
    final order = _materializeTransferredPageOrder(
      message[1]! as TransferableTypedData,
    );
    final items = await _materializeSortedItems(inputs.artists, order);
    if (generation != _collectionGeneration || preparedArtistsPage != null) {
      return;
    }
    _maybeInstallArtistsPage(
      items,
      inputs.artistSortMethod,
      inputs.artistSortOrder,
      generation,
    );
  }

  Future<void> _installAlbumOrderMessage(
    List<Object?> message, {
    required _SecondaryPrepareInputs inputs,
    required int generation,
  }) async {
    if (preparedAlbumsPage != null) return;
    final order = _materializeTransferredPageOrder(
      message[1]! as TransferableTypedData,
    );
    final items = await _materializeSortedItems(inputs.albums, order);
    if (generation != _collectionGeneration || preparedAlbumsPage != null) {
      return;
    }
    _maybeInstallAlbumsPage(
      items,
      inputs.albumSortMethod,
      inputs.albumSortOrder,
      generation,
    );
  }

  void updateAudioTags(
    Audio audio, {
    required String title,
    required String artist,
    required String album,
    required int track,
    int? disc,
  }) {
    audio.title = title.trim();
    audio.artist = artist.trim();
    audio.album = album.trim();
    audio.track = track;
    audio.disc = disc;
    audio.splitedArtists = Audio._splitArtistNames(audio.artist);
    audio.splitedAlbumArtists = Audio._splitArtistNames(
      audio.albumArtist ?? '',
    );
    audio._invalidateSearchCache();
    _buildCollections();
    libraryVersion.value++;
    artistPageVersion.value++;
    albumPageVersion.value++;
    _publishArtistAlbumVersion(_collectionGeneration);
  }

  void _publishArtistAlbumVersionIfReady(int generation) {
    _publishArtistPageVersion(generation);
    _publishAlbumPageVersion(generation);
    if (preparedArtistsPage == null || preparedAlbumsPage == null) return;
    _publishArtistAlbumVersion(generation);
  }

  void _publishArtistPageVersion(int generation) {
    if (generation != _collectionGeneration ||
        preparedArtistsPage == null ||
        _publishedArtistPageGeneration == generation) {
      return;
    }
    _publishedArtistPageGeneration = generation;
    artistPageVersion.value++;
  }

  void _publishAlbumPageVersion(int generation) {
    if (generation != _collectionGeneration ||
        preparedAlbumsPage == null ||
        _publishedAlbumPageGeneration == generation) {
      return;
    }
    _publishedAlbumPageGeneration = generation;
    albumPageVersion.value++;
  }

  void _publishArtistAlbumVersion(int generation) {
    if (generation != _collectionGeneration ||
        _publishedArtistAlbumGeneration == generation) {
      return;
    }
    _publishedArtistAlbumGeneration = generation;
    artistAlbumVersion.value++;
  }

  void replaceFolders(List<AudioFolder> refreshedFolders) {
    _invalidateAggregatedRootFolders();
    final included = _includedRefreshedFolders(refreshedFolders);
    if (folders.isEmpty) {
      folders = included;
      _buildCollections();
      return;
    }
    final merged = _mergeRefreshedFolders(included);
    folders = merged.folders;
    if (merged.collectionsChanged || merged.pageOrderChanged) {
      _buildCollections();
    } else {
      log.library.debug(
        'legacy',
        '[perf] library collections rebuild=skipped '
            'collectionMetadataOnly=true',
      );
    }
  }

  List<AudioFolder> _includedRefreshedFolders(
    List<AudioFolder> refreshedFolders,
  ) {
    final excluded = AppPreference.instance.excludedFolderPaths;
    final excludedKeys = _folderPathKeySet(excluded);
    if (excludedKeys.isEmpty) return refreshedFolders;
    return refreshedFolders
        .where((folder) {
          final key = folder._pathLookupKey;
          return key.isEmpty || !excludedKeys.contains(key);
        })
        .toList(growable: false);
  }

  Map<String, AudioFolder> _folderIndexByPath(List<AudioFolder> source) {
    final existingFolders = <String, AudioFolder>{};
    for (final folder in source) {
      existingFolders[folder._pathLookupKey] = folder;
    }
    return existingFolders;
  }

  Map<String, Audio> _fallbackAudioMap() {
    final fallbackAudios = <String, Audio>{};
    for (final folder in folders) {
      for (final audio in folder.audios) {
        fallbackAudios[_audioPathLookupKey(audio.path)] = audio;
      }
    }
    return fallbackAudios;
  }

  ({List<AudioFolder> folders, bool collectionsChanged, bool pageOrderChanged})
  _mergeRefreshedFolders(List<AudioFolder> includedRefreshedFolders) {
    final existingFolders = _folderIndexByPath(folders);
    var collectionsChanged = includedRefreshedFolders.length != folders.length;
    var pageOrderChanged = false;
    final mergedFolders = <AudioFolder>[];
    Map<String, Audio>? fallbackAudios;
    var fallbackAudiosBuilt = false;
    Audio? resolveExistingAudio(String key) {
      final indexed = _audioByPath[key];
      if (indexed != null || _audioByPath.isNotEmpty) return indexed;
      if (!fallbackAudiosBuilt) {
        fallbackAudiosBuilt = true;
        fallbackAudios = _fallbackAudioMap();
      }
      return fallbackAudios![key];
    }

    for (
      var folderIndex = 0;
      folderIndex < includedRefreshedFolders.length;
      folderIndex++
    ) {
      final refreshedFolder = includedRefreshedFolders[folderIndex];
      final merged = _mergeOneRefreshedFolder(
        refreshedFolder: refreshedFolder,
        existingFolder: existingFolders[refreshedFolder._pathLookupKey],
        folderIndex: folderIndex,
        resolveExistingAudio: resolveExistingAudio,
      );
      if (merged.collectionsChanged) collectionsChanged = true;
      if (merged.pageOrderChanged) pageOrderChanged = true;
      mergedFolders.add(merged.folder);
    }
    if (_audioByPath.isEmpty && fallbackAudiosBuilt) {
      _audioByPath.addAll(fallbackAudios!);
    }
    return (
      folders: mergedFolders,
      collectionsChanged: collectionsChanged,
      pageOrderChanged: pageOrderChanged,
    );
  }

  ({AudioFolder folder, bool collectionsChanged, bool pageOrderChanged})
  _mergeOneRefreshedFolder({
    required AudioFolder refreshedFolder,
    required AudioFolder? existingFolder,
    required int folderIndex,
    required Audio? Function(String key) resolveExistingAudio,
  }) {
    var collectionsChanged =
        existingFolder == null ||
        folderIndex >= folders.length ||
        folders[folderIndex]._pathLookupKey != refreshedFolder._pathLookupKey;
    final existingAudios = existingFolder?.audios;
    if (existingAudios == null ||
        existingAudios.length != refreshedFolder.audios.length) {
      collectionsChanged = true;
    }
    final mergedAudios = _mergeRefreshedAudioList(
      refreshedAudios: refreshedFolder.audios,
      existingAudios: existingAudios,
      resolveExistingAudio: resolveExistingAudio,
    );
    if (mergedAudios.collectionsChanged) collectionsChanged = true;
    final folder = existingFolder ?? refreshedFolder;
    folder
      ..audios = mergedAudios.audios
      ..path = refreshedFolder.path
      ..modified = refreshedFolder.modified
      ..latest = refreshedFolder.latest;
    return (
      folder: folder,
      collectionsChanged: collectionsChanged,
      pageOrderChanged: mergedAudios.pageOrderChanged,
    );
  }

  List<Audio> _copyMergedAudios({
    required List<Audio>? mergedAudios,
    required List<Audio> refreshedAudios,
    required List<Audio>? existingAudios,
  }) {
    if (mergedAudios != null) return mergedAudios;
    if (refreshedAudios.isEmpty) return <Audio>[];
    final result = List<Audio>.filled(
      refreshedAudios.length,
      refreshedAudios.first,
      growable: false,
    );
    if (existingAudios == null) return result;
    final copyCount = existingAudios.length < result.length
        ? existingAudios.length
        : result.length;
    for (var index = 0; index < copyCount; index++) {
      result[index] = existingAudios[index];
    }
    return result;
  }

  ({
    bool collectionsChanged,
    bool pageOrderChanged,
    bool canReuseExistingAudios,
  })
  _applyExistingAudioToMerge({
    required Audio existing,
    required Audio refreshedAudio,
    required String refreshedPathKey,
    required int audioIndex,
    required List<Audio>? existingAudios,
    required bool canReuseExistingAudios,
  }) {
    final metadataMatches = existing._metadataMatches(refreshedAudio);
    final sameAudioSlot =
        existingAudios != null &&
        audioIndex < existingAudios.length &&
        existingAudios[audioIndex]._pathLookupKey == refreshedPathKey;
    final collectionMetadataMatches = existing._collectionMetadataMatches(
      refreshedAudio,
    );
    final pageOrderFieldsMatch =
        existing.title == refreshedAudio.title &&
        existing.artist == refreshedAudio.artist &&
        existing.album == refreshedAudio.album &&
        existing.created == refreshedAudio.created &&
        existing.modified == refreshedAudio.modified;
    if (!metadataMatches) {
      if (existing.path != refreshedAudio.path) {
        refreshedAudio._pathLookupKeyCache = refreshedPathKey;
      }
      existing._replaceMetadataFrom(refreshedAudio);
    }
    return (
      collectionsChanged: !sameAudioSlot || !collectionMetadataMatches,
      pageOrderChanged: !pageOrderFieldsMatch,
      canReuseExistingAudios: canReuseExistingAudios && sameAudioSlot,
    );
  }

  _AudioSlotMerge _mergeOneRefreshedAudioSlot({
    required Audio refreshedAudio,
    required int audioIndex,
    required List<Audio> refreshedAudios,
    required List<Audio>? existingAudios,
    required List<Audio>? mergedAudios,
    required bool canReuseExistingAudios,
    required Audio? Function(String key) resolveExistingAudio,
  }) {
    final refreshedPathKey = _audioPathLookupKey(refreshedAudio.path);
    final existing = resolveExistingAudio(refreshedPathKey);
    if (existing == null) {
      mergedAudios = _copyMergedAudios(
        mergedAudios: mergedAudios,
        refreshedAudios: refreshedAudios,
        existingAudios: existingAudios,
      );
      refreshedAudio._pathLookupKeyCache = refreshedPathKey;
      mergedAudios[audioIndex] = refreshedAudio;
      return (
        mergedAudios: mergedAudios,
        collectionsChanged: true,
        pageOrderChanged: false,
        canReuseExistingAudios: false,
      );
    }
    final applied = _applyExistingAudioToMerge(
      existing: existing,
      refreshedAudio: refreshedAudio,
      refreshedPathKey: refreshedPathKey,
      audioIndex: audioIndex,
      existingAudios: existingAudios,
      canReuseExistingAudios: canReuseExistingAudios,
    );
    if (!applied.canReuseExistingAudios) {
      mergedAudios = _copyMergedAudios(
        mergedAudios: mergedAudios,
        refreshedAudios: refreshedAudios,
        existingAudios: existingAudios,
      );
      mergedAudios[audioIndex] = existing;
    }
    return (
      mergedAudios: mergedAudios,
      collectionsChanged: applied.collectionsChanged,
      pageOrderChanged: applied.pageOrderChanged,
      canReuseExistingAudios: applied.canReuseExistingAudios,
    );
  }

  ({List<Audio> audios, bool collectionsChanged, bool pageOrderChanged})
  _mergeRefreshedAudioList({
    required List<Audio> refreshedAudios,
    required List<Audio>? existingAudios,
    required Audio? Function(String key) resolveExistingAudio,
  }) {
    var collectionsChanged = false;
    var pageOrderChanged = false;
    var canReuseExistingAudios =
        existingAudios != null &&
        existingAudios.length == refreshedAudios.length;
    List<Audio>? mergedAudios;
    for (
      var audioIndex = 0;
      audioIndex < refreshedAudios.length;
      audioIndex++
    ) {
      final slot = _mergeOneRefreshedAudioSlot(
        refreshedAudio: refreshedAudios[audioIndex],
        audioIndex: audioIndex,
        refreshedAudios: refreshedAudios,
        existingAudios: existingAudios,
        mergedAudios: mergedAudios,
        canReuseExistingAudios: canReuseExistingAudios,
        resolveExistingAudio: resolveExistingAudio,
      );
      mergedAudios = slot.mergedAudios;
      canReuseExistingAudios = slot.canReuseExistingAudios;
      if (slot.collectionsChanged) collectionsChanged = true;
      if (slot.pageOrderChanged) pageOrderChanged = true;
    }
    if (!canReuseExistingAudios) {
      mergedAudios = _copyMergedAudios(
        mergedAudios: mergedAudios,
        refreshedAudios: refreshedAudios,
        existingAudios: existingAudios,
      );
    }
    return (
      audios: canReuseExistingAudios ? existingAudios! : mergedAudios!,
      collectionsChanged: collectionsChanged,
      pageOrderChanged: pageOrderChanged,
    );
  }

  Audio? audioByPath(String path) {
    final key = _audioPathLookupKey(path);
    if (key.isEmpty) return null;
    return _audioByPath[key];
  }

  void updateAudiosPageIndexes(List<Audio> audios) {
    for (var index = 0; index < audios.length; index++) {
      audios[index]._audiosPageIndex = index;
    }
  }

  int? audiosPageIndexForPath(String path) {
    final index = audioByPath(path)?._audiosPageIndex ?? -1;
    return index >= 0 ? index : null;
  }

  @override
  String toString() {
    return folders.toString();
  }

  /// 注册一个小封面字节缓存到追踪队列，超出上限时逐出最旧的。
  void _registerSmallCoverBytes(Audio audio) {
    _coverCachePaths.add(audio.path);
    _smallCoverOrder.remove(audio.path);
    _smallCoverOrder.add(audio.path);
    while (_smallCoverOrder.length > _maxCachedSmallCovers) {
      final oldest = _smallCoverOrder.first;
      _smallCoverOrder.remove(oldest);
      // 在 audioCollection 中找到对应 Audio 并逐出
      final evictedAudio = audioByPath(oldest);
      evictedAudio?._smallCoverBytes = null;
      evictedAudio?._unregisterCoverCacheIfEmpty();
    }
  }

  void _registerCoverCache(Audio audio) {
    _coverCachePaths.add(audio.path);
  }

  void _retainCollectionThumbnail(
    Object owner,
    int size,
    void Function() release,
  ) {
    final key = (owner, size);
    _collectionThumbnailRetention.remove(key);
    _collectionThumbnailRetention[key] = release;
    trimCollectionThumbnailRetention(_maxRetainedCollectionThumbnails);
  }

  void _touchCollectionThumbnail(Object owner, int size) {
    final key = (owner, size);
    final release = _collectionThumbnailRetention.remove(key);
    if (release != null) _collectionThumbnailRetention[key] = release;
  }

  void _forgetCollectionThumbnails(Object owner) {
    final keys = _collectionThumbnailRetention.keys
        .where((key) => identical(key.$1, owner))
        .toList(growable: false);
    for (final key in keys) {
      _collectionThumbnailRetention.remove(key);
    }
  }

  void trimCollectionThumbnailRetention(int keepEntries) {
    while (_collectionThumbnailRetention.length > keepEntries) {
      final oldest = _collectionThumbnailRetention.keys.first;
      final release = _collectionThumbnailRetention.remove(oldest);
      release?.call();
    }
  }

  /// 当前正在播放的曲目路径，没有播放时为空。
  String? get currentPlayingPath =>
      PlayService.existingPlaybackService?.nowPlaying?.path;

  /// 只清理一段时间内未被访问过的"冷"封面，保护当前播放歌曲
  void evictStaleCoverBytes() {
    final now = DateTime.now().millisecondsSinceEpoch;
    const coldMs = 2 * 60 * 1000;
    final playingPath = PlayService.existingPlaybackService?.nowPlaying?.path;
    int evicted = 0;
    final activePaths = List<String>.from(_coverCachePaths);
    for (final path in activePaths) {
      final audio = audioByPath(path);
      if (audio == null) {
        _coverCachePaths.remove(path);
        continue;
      }
      if (audio._coverImage?.target == null &&
          audio._mediumCoverImage?.target == null &&
          audio._largeCoverImage?.target == null &&
          audio._smallCoverBytes == null) {
        CoverImageCache.instance.evictPath(audio.filePath);
        _coverCachePaths.remove(path);
        continue;
      }
      if (audio.path == playingPath) continue;
      if (now - audio._coverLastAccessMs < coldMs) continue;
      if (audio._releaseRetainedCoverCache()) evicted++;
    }
    if (evicted > 0) {
      log.memory.debug('legacy', '[mem] evicted $evicted cold cover caches');
    }
  }

  /// 释放除当前播放曲目外的所有封面缓存。
  void evictAllCoversExcept(
    String? playingPathOrFilePath, {
    bool includeCollectionCovers = false,
  }) {
    int evicted = 0;
    final playingAudio = playingPathOrFilePath == null
        ? null
        : audioByPath(playingPathOrFilePath);
    final playingPath = playingAudio?.path ?? playingPathOrFilePath;
    final playingFilePath = playingAudio?.filePath ?? playingPathOrFilePath;
    final activePaths = List<String>.from(_coverCachePaths);
    for (final path in activePaths) {
      if (path == playingPath) continue;
      final audio = audioByPath(path);
      if (audio != null) {
        if (audio.evictCoverCache()) evicted++;
      } else {
        CoverImageCache.instance.evictPath(path);
      }
      _smallCoverOrder.remove(path);
      _coverCachePaths.remove(path);
    }
    if (includeCollectionCovers) {
      for (final artist in artistCollection.values) {
        final path = artist.primaryPath;
        if (playingFilePath != null && path == playingFilePath) continue;
        if (artist.evictPictureCache()) evicted++;
        if (path != null) CoverImageCache.instance.evictPath(path);
      }
      for (final album in albumCollection.values) {
        final path = album.primaryPath;
        if (playingFilePath != null && path == playingFilePath) continue;
        if (album.evictCoverCache()) evicted++;
        if (path != null) CoverImageCache.instance.evictPath(path);
      }
    }
    if (evicted > 0) {
      log.memory.debug(
        'legacy',
        '[mem] evicted $evicted retained covers',
      );
    }
  }

  /// 同步读取已解析的目录封面；尚未解析时返回 null。
  FolderCoverFile? cachedFolderCoverFile(
    String directory, {
    String? sourcePath,
  }) {
    final directoryKey = _audioPathLookupKey(directory);
    if (_folderCoverFiles.containsKey(directoryKey)) {
      final common = _folderCoverFiles.remove(directoryKey);
      _folderCoverFiles[directoryKey] = common;
      if (common != null) return common;
    }
    final key = _folderCoverLookupKey(directory, sourcePath);
    return _touchFolderCoverCandidates(key)?.firstOrNull;
  }

  /// 解析目录下的封面图片；同一音源的并发请求合并为一次扫描。
  Future<FolderCoverFile?> resolveFolderCoverFile(
    String directory, {
    String? sourcePath,
  }) async {
    final candidates = await resolveFolderCoverCandidates(
      directory,
      sourcePath: sourcePath,
    );
    return candidates.firstOrNull;
  }

  /// 解析目录下可用的全部封面候选，按通用名、同名图、扫描子目录排序。
  ///
  /// 同目录的目录项清单只枚举一次；每首歌按自己的音源文件名从清单中挑选
  /// 候选，调用方可以在前一个候选读取或解码失败时继续尝试下一个。
  Future<List<FolderCoverFile>> resolveFolderCoverCandidates(
    String directory, {
    String? sourcePath,
  }) async {
    final key = _folderCoverLookupKey(directory, sourcePath);
    final cached = _touchFolderCoverCandidates(key);
    if (cached != null) return cached;
    final pending = _folderCoverPending[key];
    if (pending != null) return pending;

    final directoryKey = _audioPathLookupKey(directory);
    final generation = _folderCoverLookupGeneration;
    final future = _resolveFolderCoverCandidatesUncached(
      directory,
      sourcePath,
    );
    _folderCoverPending[key] = future;
    try {
      final resolved = await future;
      if (generation == _folderCoverLookupGeneration) {
        final first = resolved.firstOrNull;
        if (first != null && _isCommonCoverName(first.path)) {
          _storeFolderCoverFile(directoryKey, first);
        } else if (!_folderCoverFiles.containsKey(directoryKey)) {
          // 记录"该目录没有通用封面"，避免同目录其他曲目重复扫描。
          _storeFolderCoverFile(directoryKey, null);
        }
        _storeFolderCoverCandidates(key, resolved);
      }
      return resolved;
    } finally {
      if (identical(_folderCoverPending[key], future)) {
        _folderCoverPending.remove(key);
      }
    }
  }

  /// 返回音频所在目录的全部图片候选，按封面、封底、碟片、内页、其他排序。
  ///
  /// 根目录中的图片与 `jacket` / `scans` 子目录中的图片都参与枚举，结果按
  /// 目录缓存：目录修改时间变化或缓存超过 [_folderArtworkCacheTtl] 时重扫。
  /// 目录不可读、stat 失败或路径为空时返回空列表，不向界面抛出异常。
  Future<List<FolderCoverFile>> folderArtworkFiles(Audio audio) async {
    final filePath = audio.filePath;
    if (filePath.isEmpty) {
      log.app.debug(
        'legacy',
        '[cover] skipped folder artwork lookup for an empty audio path',
      );
      return const <FolderCoverFile>[];
    }
    final String directory;
    try {
      directory = File(filePath).parent.path;
    } catch (error, trace) {
      log.app.debug(
        'legacy',
        '[cover] folder artwork directory resolution failed for $filePath: '
        '$error',
        stackTrace: trace,
      );
      return const <FolderCoverFile>[];
    }

    final key = _audioPathLookupKey(directory);
    final stamp = await _folderArtworkDirectoryStamp(directory);
    final cached = _folderArtworkFiles.remove(key);
    if (cached != null) {
      _folderArtworkFiles[key] = cached;
      final fresh =
          cached.directoryStamp == stamp &&
          DateTime.now().difference(cached.resolvedAt) <
              _folderArtworkCacheTtl;
      if (fresh) return cached.files;
      _folderArtworkFiles.remove(key);
    }

    final pending = _folderArtworkPending[key];
    if (pending != null) return pending;

    final generation = _folderCoverLookupGeneration;
    final future = _resolveFolderArtworkFilesUncached(
      directory,
      forceRefresh: true,
    );
    _folderArtworkPending[key] = future;
    try {
      final resolved = await future;
      if (generation == _folderCoverLookupGeneration) {
        _folderArtworkFiles.remove(key);
        _folderArtworkFiles[key] = _FolderArtworkEntry(
          files: resolved,
          directoryStamp: stamp,
          resolvedAt: DateTime.now(),
        );
        while (_folderArtworkFiles.length > _maxFolderCoverLookups) {
          _folderArtworkFiles.remove(_folderArtworkFiles.keys.first);
        }
      }
      return resolved;
    } finally {
      if (identical(_folderArtworkPending[key], future)) {
        _folderArtworkPending.remove(key);
      }
    }
  }

  Future<int> _folderArtworkDirectoryStamp(String directory) async {
    try {
      final stat = await Directory(directory).stat();
      if (stat.type == FileSystemEntityType.notFound) return 0;
      return stat.modified.millisecondsSinceEpoch ~/ 1000;
    } catch (error, trace) {
      log.app.debug(
        'legacy',
        '[cover] failed to stat folder artwork directory $directory: $error',
        stackTrace: trace,
      );
      return 0;
    }
  }

  Future<List<FolderCoverFile>> _resolveFolderArtworkFilesUncached(
    String directory, {
    bool forceRefresh = false,
  }) async {
    final listing = await _folderCoverDirectory(
      directory,
      forceRefresh: forceRefresh,
    );
    final candidates = <File>[];
    final seen = <String>{};

    void add(File file) {
      if (seen.add(file.path.toLowerCase())) candidates.add(file);
    }

    for (final file in listing.files.values) {
      final name = p.basename(file.path).toLowerCase();
      if (_isFolderCoverImageName(name)) add(file);
    }
    for (final directoryName in folderCoverSubdirectoryNames) {
      final subdirectory = listing.subdirectoryFiles[directoryName];
      if (subdirectory == null) continue;
      for (final file in subdirectory.values) add(file);
    }

    candidates.sort(_compareFolderArtworkFiles);
    final result = <FolderCoverFile>[];
    for (final file in candidates) {
      try {
        final stat = await file.stat();
        if (stat.type == FileSystemEntityType.notFound) continue;
        result.add((
          path: file.path,
          modified: stat.modified.millisecondsSinceEpoch ~/ 1000,
        ));
      } catch (error, trace) {
        log.app.debug(
          'legacy',
          '[cover] failed to stat folder artwork ${file.path}: $error',
          stackTrace: trace,
        );
      }
    }
    return List<FolderCoverFile>.unmodifiable(result);
  }

  Future<List<FolderCoverFile>> _resolveFolderCoverCandidatesUncached(
    String directory,
    String? sourcePath,
  ) async {
    final listing = await _folderCoverDirectory(directory);
    return _statFolderCoverCandidates(listing, sourcePath: sourcePath);
  }

  /// 按目录共享目录项清单；并发请求复用同一个 future，串行请求复用已完成结果。
  ///
  /// [forceRefresh] 为真时丢弃已有清单并重新枚举，供多图扫描按目录 mtime
  /// 与 TTL 发现新增或删除的图片。
  Future<_FolderCoverDirectory> _folderCoverDirectory(
    String directory, {
    bool forceRefresh = false,
  }) {
    final key = _audioPathLookupKey(directory);
    if (forceRefresh) {
      _folderCoverDirectories.remove(key);
    }
    final existing = _folderCoverDirectories.remove(key);
    if (existing != null) {
      _folderCoverDirectories[key] = existing;
      return existing;
    }
    folderCoverDirectoryScanCount++;
    final generation = _folderCoverLookupGeneration;
    final future = _scanFolderCoverDirectory(directory);
    _folderCoverDirectories[key] = future;
    while (_folderCoverDirectories.length > _maxFolderCoverLookups) {
      _folderCoverDirectories.remove(_folderCoverDirectories.keys.first);
    }
    // 刷新或释放后丢弃过期的清单，避免覆盖新一轮缓存。
    unawaited(
      future.whenComplete(() {
        if (generation != _folderCoverLookupGeneration &&
            identical(_folderCoverDirectories[key], future)) {
          _folderCoverDirectories.remove(key);
        }
      }),
    );
    return future;
  }

  List<FolderCoverFile>? _touchFolderCoverCandidates(String key) {
    final cached = _folderCoverCandidates.remove(key);
    if (cached == null) return null;
    _folderCoverCandidates[key] = cached;
    return cached;
  }

  void _storeFolderCoverCandidates(String key, List<FolderCoverFile> value) {
    _folderCoverCandidates.remove(key);
    _folderCoverCandidates[key] = value;
    while (_folderCoverCandidates.length > _maxFolderCoverLookups) {
      _folderCoverCandidates.remove(_folderCoverCandidates.keys.first);
    }
  }

  void _storeFolderCoverFile(String key, FolderCoverFile? value) {
    _folderCoverFiles.remove(key);
    _folderCoverFiles[key] = value;
    while (_folderCoverFiles.length > _maxFolderCoverLookups) {
      _folderCoverFiles.remove(_folderCoverFiles.keys.first);
    }
  }

  /// 完全释放数据库资源
  void dispose() {
    _collectionGeneration++;
    _preparedAudiosPage = null;
    _preparedArtistsPage = null;
    _preparedAlbumsPage = null;
    _pageSnapshotCoordinator.reset();
    trimCollectionThumbnailRetention(0);
    _smallCoverOrder.clear();
    _coverCachePaths.clear();
    _folderCoverLookupGeneration++;
    _folderCoverFiles.clear();
    _folderCoverCandidates.clear();
    _folderCoverDirectories.clear();
    _folderCoverPending.clear();
    _folderArtworkFiles.clear();
    _folderArtworkPending.clear();
    folderCoverDirectoryScanCount = 0;
    _invalidateAggregatedRootFolders();
    _audioByPath.clear();
    audioCollection.clear();
    artistCollection.clear();
    albumCollection.clear();
    folders.clear();
  }

  void _invalidateAggregatedRootFolders() {
    _aggregatedRootFoldersCache = null;
    _aggregatedRootFoldersSource = null;
    _aggregatedRootFoldersSourceLength = -1;
    _aggregatedRootFoldersUserPaths = const <String>[];
  }

  bool _canReuseAggregatedRootFolders(
    List<String> userFolders,
    Map<String, String> folderAliases,
  ) {
    final cached = _aggregatedRootFoldersCache;
    if (cached == null ||
        !identical(_aggregatedRootFoldersSource, folders) ||
        _aggregatedRootFoldersSourceLength != folders.length ||
        !listEquals(_aggregatedRootFoldersUserPaths, userFolders)) {
      return false;
    }
    for (final folder in cached) {
      if (folder.alias != folderAliases[folder._pathLookupKey]) return false;
    }
    return true;
  }

  List<AudioFolder> _cacheAggregatedRootFolders(
    List<AudioFolder> result,
    List<String> userFolders,
  ) {
    final cached = List<AudioFolder>.unmodifiable(result);
    _aggregatedRootFoldersCache = cached;
    _aggregatedRootFoldersSource = folders;
    _aggregatedRootFoldersSourceLength = folders.length;
    _aggregatedRootFoldersUserPaths = List<String>.unmodifiable(userFolders);
    return List<AudioFolder>.of(cached);
  }

  /// 只返回用户手动添加的根文件夹，每项聚合该根下所有子文件夹的音频。
  static List<AudioFolder> aggregatedRootFolders() {
    final library = instance;
    final userFolders = AppPreference.instance.userFolders;
    final folderAliases = AppPreference.instance.folderAliases;
    if (library._canReuseAggregatedRootFolders(userFolders, folderAliases)) {
      return List<AudioFolder>.of(library._aggregatedRootFoldersCache!);
    }
    if (library.folders.isEmpty) {
      final result = userFolders
          .map((folder) => AudioFolder([], folder, 0, 0, _aliasFor(folder)))
          .toList();
      return library._cacheAggregatedRootFolders(result, userFolders);
    }
    return library._buildAggregatedRootFolders(userFolders);
  }

  List<({String path, String key})> _inferAggregatedRoots() {
    final keys = folders
        .map((folder) => folder._pathLookupKey)
        .toList(growable: false);
    final keySet = keys.toSet();
    final roots = <int>[];
    for (var i = 0; i < keys.length; i++) {
      if (!_keyHasAncestor(keys[i], keySet)) roots.add(i);
    }
    return [for (final i in roots) (path: folders[i].path, key: keys[i])];
  }

  bool _keyHasAncestor(String key, Set<String> keySet) {
    var ancestor = key;
    while (true) {
      final separator = ancestor.lastIndexOf('/');
      if (separator <= 0) return false;
      ancestor = ancestor.substring(0, separator);
      if (keySet.contains(ancestor)) return true;
    }
  }

  List<AudioFolder> _buildAggregatedRootFolders(List<String> userFolders) {
    final targetRoots = userFolders.isNotEmpty
        ? [
            for (final path in userFolders)
              (path: path, key: pendingFolderKey(path)),
          ]
        : _inferAggregatedRoots();
    if (targetRoots.isEmpty) {
      return _cacheAggregatedRootFolders(
        List<AudioFolder>.of(folders),
        userFolders,
      );
    }
    final grouped = _groupFoldersByTargetRoots(targetRoots);
    final result = <AudioFolder>[
      for (var i = 0; i < targetRoots.length; i++)
        _aggregatedFolderForRoot(i, targetRoots, grouped),
    ];
    return _cacheAggregatedRootFolders(result, userFolders);
  }

  ({
    List<AudioFolder?> matchingFolders,
    List<List<AudioFolder>> sourceFolders,
    List<int> audioCounts,
  })
  _groupFoldersByTargetRoots(List<({String path, String key})> targetRoots) {
    final rootIndexes = <String, List<int>>{};
    for (var i = 0; i < targetRoots.length; i++) {
      rootIndexes.putIfAbsent(targetRoots[i].key, () => <int>[]).add(i);
    }
    final matchingFolders = List<AudioFolder?>.filled(targetRoots.length, null);
    final sourceFolders = List<List<AudioFolder>>.generate(
      targetRoots.length,
      (_) => <AudioFolder>[],
    );
    final audioCounts = List<int>.filled(targetRoots.length, 0);
    for (final folder in folders) {
      _assignFolderToRoots(
        folder,
        rootIndexes,
        matchingFolders,
        sourceFolders,
        audioCounts,
      );
    }
    return (
      matchingFolders: matchingFolders,
      sourceFolders: sourceFolders,
      audioCounts: audioCounts,
    );
  }

  void _recordFolderAgainstRoots(
    AudioFolder folder,
    List<int>? indexes,
    List<AudioFolder?> matchingFolders,
    List<List<AudioFolder>> sourceFolders,
    List<int> audioCounts, {
    required bool isExact,
  }) {
    if (indexes == null) return;
    for (final index in indexes) {
      sourceFolders[index].add(folder);
      audioCounts[index] += folder.audios.length;
      if (isExact) matchingFolders[index] = folder;
    }
  }

  void _assignFolderToRoots(
    AudioFolder folder,
    Map<String, List<int>> rootIndexes,
    List<AudioFolder?> matchingFolders,
    List<List<AudioFolder>> sourceFolders,
    List<int> audioCounts,
  ) {
    final folderKey = folder._pathLookupKey;
    var ancestor = folderKey;
    while (true) {
      _recordFolderAgainstRoots(
        folder,
        rootIndexes[ancestor],
        matchingFolders,
        sourceFolders,
        audioCounts,
        isExact: ancestor == folderKey,
      );
      final separator = ancestor.lastIndexOf('/');
      if (separator <= 0) break;
      ancestor = ancestor.substring(0, separator);
    }
  }

  AudioFolder _aggregatedFolderForRoot(
    int rootIndex,
    List<({String path, String key})> targetRoots,
    ({
      List<AudioFolder?> matchingFolders,
      List<List<AudioFolder>> sourceFolders,
      List<int> audioCounts,
    })
    grouped,
  ) {
    final matchingFolder = grouped.matchingFolders[rootIndex];
    final rootPath = targetRoots[rootIndex].path;
    final resolvedPath = matchingFolder?.path ?? rootPath;
    return AudioFolder(
      _aggregateAudiosForRoot(
        grouped.sourceFolders[rootIndex],
        grouped.audioCounts[rootIndex],
      ),
      resolvedPath,
      matchingFolder?.modified ?? 0,
      matchingFolder?.latest ?? 0,
      _aliasFor(resolvedPath),
    );
  }

  List<Audio> _aggregateAudiosForRoot(
    List<AudioFolder> sources,
    int audioCount,
  ) {
    if (audioCount == 0) return <Audio>[];
    AudioFolder? onlyNonEmptySource;
    for (final source in sources) {
      if (source.audios.isEmpty) continue;
      if (onlyNonEmptySource != null) {
        onlyNonEmptySource = null;
        break;
      }
      onlyNonEmptySource = source;
    }
    if (onlyNonEmptySource != null) return onlyNonEmptySource.audios;
    final firstAudio = sources
        .firstWhere((source) => source.audios.isNotEmpty)
        .audios
        .first;
    final result = List<Audio>.filled(audioCount, firstAudio, growable: false);
    var offset = 0;
    for (final source in sources) {
      final audios = source.audios;
      result.setRange(offset, offset + audios.length, audios);
      offset += audios.length;
    }
    return result;
  }

  static String? _aliasFor(String path) =>
      AppPreference.instance.folderAliases[pendingFolderKey(path)];
}

class AudioFolder {
  String _path;
  String? _pathLookupKeyCache;
  List<Audio> _audios;

  /// 任何写入入口都剔除被同目录虚拟轨覆盖的整轨条目。
  List<Audio> get audios => _audios;
  set audios(List<Audio> value) {
    _audios = _dropContainerTracksShadowedByVirtualTracks(value);
  }

  /// absolute path
  String get path => _path;
  set path(String value) {
    if (_path == value) return;
    _path = value;
    _pathLookupKeyCache = null;
  }

  String get _pathLookupKey => _pathLookupKeyCache ??= pendingFolderKey(_path);

  /// secs since UNIX EPOCH
  int modified;

  /// secs since UNIX EPOCH
  int latest;

  /// 用户设置的别名（来自 AppPreference.folderAliases，不写入索引）
  String? alias;

  AudioFolder(
    List<Audio> audios,
    String path,
    this.modified,
    this.latest, [
    this.alias,
  ]) : _audios = _dropContainerTracksShadowedByVirtualTracks(audios),
       _path = path;

  /// 展示名：别名优先，否则目录名
  String get displayName => alias ?? p.basename(path);

  factory AudioFolder.fromMap(Map<String, dynamic> map, List<Audio> audios) =>
      AudioFolder(
        audios,
        map['path'] ?? '',
        map['modified'] ?? 0,
        map['latest'] ?? 0,
      );

  @override
  String toString() {
    return {
      'audios': audios.toString(),
      'path': path,
      'modified': DateTime.fromMillisecondsSinceEpoch(
        modified * 1000,
      ).toString(),
    }.toString();
  }
}

/// 搜索文本的三个归一化视图：去空白小写文本、拼音首字母、完整拼音。
class _SearchTextCache {
  const _SearchTextCache(this.normalized, this.initials, this.pinyin);

  factory _SearchTextCache.of(String value) {
    if (value.isEmpty) return const _SearchTextCache('', '', '');
    final simplified = normalizeSearchText(value);
    return _SearchTextCache(
      simplified,
      simplified.getPinyinInitials().toLowerCase(),
      simplified.getPinyin().toLowerCase(),
    );
  }

  final String normalized;
  final String initials;
  final String pinyin;

  bool matches(String query) {
    if (query.isEmpty) return false;
    return normalized.contains(query) ||
        initials.contains(query) ||
        pinyin.contains(query);
  }
}

class Audio {
  int _libraryIndex = -1;
  int _audiosPageIndex = -1;
  String? _pathLookupKeyCache;
  String? _cueSegmentCachePath;
  CueSegmentPath? _cueSegmentCache;
  String title;

  /// 从音乐标签中读取的艺术家字符串，可能包含多个艺术家，以“、”，“/”等分隔。
  String artist;

  /// 分割[artist]得到的结果
  List<String> splitedArtists;

  String album;

  String? albumArtist;

  List<String> splitedAlbumArtists;

  /// 0: 没有track
  int track;

  /// 0 or null: no disc number
  int? disc;

  /// audio's duration in secs
  int duration;

  /// kbps
  int? bitrate;

  int? sampleRate;

  /// PCM 位深；无标签或流式来源为 null。
  int? bitDepth;

  /// absolute path
  String path;

  /// secs since UNIX EPOCH
  int modified;

  /// secs since UNIX EPOCH
  int created;

  /// 标签来源（Lofty、Windows、null）
  String? by;

  /// 播放次数（从 library.sqlite 读取/写入）
  int playCount;

  /// 虚拟轨（CUE/SACD）的本地覆盖标签；实体文件为 null。
  ///
  /// [TrackOverride] 中超出 [Audio] 字段的标签（流派、年份、作曲等）只在这里
  /// 保留，供详情页展示与再次编辑。
  TrackOverride? virtualOverride;

  String? _searchNorm;
  String? _searchPinyin;
  _SearchTextCache? _searchAlbum;
  _SearchTextCache? _searchArtist;

  /// 缓存 ImageProvider 实例，避免每次创建新实例导致 Flutter ImageCache 失效
  /// 使用 WeakReference 让 CoverImageCache 的 LRU 驱逐后能被 GC 回收
  WeakReference<ImageProvider>? _coverImage;
  WeakReference<ImageProvider>? _mediumCoverImage;
  WeakReference<ImageProvider>? _largeCoverImage;

  /// 小封面原始字节（48×48 PNG）：
  /// 列表 tile 同步检查此字段，已缓存则直接用 Image.memory 渲染，
  /// 不走 FutureBuilder，彻底避免闪烁。
  Uint8List? _smallCoverBytes;

  /// 上一次封面被访问的时间戳，用于冷数据回收
  int _coverLastAccessMs = 0;
  int _coverCacheGeneration = 0;

  void _touchCoverAccess() {
    _coverLastAccessMs = DateTime.now().millisecondsSinceEpoch;
  }

  /// 按当前设置拆分艺术家，白名单与别名一并生效
  static List<String> _splitArtistNames(String raw) {
    return AppSettings.instance.splitArtistNames(raw);
  }

  Audio(
    this.title,
    this.artist,
    this.album,
    this.albumArtist,
    this.track,
    this.duration,
    this.bitrate,
    this.sampleRate,
    this.path,
    this.modified,
    this.created,
    this.by, {
    this.disc,
    this.playCount = 0,
    this.bitDepth,
  }) : splitedArtists = _splitArtistNames(artist),
       splitedAlbumArtists = _splitArtistNames(albumArtist ?? '');

  factory Audio._fromLoaded(
    String title,
    String artist,
    String album,
    String? albumArtist,
    int track,
    int duration,
    int? bitrate,
    int? sampleRate,
    String path,
    int modified,
    int created,
    String? by,
    _AudioLoadPool pool, {
    int? disc,
    int playCount = 0,
    int? bitDepth,
  }) {
    final pooledArtist = pool.text(artist);
    final pooledAlbumArtist = pool.optionalText(albumArtist);
    return Audio._withArtistLists(
      title,
      pooledArtist,
      pool.text(album),
      pooledAlbumArtist,
      track,
      duration,
      bitrate,
      sampleRate,
      path,
      modified,
      created,
      pool.optionalText(by),
      pool.artistList(pooledArtist),
      pool.artistList(pooledAlbumArtist ?? ''),
      disc: disc,
      playCount: playCount,
      bitDepth: bitDepth,
    ).._primeSearchCache(pool);
  }

  Audio._withArtistLists(
    this.title,
    this.artist,
    this.album,
    this.albumArtist,
    this.track,
    this.duration,
    this.bitrate,
    this.sampleRate,
    this.path,
    this.modified,
    this.created,
    this.by,
    this.splitedArtists,
    this.splitedAlbumArtists, {
    this.disc,
    this.playCount = 0,
    this.bitDepth,
  });

  String get _pathLookupKey =>
      _pathLookupKeyCache ??= _audioPathLookupKey(path);

  /// CUE / SACD 虚拟轨的段信息；普通曲目返回 null。
  CueSegmentPath? get cueSegment {
    if (_cueSegmentCachePath == path) return _cueSegmentCache;
    final parsed = parseCueSegmentPath(path);
    _cueSegmentCachePath = path;
    _cueSegmentCache = parsed;
    return parsed;
  }

  /// 是否为合成路径的虚拟轨（CUE 或 SACD）。
  bool get isVirtualTrack => cueSegment != null;

  bool get isCueTrack {
    final segment = cueSegment;
    return segment != null && segment.sacdArea == null;
  }

  bool get isSacdTrack => cueSegment?.sacdArea != null;

  /// 实际用于读取文件、封面、歌词的路径。
  String get filePath {
    final sourcePath = cueSegment?.sourcePath;
    return sourcePath == null || sourcePath.isEmpty ? path : sourcePath;
  }

  int get segmentStartMs => cueSegment?.startMs ?? 0;

  int get segmentEndMs => cueSegment?.endMs ?? 0;

  void _primeSearchCache(_AudioLoadPool pool) {
    final simplifiedTitle = normalizeSearchText(title);
    _searchNorm = pool.text(simplifiedTitle);
    _searchPinyin = pool.text(simplifiedTitle.getPinyinInitials().toLowerCase());
  }

  /// 把本地覆盖值合并到当前曲目；null 字段保留原值。
  void applyTrackOverride(TrackOverride override) {
    virtualOverride = override;
    title = override.title ?? title;
    artist = override.artist ?? artist;
    album = override.album ?? album;
    albumArtist = override.albumArtist ?? albumArtist;
    track = override.track ?? track;
    disc = override.disc ?? disc;
    splitedArtists = _splitArtistNames(artist);
    splitedAlbumArtists = _splitArtistNames(albumArtist ?? '');
    _invalidateSearchCache();
  }

  void _invalidateSearchCache() {
    _searchNorm = null;
    _searchPinyin = null;
    _searchAlbum = null;
    _searchArtist = null;
  }

  /// 标题的归一化文本（去空白、小写、转简体），供列表内筛选复用缓存。
  String get normalizedSearchTitle => _searchNorm ??= normalizeSearchText(title);

  /// 艺术家的归一化文本，供列表内筛选复用缓存。
  String get normalizedSearchArtist =>
      (_searchArtist ??= _SearchTextCache.of(artist)).normalized;

  /// 专辑的归一化文本，供列表内筛选复用缓存。
  String get normalizedSearchAlbum =>
      (_searchAlbum ??= _SearchTextCache.of(album)).normalized;

  bool matchesSearchQuery(String queryInLowerCase) {
    final norm = _searchNorm;
    if (norm == null) {
      final simplified = normalizeSearchText(title);
      _searchNorm = simplified;
      final pinyin = simplified.getPinyinInitials().toLowerCase();
      _searchPinyin = pinyin;
      return simplified.contains(queryInLowerCase) ||
          pinyin.contains(queryInLowerCase);
    }
    if (norm.contains(queryInLowerCase)) return true;
    final pinyin = _searchPinyin ??=
        normalizeSearchText(title).getPinyinInitials().toLowerCase();
    return pinyin.contains(queryInLowerCase);
  }

  /// 搜索命中等级：0 标题，1 专辑或艺术家，-1 未命中。
  /// 标题命中排在专辑/艺术家命中之前，调用方据此稳定排序。
  int searchMatchRank(String queryInLowerCase) {
    if (matchesSearchQuery(queryInLowerCase)) return 0;
    final albumCache = _searchAlbum ??= _SearchTextCache.of(album);
    if (albumCache.matches(queryInLowerCase)) return 1;
    final artistCache = _searchArtist ??= _SearchTextCache.of(artist);
    if (artistCache.matches(queryInLowerCase)) return 1;
    return -1;
  }

  void _replaceMetadataFrom(Audio other) {
    if (modified != other.modified) {
      evictCoverCacheIfPresent();
    }
    if (path != other.path) {
      _pathLookupKeyCache = other._pathLookupKeyCache;
      _cueSegmentCachePath = null;
      _cueSegmentCache = null;
    }
    final searchTextChanged =
        title != other.title ||
        artist != other.artist ||
        album != other.album;
    title = other.title;
    if (searchTextChanged) {
      _searchNorm = other._searchNorm;
      _searchPinyin = other._searchPinyin;
      _searchAlbum = other._searchAlbum;
      _searchArtist = other._searchArtist;
    }
    artist = other.artist;
    album = other.album;
    albumArtist = other.albumArtist;
    track = other.track;
    disc = other.disc;
    duration = other.duration;
    bitrate = other.bitrate;
    sampleRate = other.sampleRate;
    bitDepth = other.bitDepth;
    path = other.path;
    modified = other.modified;
    created = other.created;
    by = other.by;
    playCount = other.playCount;
    splitedArtists = other.splitedArtists;
    splitedAlbumArtists = other.splitedAlbumArtists;
  }

  bool _metadataMatches(Audio other) =>
      title == other.title &&
      artist == other.artist &&
      album == other.album &&
      albumArtist == other.albumArtist &&
      track == other.track &&
      disc == other.disc &&
      duration == other.duration &&
      bitrate == other.bitrate &&
      sampleRate == other.sampleRate &&
      bitDepth == other.bitDepth &&
      path == other.path &&
      modified == other.modified &&
      created == other.created &&
      by == other.by &&
      playCount == other.playCount &&
      listEquals(splitedArtists, other.splitedArtists) &&
      listEquals(splitedAlbumArtists, other.splitedAlbumArtists);

  bool _collectionMetadataMatches(Audio other) =>
      artist == other.artist &&
      album == other.album &&
      albumArtist == other.albumArtist &&
      listEquals(splitedArtists, other.splitedArtists) &&
      listEquals(splitedAlbumArtists, other.splitedAlbumArtists);

  factory Audio.fromMap(Map<String, dynamic> map) => Audio(
    map['title'] ?? '',
    map['artist'] ?? '',
    map['album'] ?? '',
    map['album_artist'],
    map['track'] ?? 0,
    map['duration'] ?? 0,
    map['bitrate'],
    map['sample_rate'],
    map['path'] ?? '',
    map['modified'] ?? 0,
    map['created'] ?? 0,
    map['by'],
    disc: _optionalInt(map['disc']),
    playCount: map['play_count'] ?? 0,
    bitDepth: _optionalInt(map['bit_depth']),
  );

  Map<String, dynamic> toMap() => {
    'title': title,
    'artist': artist,
    'album': album,
    'album_artist': albumArtist,
    'track': track,
    'disc': disc,
    'duration': duration,
    'bitrate': bitrate,
    'sample_rate': sampleRate,
    'bit_depth': bitDepth,
    'path': path,
    'modified': modified,
    'created': created,
    'play_count': playCount,
    'by': by,
  };

  ImageProvider _folderCoverProvider({
    required String coverPath,
    required int width,
    required int height,
  }) {
    final ratio = PlatformDispatcher.instance.views.first.devicePixelRatio;
    return ResizeImage(
      FileImage(File(coverPath)),
      width: (width * ratio).round(),
      height: (height * ratio).round(),
    );
  }

  ImageProvider? _getCachedFolderCover({
    required int width,
    required int height,
  }) {
    try {
      final directory = File(filePath).parent.path;
      final cover = AudioLibrary.instance.cachedFolderCoverFile(
        directory,
        sourcePath: filePath,
      );
      if (cover == null) return null;
      final ratio = PlatformDispatcher.instance.views.first.devicePixelRatio;
      final physicalWidth = (width * ratio).round();
      final physicalHeight = (height * ratio).round();
      final thumbnail = CoverImageCache.instance.cachedLocalThumbnailFile(
        path: cover.path,
        physicalWidth: physicalWidth,
        physicalHeight: physicalHeight,
        modified: cover.modified,
      );
      if (thumbnail != null) {
        return ResizeImage(
          FileImage(thumbnail),
          width: physicalWidth,
          height: physicalHeight,
          allowUpscaling: false,
        );
      }
      CoverImageCache.instance.warmLocalThumbnail(
        path: cover.path,
        physicalWidth: physicalWidth,
        physicalHeight: physicalHeight,
        modified: cover.modified,
      );
      return _folderCoverProvider(
        coverPath: cover.path,
        width: width,
        height: height,
      );
    } catch (error, trace) {
      log.app.debug(
        'legacy',
        '[cover] cached folder cover lookup failed: $error',
        stackTrace: trace,
      );
      return null;
    }
  }

  Future<String?> resolveFolderCoverPath() async {
    if (filePath.isEmpty) {
      log.app.debug(
        'legacy',
        '[cover] skipped folder cover lookup for an empty audio path',
      );
      return null;
    }
    try {
      final directory = File(filePath).parent.path;
      final file = await AudioLibrary.instance.resolveFolderCoverFile(
        directory,
        sourcePath: filePath,
      );
      return file?.path;
    } catch (error, trace) {
      log.app.debug(
        'legacy',
        '[cover] folder cover path resolution failed: $error',
        stackTrace: trace,
      );
      return null;
    }
  }

  /// 封面字节来源：同目录候选按优先级排列，音频文件内嵌图/系统缩略图兜底。
  Future<List<FolderCoverFile>> _coverSources() async {
    if (filePath.isEmpty) {
      log.app.debug(
        'legacy',
        '[cover] skipped cover sources for an empty audio path',
      );
      return const <FolderCoverFile>[];
    }
    final sources = <FolderCoverFile>[];
    try {
      final directory = File(filePath).parent.path;
      final folderCovers = await AudioLibrary.instance
          .resolveFolderCoverCandidates(directory, sourcePath: filePath);
      sources.addAll(folderCovers);
    } catch (error, trace) {
      log.app.debug(
        'legacy',
        '[cover] folder cover source failed: $error',
        stackTrace: trace,
      );
    }
    sources.add((path: filePath, modified: modified));
    return sources;
  }

  Future<T?> _loadFromCoverSources<T>(
    Future<T?> Function(String path, int modified) load,
  ) async {
    try {
      for (final source in await _coverSources()) {
        try {
          final result = await load(source.path, source.modified);
          if (result != null) return result;
        } catch (error, trace) {
          log.app.debug(
            'legacy',
            '[cover] cover source failed ${source.path}: $error',
            stackTrace: trace,
          );
        }
      }
    } catch (error, trace) {
      log.app.debug(
        'legacy',
        '[cover] cover source resolution failed: $error',
        stackTrace: trace,
      );
    }
    return null;
  }

  Future<ImageProvider?> _getFolderCover({
    required int width,
    required int height,
  }) async {
    try {
      final directory = File(filePath).parent.path;
      final cover = await AudioLibrary.instance.resolveFolderCoverFile(
        directory,
        sourcePath: filePath,
      );
      if (cover == null) return null;
      final ratio = PlatformDispatcher.instance.views.first.devicePixelRatio;
      final physicalWidth = (width * ratio).round();
      final physicalHeight = (height * ratio).round();
      final thumbnail = await CoverImageCache.instance.localThumbnailFile(
        path: cover.path,
        physicalWidth: physicalWidth,
        physicalHeight: physicalHeight,
        modified: cover.modified,
      );
      if (thumbnail != null) {
        return ResizeImage(
          FileImage(thumbnail),
          width: physicalWidth,
          height: physicalHeight,
          allowUpscaling: false,
        );
      }
      return _folderCoverProvider(
        coverPath: cover.path,
        width: width,
        height: height,
      );
    } catch (error, trace) {
      log.app.debug(
        'legacy',
        '[cover] folder cover load failed: $error',
        stackTrace: trace,
      );
      return null;
    }
  }

  /// 缓存ImageProvider实例，避免每次创建新实例导致Flutter ImageCache失效
  /// 缓存bytes时，每次加载图片都要重新解码，内存占用很大。快速滚动时能到700mb
  /// 缓存ImageProvider不用重新解码。快速滚动时最多250mb
  ///
  /// 先检查 _coverImage，命中直接返回同一实例；永不走 FFI
  Future<ImageProvider?> get cover async {
    _touchCoverAccess();
    final cached = _coverImage?.target;
    if (cached != null) return cached;
    final generation = _coverCacheGeneration;
    final data = await _loadFromCoverSources(
      (sourcePath, sourceModified) => CoverImageCache.instance.get(
        path: sourcePath,
        modified: sourceModified,
        width: 48,
        height: 48,
      ),
    );
    if (generation != _coverCacheGeneration) {
      if (data != null) unawaited(data.evict());
      return null;
    }
    _coverImage = data != null ? WeakReference(data) : null;
    if (data != null) AudioLibrary.instance._registerCoverCache(this);
    return data;
  }

  /// 同步取已缓存的小封面字节（48×48 PNG）
  /// 用于列表 tile 同步渲染，零闪烁。
  Uint8List? get smallCoverBytes {
    final bytes = _smallCoverBytes;
    if (bytes != null) {
      _touchCoverAccess();
      AudioLibrary.instance._registerSmallCoverBytes(this);
    }
    return bytes;
  }

  /// 异步加载小封面字节并缓存在 [_smallCoverBytes] 中
  Future<Uint8List?> loadSmallCoverBytes() async {
    final cached = smallCoverBytes;
    if (cached != null) return cached;
    final generation = _coverCacheGeneration;
    final bytes = await _loadFromCoverSources(
      (sourcePath, sourceModified) => CoverImageCache.instance.loadBytes(
        path: sourcePath,
        modified: sourceModified,
        width: 48,
        height: 48,
      ),
    );
    if (generation != _coverCacheGeneration) {
      return null;
    }
    if (bytes != null) {
      _smallCoverBytes = bytes;
      _touchCoverAccess();
      AudioLibrary.instance._registerSmallCoverBytes(this);
    }
    return bytes;
  }

  /// 同步获取已缓存的封面（不触发异步加载）
  /// 用于需要立即显示封面的场景，避免异步等待导致的闪烁
  ImageProvider? get cachedMediumCover => _mediumCoverImage?.target;
  ImageProvider? get cachedLargeCover => _largeCoverImage?.target;

  /// Evict cover cache only when this Audio actually retains one.
  bool evictCoverCacheIfPresent() => evictCoverCache();

  bool _releaseRetainedCoverCache() => evictCoverCache();

  /// 清掉这首曲目保留的封面并返回之前是否真的持有。
  bool evictCoverCache() {
    final retained =
        _coverImage?.target != null ||
        _mediumCoverImage?.target != null ||
        _largeCoverImage?.target != null ||
        _smallCoverBytes != null;
    _coverCacheGeneration++;
    final coverImage = _coverImage?.target;
    final mediumCoverImage = _mediumCoverImage?.target;
    final largeCoverImage = _largeCoverImage?.target;

    _coverImage = null;
    _mediumCoverImage = null;
    _largeCoverImage = null;
    _smallCoverBytes = null;
    AudioLibrary.instance._smallCoverOrder.remove(path);
    AudioLibrary.instance._coverCachePaths.remove(path);
    CoverImageCache.instance.evictPath(filePath);

    if (coverImage != null) unawaited(coverImage.evict());
    if (mediumCoverImage != null) unawaited(mediumCoverImage.evict());
    if (largeCoverImage != null) unawaited(largeCoverImage.evict());
    return retained;
  }

  void _unregisterCoverCacheIfEmpty() {
    if (_coverImage?.target == null &&
        _mediumCoverImage?.target == null &&
        _largeCoverImage?.target == null &&
        _smallCoverBytes == null) {
      CoverImageCache.instance.evictPath(filePath);
      AudioLibrary.instance._coverCachePaths.remove(path);
    }
  }

  /// audio detail page
  /// 200 * 200
  Future<ImageProvider?> get mediumCover async {
    _touchCoverAccess();
    final cached = _mediumCoverImage?.target;
    if (cached != null) return cached;
    final generation = _coverCacheGeneration;
    final data = await _loadFromCoverSources(
      (sourcePath, sourceModified) => CoverImageCache.instance.get(
        path: sourcePath,
        modified: sourceModified,
        width: 200,
        height: 200,
      ),
    );
    if (generation != _coverCacheGeneration) {
      if (data != null) unawaited(data.evict());
      return null;
    }
    _mediumCoverImage = data != null ? WeakReference(data) : null;
    if (data != null) AudioLibrary.instance._registerCoverCache(this);
    return data;
  }

  /// now playing
  /// size: 520 * devicePixelRatio（屏幕缩放大小）
  Future<ImageProvider?> get largeCover async {
    _touchCoverAccess();
    final cached = _largeCoverImage?.target;
    if (cached != null) return cached;
    final generation = _coverCacheGeneration;
    final data = await _loadFromCoverSources(
      (sourcePath, sourceModified) => CoverImageCache.instance.get(
        path: sourcePath,
        modified: sourceModified,
        width: 420,
        height: 420,
      ),
    );
    if (generation != _coverCacheGeneration) {
      if (data != null) unawaited(data.evict());
      return null;
    }
    _largeCoverImage = data != null ? WeakReference(data) : null;
    if (data != null) AudioLibrary.instance._registerCoverCache(this);
    return data;
  }

  @override
  String toString() {
    return {
      'title': title,
      'artist': artist,
      'album': album,
      'path': path,
      'modified': DateTime.fromMillisecondsSinceEpoch(
        modified * 1000,
      ).toString(),
      'created': DateTime.fromMillisecondsSinceEpoch(created * 1000).toString(),
    }.toString();
  }
}

class Artist {
  String name;
  int _collectionGeneration = 0;
  int _libraryIndex = -1;

  String? _searchName;
  String? _searchNormalized;
  String? _searchPinyin;

  /// 搜索用，按当前名字懒缓存，名字变了自动失效。
  bool matchesSearchQuery(String queryInLowerCase) {
    final currentName = name;
    if (_searchName != currentName) {
      _searchName = currentName;
      _searchNormalized = normalizedSearchQuery(currentName).toLowerCase();
      _searchPinyin = currentName.getPinyinInitials().toLowerCase();
    }
    return _searchNormalized!.contains(queryInLowerCase) ||
        _searchPinyin!.contains(queryInLowerCase);
  }

  /// 所有专辑
  Map<String, Album> albumsMap = {};

  /// 作品
  List<Audio> works = [];

  /// 缓存 ImageProvider 实例，使用 WeakReference
  WeakReference<ImageProvider>? _pictureCache;
  String? _pictureCachePath;
  final Map<int, _CollectionThumbnail> _thumbnailPictures = {};

  /// 封面与图片缓存使用的真实文件路径；虚拟轨指向整轨源文件。
  String? get primaryPath {
    final audio = works.firstOrNull;
    if (audio == null) return null;
    final filePath = audio.filePath;
    return filePath.isEmpty ? audio.path : filePath;
  }

  /// 集合身份使用的路径；虚拟轨保留合成路径，避免同源文件的集合互相覆盖。
  String? get identityPath => works.firstOrNull?.path;

  /// 详情页头图已缓存的那张；没有再退回列表缩略图，给飞行动画落地用。
  ImageProvider? get cachedDetailPicture {
    final path = primaryPath;
    if (path != null && _pictureCachePath == path) {
      final detail = _pictureCache?.target;
      if (detail != null) return detail;
    }
    return cachedThumbnailPicture(size: 48);
  }

  /// 只能用在artist detail page
  /// 200*200
  Future<ImageProvider?> get picture async {
    final path = primaryPath;
    if (_pictureCachePath != path) {
      _pictureCache = null;
      _pictureCachePath = path;
    }
    final cached = _pictureCache?.target;
    if (cached != null) return cached;
    if (path == null) return null;
    final folderCover = await works.first._getFolderCover(
      width: 200,
      height: 200,
    );
    if (folderCover != null) {
      if (primaryPath == path) {
        _pictureCache = WeakReference(folderCover);
        _pictureCachePath = path;
      }
      return folderCover;
    }
    final data = await CoverImageCache.instance.get(
      path: path,
      modified: works.first.modified,
      width: 200,
      height: 200,
    );
    if (primaryPath == path) {
      _pictureCache = data != null ? WeakReference(data) : null;
      _pictureCachePath = path;
    }
    return data;
  }

  void _retainThumbnail(int size, String path, ImageProvider provider) {
    _thumbnailPictures[size] = _CollectionThumbnail(path, provider);
    AudioLibrary.instance._retainCollectionThumbnail(this, size, () {
      final retained = _thumbnailPictures[size];
      if (retained?.path == path && identical(retained?.provider, provider)) {
        _thumbnailPictures.remove(size);
      }
    });
  }

  bool evictPictureCache() {
    final retained = HashSet<ImageProvider>.identity();
    final pictureCache = _pictureCache?.target;
    if (pictureCache != null) retained.add(pictureCache);
    retained.addAll(_thumbnailPictures.values.map((entry) => entry.provider));
    _pictureCache = null;
    _pictureCachePath = null;
    AudioLibrary.instance._forgetCollectionThumbnails(this);
    _thumbnailPictures.clear();
    if (retained.isEmpty) return false;
    for (final provider in retained) {
      unawaited(provider.evict());
    }
    return true;
  }

  Future<ImageProvider?> thumbnailPicture({int size = 48}) async {
    final path = primaryPath;
    if (path == null) return null;
    final cached = cachedThumbnailPicture(size: size);
    if (cached != null) return cached;
    final folderCover = await works.first._getFolderCover(
      width: size,
      height: size,
    );
    final data =
        folderCover ??
        await CoverImageCache.instance.get(
          path: path,
          modified: works.first.modified,
          width: size,
          height: size,
        );
    if (data != null && primaryPath == path) {
      _retainThumbnail(size, path, data);
    }
    return data;
  }

  ImageProvider? cachedThumbnailPicture({int size = 48}) {
    final path = primaryPath;
    if (path == null) {
      AudioLibrary.instance._forgetCollectionThumbnails(this);
      _thumbnailPictures.clear();
      return null;
    }
    if (_thumbnailPictures.values.any((entry) => entry.path != path)) {
      AudioLibrary.instance._forgetCollectionThumbnails(this);
      _thumbnailPictures.removeWhere((_, entry) => entry.path != path);
    }
    final retained = _thumbnailPictures[size]?.provider;
    if (retained != null) {
      AudioLibrary.instance._touchCollectionThumbnail(this, size);
      return retained;
    }
    final cached =
        works.first._getCachedFolderCover(width: size, height: size) ??
        CoverImageCache.instance.getCached(
          path: path,
          modified: works.first.modified,
          width: size,
          height: size,
        );
    if (cached != null) {
      _retainThumbnail(size, path, cached);
    }
    return cached;
  }

  Artist({required this.name});
}

class Album {
  String name;
  int _collectionGeneration = 0;
  int _libraryIndex = -1;

  /// 多图聚合结果的缓存时长。
  static const Duration _artworksCacheTtl = Duration(seconds: 60);

  String? _searchName;
  String? _searchNormalized;
  String? _searchPinyin;

  /// 搜索用，按当前名字懒缓存，名字变了自动失效。
  bool matchesSearchQuery(String queryInLowerCase) {
    final currentName = name;
    if (_searchName != currentName) {
      _searchName = currentName;
      _searchNormalized = normalizedSearchQuery(currentName).toLowerCase();
      _searchPinyin = currentName.getPinyinInitials().toLowerCase();
    }
    return _searchNormalized!.contains(queryInLowerCase) ||
        _searchPinyin!.contains(queryInLowerCase);
  }

  /// 参与的艺术家
  Map<String, Artist> artistsMap = {};

  /// 作品
  List<Audio> works = [];

  /// 缓存 ImageProvider 实例，使用 WeakReference
  WeakReference<ImageProvider>? _coverCache;
  String? _coverCachePath;
  final Map<int, _CollectionThumbnail> _thumbnailCovers = {};

  /// 多图列表与内嵌图列表的缓存键与结果。
  List<AlbumArtwork>? _artworksCache;
  String? _artworksCacheKey;
  DateTime? _artworksCacheAt;
  List<AlbumArtwork>? _embeddedArtworksCache;
  String? _embeddedArtworksCacheKey;

  /// 封面与图片缓存使用的真实文件路径；虚拟轨指向整轨源文件。
  String? get primaryPath {
    final audio = works.firstOrNull;
    if (audio == null) return null;
    final filePath = audio.filePath;
    return filePath.isEmpty ? audio.path : filePath;
  }

  /// 集合身份使用的路径；虚拟轨保留合成路径，避免同源文件的集合互相覆盖。
  String? get identityPath => works.firstOrNull?.path;

  /// 详情页头图已缓存的那张；没有再退回列表缩略图，给飞行动画落地用。
  ImageProvider? get cachedDetailCover {
    final path = primaryPath;
    if (path != null && _coverCachePath == path) {
      final detail = _coverCache?.target;
      if (detail != null) return detail;
    }
    return cachedThumbnailCover(size: 160) ?? cachedThumbnailCover(size: 48);
  }

  /// 只能用在album detail page
  /// 200*200
  Future<ImageProvider?> get cover async {
    final path = primaryPath;
    if (_coverCachePath != path) {
      _coverCache = null;
      _coverCachePath = path;
    }
    final cached = _coverCache?.target;
    if (cached != null) return cached;
    if (path == null) return null;
    final folderCover = await works.first._getFolderCover(
      width: 200,
      height: 200,
    );
    if (folderCover != null) {
      if (primaryPath == path) {
        _coverCache = WeakReference(folderCover);
        _coverCachePath = path;
      }
      return folderCover;
    }
    final data = await CoverImageCache.instance.get(
      path: path,
      modified: works.first.modified,
      width: 200,
      height: 200,
    );
    if (primaryPath == path) {
      _coverCache = data != null ? WeakReference(data) : null;
      _coverCachePath = path;
    }
    return data;
  }

  /// 专辑全部图片：本地文件夹图片与内嵌图片合并，按角色排序并去重。
  ///
  /// 虚拟轨（CUE / SACD）用 [Audio.filePath] 指向整轨源文件，不读合成路径。
  /// 文件夹枚举与内嵌图片读取失败都降级为空列表，不向界面抛出异常。
  /// 结果缓存 60 秒，目录中新增或替换图片后无需重启即可刷新。
  Future<List<AlbumArtwork>> get artworks async {
    final audio = works.isEmpty ? null : works.first;
    if (audio == null) return const <AlbumArtwork>[];
    final cacheKey = '${audio.filePath}|${audio.modified}|${works.length}';
    final cached = _artworksCache;
    final cachedAt = _artworksCacheAt;
    if (cached != null &&
        cachedAt != null &&
        _artworksCacheKey == cacheKey &&
        DateTime.now().difference(cachedAt) < _artworksCacheTtl) {
      return cached;
    }

    final folderFiles = await AudioLibrary.instance.folderArtworkFiles(audio);
    final embedded = await embeddedArtworks;
    final merged = mergeArtworks(<AlbumArtwork>[
      for (final file in folderFiles) _albumArtworkFromFolderFile(file),
      ...embedded,
    ]);
    _artworksCacheKey = cacheKey;
    _artworksCacheAt = DateTime.now();
    _artworksCache = merged;
    return merged;
  }

  /// 仅内嵌图片，供页面在本地文件夹图片之外单独使用。
  ///
  /// 一次读取 `works.first.filePath` 的图片元数据；FFI 失败时返回空列表。
  Future<List<AlbumArtwork>> get embeddedArtworks async {
    final audio = works.isEmpty ? null : works.first;
    if (audio == null) return const <AlbumArtwork>[];
    final filePath = audio.filePath;
    if (filePath.isEmpty) return const <AlbumArtwork>[];
    final modified = audio.modified;
    final cacheKey = '$filePath|$modified';
    final cached = _embeddedArtworksCache;
    if (cached != null && _embeddedArtworksCacheKey == cacheKey) return cached;

    List<PictureInfo> pictures;
    try {
      pictures = await listPictures(path: filePath);
    } catch (error, trace) {
      log.app.debug(
        'legacy',
        '[cover] embedded picture listing failed for $filePath: $error',
        stackTrace: trace,
      );
      return const <AlbumArtwork>[];
    }
    final result = <AlbumArtwork>[];
    for (final picture in pictures) {
      final role = _albumArtworkRoleFromPictureKind(picture.kind);
      result.add(
        AlbumArtwork(
          role: role,
          source: AlbumArtworkSource.embedded,
          label: role.label,
          path: filePath,
          pictureIndex: picture.index,
          modified: modified,
        ),
      );
    }
    final resolved = List<AlbumArtwork>.unmodifiable(result);
    _embeddedArtworksCacheKey = cacheKey;
    _embeddedArtworksCache = resolved;
    return resolved;
  }

  AlbumArtwork _albumArtworkFromFolderFile(FolderCoverFile file) {
    final role = albumArtworkRoleForFile(file.path);
    return AlbumArtwork(
      role: role,
      source: AlbumArtworkSource.folderFile,
      label: role.label,
      path: file.path,
      modified: file.modified,
    );
  }

  AlbumArtworkRole _albumArtworkRoleFromPictureKind(PictureKind kind) {
    return switch (kind) {
      PictureKind.front => AlbumArtworkRole.front,
      PictureKind.back => AlbumArtworkRole.back,
      PictureKind.disc => AlbumArtworkRole.disc,
      PictureKind.booklet => AlbumArtworkRole.booklet,
      PictureKind.other => AlbumArtworkRole.other,
    };
  }

  void _retainThumbnail(int size, String path, ImageProvider provider) {
    _thumbnailCovers[size] = _CollectionThumbnail(path, provider);
    AudioLibrary.instance._retainCollectionThumbnail(this, size, () {
      final retained = _thumbnailCovers[size];
      if (retained?.path == path && identical(retained?.provider, provider)) {
        _thumbnailCovers.remove(size);
      }
    });
  }

  bool evictCoverCache() {
    final retained = HashSet<ImageProvider>.identity();
    final coverCache = _coverCache?.target;
    if (coverCache != null) retained.add(coverCache);
    retained.addAll(_thumbnailCovers.values.map((entry) => entry.provider));
    _coverCache = null;
    _coverCachePath = null;
    AudioLibrary.instance._forgetCollectionThumbnails(this);
    _thumbnailCovers.clear();
    if (retained.isEmpty) return false;
    for (final provider in retained) {
      unawaited(provider.evict());
    }
    return true;
  }

  Future<ImageProvider?> thumbnailCover({int size = 48}) async {
    final path = primaryPath;
    if (path == null) return null;
    final cached = cachedThumbnailCover(size: size);
    if (cached != null) return cached;
    final folderCover = await works.first._getFolderCover(
      width: size,
      height: size,
    );
    final data =
        folderCover ??
        await CoverImageCache.instance.get(
          path: path,
          modified: works.first.modified,
          width: size,
          height: size,
        );
    if (data != null && primaryPath == path) {
      _retainThumbnail(size, path, data);
    }
    return data;
  }

  ImageProvider? cachedThumbnailCover({int size = 48}) {
    final path = primaryPath;
    if (path == null) {
      AudioLibrary.instance._forgetCollectionThumbnails(this);
      _thumbnailCovers.clear();
      return null;
    }
    if (_thumbnailCovers.values.any((entry) => entry.path != path)) {
      AudioLibrary.instance._forgetCollectionThumbnails(this);
      _thumbnailCovers.removeWhere((_, entry) => entry.path != path);
    }
    final retained = _thumbnailCovers[size]?.provider;
    if (retained != null) {
      AudioLibrary.instance._touchCollectionThumbnail(this, size);
      return retained;
    }
    final cached =
        works.first._getCachedFolderCover(width: size, height: size) ??
        CoverImageCache.instance.getCached(
          path: path,
          modified: works.first.modified,
          width: size,
          height: size,
        );
    if (cached != null) {
      _retainThumbnail(size, path, cached);
    }
    return cached;
  }

  Album({required this.name});
}

class _CollectionThumbnail {
  const _CollectionThumbnail(this.path, this.provider);

  final String path;
  final ImageProvider provider;
}
