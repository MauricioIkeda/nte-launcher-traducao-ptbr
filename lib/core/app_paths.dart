import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

class AppPaths {
  AppPaths._(this.root, {this.testing = false});

  static const _legacyStorageName = 'NTE Translation Launcher';

  final Directory root;
  final bool testing;

  factory AppPaths.forTesting(Directory root) =>
      AppPaths._(root, testing: true);

  static Future<AppPaths> create() async {
    final support = await getApplicationSupportDirectory();
    // Mantido para preservar backups e recibos criados pela versão 1.0.0.
    final root = Directory(p.join(support.path, _legacyStorageName));
    await root.create(recursive: true);
    return AppPaths._(root);
  }

  Directory get cache => Directory(p.join(root.path, 'cache'));
  Directory get downloads => Directory(p.join(root.path, 'downloads'));
  Directory get originals => Directory(p.join(root.path, 'originals'));
  Directory get transactions => Directory(p.join(root.path, 'transactions'));
  Directory get installations => Directory(p.join(root.path, 'installations'));
  Directory get updates => Directory(p.join(root.path, 'updates'));
  Directory get diagnostics => Directory(p.join(root.path, 'diagnostics'));
  File get cachedManifest =>
      File(p.join(cache.path, 'automatic-translation-v1.json'));
  File get updateInstaller =>
      File(p.join(updates.path, 'NTE-Launcher-Traducao-PTBR-Setup.exe'));
  File get installReceipt => File(p.join(root.path, 'install_receipt.json'));
  File get logFile => File(p.join(root.path, 'launcher.log'));
  File get diagnosticFile => File(p.join(diagnostics.path, 'diagnostico.json'));
  File get diagnosticEventsFile =>
      File(p.join(diagnostics.path, 'operation-history.jsonl'));
  File get officialLaunchResultFile => File(
    testing
        ? p.join(diagnostics.path, 'official-launch-result.json')
        : p.join(
            Directory.systemTemp.path,
            'NTE-Translation-Launcher',
            'official-launch-result.json',
          ),
  );
  File get officialLaunchHistoryFile =>
      File(p.join(diagnostics.path, 'official-launch-history.json'));
}
