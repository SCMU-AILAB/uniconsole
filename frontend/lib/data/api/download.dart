import 'dart:io';

import 'package:flutter/foundation.dart';

import '../models/models.dart';
import 'api_client.dart';

/// 桌面系统的「下载」文件夹；没有或不可写时用临时目录。
Future<Directory> downloadsDirectory() async {
  final env = Platform.environment;
  final home = env['HOME'] ?? env['USERPROFILE'];
  if (home != null) {
    final dir = Directory('$home${Platform.pathSeparator}Downloads');
    if (await dir.exists()) return dir;
  }
  return Directory.systemTemp;
}

/// 取目录里还没有被占用的文件名，不覆盖已有文件。
Future<File> freeFile(Directory dir, String name) async {
  // 文件名来自服务端，只取最后一段。
  final safe = name.split(RegExp(r'[/\\]')).last;
  final dot = safe.lastIndexOf('.');
  final stem = dot > 0 ? safe.substring(0, dot) : safe;
  final ext = dot > 0 ? safe.substring(dot) : '';
  for (var i = 0; ; i++) {
    final f = File(
      '${dir.path}${Platform.pathSeparator}$stem${i == 0 ? '' : ' ($i)'}$ext',
    );
    if (!await f.exists()) return f;
  }
}

/// 处理服务端返回的 `{url, filename}`：桌面直接下载；手机上应用目录对用户不可见，
/// 改为给出 15 分钟内有效的下载链接。
Future<ExportedFile> saveDownload(
  ApiClient api,
  Map<String, dynamic> json, {
  Directory? directory,
}) async {
  final uri = api.base.resolve(json['url'] as String);
  final name = json['filename'] as String;
  if (defaultTargetPlatform == TargetPlatform.iOS ||
      defaultTargetPlatform == TargetPlatform.android) {
    return ExportedFile(name, link: uri);
  }
  for (final dir in {
    directory ?? await downloadsDirectory(),
    Directory.systemTemp,
  }) {
    final file = await freeFile(dir, name);
    try {
      await api.download(uri, file);
      return ExportedFile(name, path: file.path);
    } on FileSystemException {
      continue; // 没有写入权限，换临时目录
    }
  }
  throw StateError('没有可以保存文件的目录');
}
