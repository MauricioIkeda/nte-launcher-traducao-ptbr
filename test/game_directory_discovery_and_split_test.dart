import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nte_translation_launcher/core/app_paths.dart';
import 'package:nte_translation_launcher/core/launcher_log.dart';
import 'package:nte_translation_launcher/services/diagnostic_service.dart';
import 'package:nte_translation_launcher/services/game_directory_discovery_service.dart';
import 'package:nte_translation_launcher/services/game_language_service.dart';
import 'package:nte_translation_launcher/services/game_platform_service.dart';
import 'package:nte_translation_launcher/services/installation_service.dart';
import 'package:nte_translation_launcher/services/settings_service.dart';
import 'package:path/path.dart' as p;

void main() {
  late Directory sandbox;
  late AppPaths paths;
  late LauncherLog log;
  late InstallationService installer;

  setUp(() async {
    sandbox = await Directory.systemTemp.createTemp('nte-issue63-');
    paths = AppPaths.forTesting(Directory(p.join(sandbox.path, 'app')));
    log = LauncherLog(paths.logFile);
    installer = InstallationService(paths, log);
  });

  tearDown(() => sandbox.delete(recursive: true));

  group('fhd, uhd and dynamic variant subfolders (Issue #63)', () {
    test(
      'resolves root, NTEGlobal and fhd directly when Category=fhd and fhd/Client exists',
      () async {
        final root = Directory(p.join(sandbox.path, 'Neverness To Everness'));
        final fhd = await _createClientRoot(root, 'fhd');
        final launcher = await _createLauncher(
          Directory(p.join(root.path, 'NTEGlobal')),
        );
        await _writeConfigIni(
          Directory(p.join(root.path, 'NTEGlobal')),
          '[MulClient]\nCategory=fhd\ngameList=Game_fhd|Game_hd\n',
        );

        final fromRoot = await installer.resolveGameDirectory(root.path);
        expect(fromRoot, isNotNull);
        expect(fromRoot!.gameDirectory, p.normalize(p.absolute(fhd.path)));
        expect(fromRoot.launcherExecutable, launcher.path);
        expect(fromRoot.isSplitInstallation, isFalse);

        final fromNteGlobal = await installer.resolveGameDirectory(
          p.join(root.path, 'NTEGlobal'),
        );
        expect(fromNteGlobal, isNotNull);
        expect(fromNteGlobal!.gameDirectory, p.normalize(p.absolute(fhd.path)));
        expect(fromNteGlobal.launcherExecutable, launcher.path);

        final fromFhd = await installer.resolveGameDirectory(fhd.path);
        expect(fromFhd, isNotNull);
        expect(fromFhd!.gameDirectory, p.normalize(p.absolute(fhd.path)));
        expect(fromFhd.launcherExecutable, launcher.path);
        expect(fromFhd.wasAdjusted, isFalse);
      },
    );

    test(
      'dynamically uses Category from Config.ini and discovers uhd and unknown variants',
      () async {
        final root = Directory(p.join(sandbox.path, 'Neverness To Everness'));
        final uhd = await _createClientRoot(root, 'uhd');
        final qhd = await _createClientRoot(root, 'qhd');
        final launcher = await _createLauncher(root);
        final configDir = Directory(p.join(root.path, 'NTEGlobal'));

        await _writeConfigIni(configDir, '[MulClient]\nCategory=uhd\n');
        final uhdResult = await installer.resolveGameDirectory(root.path);
        expect(uhdResult, isNotNull);
        expect(uhdResult!.gameDirectory, p.normalize(p.absolute(uhd.path)));
        expect(uhdResult.launcherExecutable, launcher.path);

        await _writeConfigIni(configDir, '[MulClient]\nCategory=qhd\n');
        final qhdResult = await installer.resolveGameDirectory(root.path);
        expect(qhdResult, isNotNull);
        expect(qhdResult!.gameDirectory, p.normalize(p.absolute(qhd.path)));
        expect(qhdResult.launcherExecutable, launcher.path);

        final roots = InstallationService.launcherSearchRoots(qhd.path);
        expect(roots, contains(p.normalize(p.absolute(root.path))));
      },
    );

    test(
      'discovers a direct variant subfolder containing Client even without Config.ini',
      () async {
        final root = Directory(p.join(sandbox.path, 'Neverness To Everness'));
        final customVariant = await _createClientRoot(root, 'lite');
        final launcher = await _createLauncher(root);

        final result = await installer.resolveGameDirectory(root.path);
        expect(result, isNotNull);
        expect(
          result!.gameDirectory,
          p.normalize(p.absolute(customVariant.path)),
        );
        expect(result.launcherExecutable, launcher.path);
      },
    );
  });

  group('Subfolder climbing normalization', () {
    test(
      'climbs up from Client, WindowsNoEditor, HT, Binaries, Win64 and HTGame.exe',
      () async {
        final root = Directory(p.join(sandbox.path, 'Neverness To Everness'));
        final fhd = await _createClientRoot(root, 'fhd');
        final launcher = await _createLauncher(root);

        final deepPaths = [
          p.join(fhd.path, 'Client'),
          p.join(fhd.path, 'Client', 'WindowsNoEditor'),
          p.join(fhd.path, 'Client', 'WindowsNoEditor', 'HT'),
          p.join(fhd.path, 'Client', 'WindowsNoEditor', 'HT', 'Binaries'),
          p.join(
            fhd.path,
            'Client',
            'WindowsNoEditor',
            'HT',
            'Binaries',
            'Win64',
          ),
          p.join(
            fhd.path,
            'Client',
            'WindowsNoEditor',
            'HT',
            'Binaries',
            'Win64',
            'HTGame.exe',
          ),
        ];

        for (final selected in deepPaths) {
          final resolved = await installer.resolveGameDirectory(selected);
          expect(resolved, isNotNull, reason: 'Failed for $selected');
          expect(resolved!.gameDirectory, p.normalize(p.absolute(fhd.path)));
          expect(resolved.launcherExecutable, launcher.path);
          expect(resolved.wasAdjusted, isTrue);
        }
      },
    );
  });

  group('Config.ini, Registry, Steam, Epic and multi-drive discovery', () {
    test(
      'decodes HEX UTF-16LE Config.ini values and follows configured path',
      () async {
        final launcherRoot = Directory(
          p.join(sandbox.path, 'C_Drive', 'NTEGlobal'),
        );
        final launcher = await _createLauncher(launcherRoot);
        final remoteClient = await _createClientRoot(
          Directory(p.join(sandbox.path, 'D_Drive', 'Games')),
          'NTE_Client',
        );
        await _writeConfigIni(
          launcherRoot,
          '[GENERAL]\nInstallPath=${remoteClient.path}\n',
        );

        const hexName =
            'HEX4E005400450047006C006F00620061006C004C00610075006E006300680065007200';
        expect(
          GameDirectoryDiscoveryService.decodeConfigValue(hexName),
          'NTEGlobalLauncher',
        );

        final resolved = await installer.resolveGameDirectory(
          launcherRoot.path,
        );
        expect(resolved, isNotNull);
        expect(
          resolved!.gameDirectory,
          p.normalize(p.absolute(remoteClient.path)),
        );
        expect(resolved.launcherExecutable, launcher.path);
        expect(resolved.isSplitInstallation, isTrue);
      },
    );

    test('discovers installation via Windows Registry provider', () async {
      final regRoot = Directory(p.join(sandbox.path, 'RegDrive', 'NTE'));
      final fhd = await _createClientRoot(regRoot, 'fhd');
      final launcher = await _createLauncher(regRoot);

      final discovery = GameDirectoryDiscoveryService(
        registryReader: () async => [regRoot.path],
        drivesProvider: () async => const [],
        steamRoots: const [],
        epicInstallationsFile: File(p.join(sandbox.path, 'missing_epic.dat')),
        epicManifestDirectory: Directory(p.join(sandbox.path, 'missing_epic')),
        useIsolateForDiskScan: false,
      );

      final result = await discovery.discover(installer: installer);
      expect(result.found, isTrue);
      expect(
        result.resolution!.gameDirectory,
        p.normalize(p.absolute(fhd.path)),
      );
      expect(result.resolution!.launcherExecutable, launcher.path);
      expect(result.sourcesChecked, contains('registry'));
    });

    test('discovers installation via Steam libraryfolders.vdf', () async {
      final steamRoot = Directory(p.join(sandbox.path, 'Steam'));
      final extraLib = Directory(p.join(sandbox.path, 'SteamLib2'));
      final vdf = File(
        p.join(steamRoot.path, 'steamapps', 'libraryfolders.vdf'),
      );
      await vdf.parent.create(recursive: true);
      final escapedLib = extraLib.path.replaceAll(r'\', r'\\');
      await vdf.writeAsString('''
"libraryfolders"
{
  "0"
  {
    "path"    "$escapedLib"
  }
}
''');

      final steamGame = await _createClientRoot(
        Directory(p.join(extraLib.path, 'steamapps', 'common')),
        'Neverness To Everness',
      );
      await _createLauncher(steamGame);

      final discovery = GameDirectoryDiscoveryService(
        registryReader: () async => const [],
        drivesProvider: () async => const [],
        steamRoots: [steamRoot],
        epicInstallationsFile: File(p.join(sandbox.path, 'missing_epic.dat')),
        epicManifestDirectory: Directory(p.join(sandbox.path, 'missing_epic')),
        useIsolateForDiskScan: false,
      );

      final result = await discovery.discover(installer: installer);
      expect(result.found, isTrue);
      expect(
        result.resolution!.gameDirectory,
        p.normalize(p.absolute(steamGame.path)),
      );
    });

    test('discovers installation via Epic LauncherInstalled.dat', () async {
      final epicGame = await _createClientRoot(
        Directory(p.join(sandbox.path, 'EpicGames')),
        'NevernessToEverness',
      );
      await _createLauncher(epicGame);

      final epicDat = File(p.join(sandbox.path, 'LauncherInstalled.dat'));
      await epicDat.writeAsString(
        jsonEncode({
          'InstallationList': [
            {
              'InstallLocation': epicGame.path,
              'AppName': 'NevernessToEverness',
            },
          ],
        }),
      );

      final discovery = GameDirectoryDiscoveryService(
        registryReader: () async => const [],
        drivesProvider: () async => const [],
        steamRoots: const [],
        epicInstallationsFile: epicDat,
        epicManifestDirectory: Directory(p.join(sandbox.path, 'missing_epic')),
        useIsolateForDiskScan: false,
      );

      final result = await discovery.discover(installer: installer);
      expect(result.found, isTrue);
      expect(
        result.resolution!.gameDirectory,
        p.normalize(p.absolute(epicGame.path)),
      );
    });

    test(
      'discovers installation via fast multi-drive scan on simulated drives',
      () async {
        final driveC = Directory(p.join(sandbox.path, 'SimDriveC'));
        final driveD = Directory(p.join(sandbox.path, 'SimDriveD'));
        await driveC.create(recursive: true);
        final nteOnD = Directory(
          p.join(driveD.path, 'Jogos', 'Neverness To Everness'),
        );
        final fhd = await _createClientRoot(nteOnD, 'fhd');
        final launcher = await _createLauncher(nteOnD);

        final discovery = GameDirectoryDiscoveryService(
          registryReader: () async => const [],
          drivesProvider: () async => [driveC.path, driveD.path],
          steamRoots: const [],
          epicInstallationsFile: File(p.join(sandbox.path, 'missing_epic.dat')),
          epicManifestDirectory: Directory(
            p.join(sandbox.path, 'missing_epic'),
          ),
          useIsolateForDiskScan: false,
        );

        final result = await discovery.discover(installer: installer);
        expect(result.found, isTrue);
        expect(
          result.resolution!.gameDirectory,
          p.normalize(p.absolute(fhd.path)),
        );
        expect(result.resolution!.launcherExecutable, launcher.path);
        expect(result.sourcesChecked, contains('multi_drive_scan'));
      },
    );
  });

  group(
    'Split installation integration (Platform, Diagnostics, Language, Settings)',
    () {
      test(
        'links split client + launcher in platform detection, diagnostics logs and settings',
        () async {
          final launcherDir = Directory(
            p.join(sandbox.path, 'DriveC', 'NTEGlobal'),
          );
          final launcher = await _createLauncher(launcherDir);
          final launcherLog = File(
            p.join(launcherDir.path, 'UserData', 'Log', 'NTEGlobalGame.log'),
          );
          await launcherLog.parent.create(recursive: true);
          await launcherLog.writeAsString('split launcher log line\n');

          final clientDir = await _createClientRoot(
            Directory(p.join(sandbox.path, 'DriveD', 'NTE')),
            'fhd',
          );

          final localAppData = Directory(p.join(sandbox.path, 'LocalAppData'));
          final fhdHtLog = File(
            p.join(
              localAppData.path,
              'HT',
              'Saved_GlobalFhd',
              'Logs',
              'HT.log',
            ),
          );
          await fhdHtLog.parent.create(recursive: true);
          await fhdHtLog.writeAsString(
            'LogPakFile: Mounted pak file HT-WindowsNoEditor_PTBR_P.pak\n',
          );

          final fhdSettings = File(
            p.join(
              localAppData.path,
              'HT',
              'Saved_GlobalFhd',
              'Config',
              'Windows',
              'GameUserSettings.ini',
            ),
          );
          await fhdSettings.parent.create(recursive: true);
          await fhdSettings.writeAsString(
            '[Internationalization]\nCulture=en\n',
          );

          final settings = SettingsService(
            preferencesFile: File(p.join(sandbox.path, 'prefs.json')),
          );
          await settings.setOfficialLauncherExecutable(launcher.path);
          expect(await settings.getOfficialLauncherExecutable(), launcher.path);

          final resolution = await installer.resolveGameDirectory(
            clientDir.path,
            preferredLauncherExecutable: launcher.path,
          );
          expect(resolution, isNotNull);
          expect(resolution!.isSplitInstallation, isTrue);
          expect(resolution.launcherExecutable, launcher.path);

          final platformService = GamePlatformService(
            epicManifestDirectory: Directory(p.join(sandbox.path, 'no_epic')),
            epicInstallationsFile: File(p.join(sandbox.path, 'no_epic.dat')),
            steamRoots: const [],
          );
          final platformInfo = await platformService.detect(
            clientDir.path,
            officialLauncherExecutable: launcher.path,
          );
          expect(platformInfo.platform, GamePlatform.official);
          expect(platformInfo.launchTarget, launcher.path);

          // Audit fix: also verify Saved_GlobalEpic\Logs\HT.log collection
          final epicHtLog = File(
            p.join(
              localAppData.path,
              'HT',
              'Saved_GlobalEpic',
              'Logs',
              'HT.log',
            ),
          );
          await epicHtLog.parent.create(recursive: true);
          await epicHtLog.writeAsString(
            'LogPakFile: Mounted pak file HT-WindowsNoEditor_PTBR_P.pak\n',
          );

          final diagnostics = DiagnosticService(
            paths: paths,
            log: log,
            installer: installer,
            localAppData: localAppData.path,
          );
          final diagFile = await diagnostics.export(
            launcherState: {
              'status': 'ready',
              'officialLauncherExecutable': launcher.path,
            },
            gameDirectory: clientDir.path,
            gamePlatform: platformInfo,
            manifest: null,
            officialLauncherExecutable: launcher.path,
          );
          final diagJson =
              jsonDecode(await diagFile.readAsString()) as Map<String, Object?>;
          final embeddedGameLogs =
              ((diagJson['embeddedLogs'] as Map)['game'] as List)
                  .cast<Map<String, Object?>>();
          expect(
            embeddedGameLogs.any(
              (e) => (e['path'] as String).endsWith('NTEGlobalGame.log'),
            ),
            isTrue,
          );
          expect(
            embeddedGameLogs.any(
              (e) => (e['path'] as String).contains('Saved_GlobalFhd'),
            ),
            isTrue,
          );
          expect(
            embeddedGameLogs.any(
              (e) => (e['path'] as String).contains('Saved_GlobalEpic'),
            ),
            isTrue,
          );

          final langService = GameLanguageService(
            localAppData: localAppData.path,
          );
          final langResult = await langService.ensureCulture(
            'es',
            gameDirectory: clientDir.path,
          );
          expect(langResult.changed, isTrue);
          expect(langResult.receipt, isNotNull);
          expect(langResult.receipt!.configPath, contains('Saved_GlobalFhd'));

          await settings.clearOfficialLauncherExecutable();
          expect(await settings.getOfficialLauncherExecutable(), isNull);
        },
      );
    },
  );

  group('Review hardening (Grongos)', () {
    test('native registry reader preserves accented PT-BR paths', () async {
      if (!Platform.isWindows) return;
      const subKey = r'Software\NTE-Launcher-Discovery-Test-Accent';
      const accented =
          r'C:\Users\Usuário\Área de Trabalho\Neverness To Everness';
      final add = await Process.run('reg', [
        'add',
        'HKCU\\$subKey',
        '/v',
        'InstallLocation',
        '/t',
        'REG_SZ',
        '/d',
        accented,
        '/f',
      ]);
      expect(add.exitCode, 0, reason: add.stderr.toString());
      try {
        final values =
            GameDirectoryDiscoveryService.readRegistryValuesNativeForTesting(
              'HKCU\\$subKey',
            );
        expect(values, contains(accented));
      } finally {
        await Process.run('reg', ['delete', 'HKCU\\$subKey', '/f']);
      }
    });

    test('multi-drive scan only accepts fixed and removable drive types', () {
      expect(GameDirectoryDiscoveryService.isScannableDriveType(3), isTrue);
      expect(GameDirectoryDiscoveryService.isScannableDriveType(2), isTrue);
      for (final type in const [0, 1, 4, 5, 6]) {
        expect(
          GameDirectoryDiscoveryService.isScannableDriveType(type),
          isFalse,
        );
      }
      expect(
        GameDirectoryDiscoveryService.multiDriveScanTimeout,
        const Duration(seconds: 7),
      );
    });

    test(
      'multi-drive scan returns empty list when drives provider hangs past timeout',
      () async {
        final discovery = GameDirectoryDiscoveryService(
          registryReader: () async => const [],
          drivesProvider: () => Completer<List<String>>().future,
          steamRoots: const [],
          epicInstallationsFile: File(p.join(sandbox.path, 'missing_epic.dat')),
          epicManifestDirectory: Directory(
            p.join(sandbox.path, 'missing_epic'),
          ),
          useIsolateForDiskScan: false,
        );
        final stopwatch = Stopwatch()..start();
        final result = await discovery.scanMultiDriveDirectories();
        stopwatch.stop();
        expect(result, isEmpty);
        expect(stopwatch.elapsed, lessThan(const Duration(seconds: 10)));
      },
      timeout: const Timeout(Duration(seconds: 20)),
    );

    test(
      'ignores preferredLauncherExecutable that is not an official launcher name',
      () async {
        final clientDir = await _createClientRoot(
          Directory(p.join(sandbox.path, 'DriveD')),
          'ClientOnly',
        );
        final bogus = File(p.join(sandbox.path, 'BogusTools', 'malware.exe'));
        await bogus.parent.create(recursive: true);
        await bogus.writeAsBytes(const [77, 90]);

        final rejected = await installer.resolveGameDirectory(
          clientDir.path,
          preferredLauncherExecutable: bogus.path,
        );
        expect(rejected, isNotNull);
        expect(rejected!.isSplitInstallation, isTrue);
        expect(rejected.launcherExecutable, isNull);

        final official = await _createLauncher(
          Directory(p.join(sandbox.path, 'DriveC', 'NTEGlobal')),
        );
        final accepted = await installer.resolveGameDirectory(
          clientDir.path,
          preferredLauncherExecutable: official.path,
        );
        expect(accepted!.launcherExecutable, official.path);
        expect(
          await InstallationService.findGameLauncher(
            clientDir.path,
            officialLauncherPath: bogus.path,
          ),
          isNull,
        );
      },
    );
  });

  group('Smart rejection & root HTGame.exe telemetry (Issue #63)', () {
    test(
      'detects small root HTGame.exe in NTEGlobal, records exact size and avoids suggesting NTEGlobal again',
      () async {
        final nteGlobal = Directory(
          p.join(sandbox.path, 'Neverness To Everness', 'NTEGlobal'),
        );
        await _createLauncher(nteGlobal);
        final fakeRootHtGame = File(p.join(nteGlobal.path, 'HTGame.exe'));
        final payload = List<int>.filled(4096, 65);
        await fakeRootHtGame.writeAsBytes(payload);

        final inspection = await installer.inspectGameDirectory(nteGlobal.path);
        expect(inspection.isValid, isFalse);
        final rejection = inspection.rejection!;
        expect(rejection.code, GameDirectoryRejectionCode.missingClient);
        expect(rejection.isOfficialLauncherDirectory, isTrue);
        expect(rejection.rootHtGameExePresent, isTrue);
        expect(rejection.rootHtGameExeSizeBytes, 4096);
        expect(rejection.userMessage, contains('launcher oficial'));
        expect(rejection.userMessage, contains('Buscar automaticamente'));
        expect(
          rejection.userMessage.toLowerCase(),
          isNot(contains('subpasta nteglobal')),
        );

        final json = rejection.toDiagnosticJson();
        expect(json['rootHtGameExePresent'], isTrue);
        expect(json['rootHtGameExeSizeBytes'], 4096);
        expect(json['isOfficialLauncherDirectory'], isTrue);
      },
    );
  });
}

Future<Directory> _createClientRoot(Directory parent, String name) async {
  final root = Directory(p.join(parent.path, name));
  final executable = File(
    p.join(
      root.path,
      'Client',
      'WindowsNoEditor',
      'HT',
      'Binaries',
      'Win64',
      'HTGame.exe',
    ),
  );
  await executable.parent.create(recursive: true);
  await executable.writeAsBytes(const [77, 90, 0, 1]);
  return root;
}

Future<File> _createLauncher(Directory directory) async {
  final launcher = File(p.join(directory.path, 'NTEGlobalLauncher.exe'));
  await launcher.parent.create(recursive: true);
  await launcher.writeAsBytes(const [77, 90]);
  return launcher;
}

Future<void> _writeConfigIni(Directory directory, String content) async {
  final config = File(
    p.join(directory.path, 'UserData', 'Config', 'Config.ini'),
  );
  await config.parent.create(recursive: true);
  await config.writeAsString(content);
}
