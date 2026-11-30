import 'package:flutter/painting.dart';
import 'package:pure_music/core/log/app_log.dart';
import 'package:pure_music/services/online_album/online_artist_image_service.dart';

/// 解析艺术家头像：显式在线选择 → 本地封面（文件夹封面优先）→ 在线自动头像。
///
/// 逐级兜底，任何一级失败只记录告警并继续，不向调用方抛异常。
/// [fallbackToOnline] 为 false 时，本地封面缺失即返回 null，不发起在线自动头像搜索。
Future<ImageProvider?> resolveArtistAvatar({
  required String artistName,
  required Future<ImageProvider?> Function() localPicture,
  bool fallbackToOnline = true,
}) async {
  final name = artistName.trim();
  if (name.isEmpty) return null;

  try {
    final preferred = await OnlineArtistImageService.instance
        .preferredImageFor(name);
    if (preferred != null) return preferred;
  } catch (error) {
    log.library.warn(
      'artist_avatar_preferred_failed',
      '艺术家在线头像选择读取失败',
      error: error,
    );
  }

  try {
    final local = await localPicture();
    if (local != null) return local;
  } catch (error) {
    log.library.warn(
      'artist_avatar_local_failed',
      '艺术家本地封面读取失败',
      error: error,
    );
  }
  if (!fallbackToOnline) return null;

  try {
    return await OnlineArtistImageService.instance.imageFor(name);
  } catch (error) {
    log.library.warn(
      'artist_avatar_online_failed',
      '艺术家在线头像读取失败',
      error: error,
    );
    return null;
  }
}
