import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nte_translation_launcher/core/app_paths.dart';
import 'package:nte_translation_launcher/core/launcher_log.dart';
import 'package:nte_translation_launcher/models/install_receipt.dart';
import 'package:nte_translation_launcher/services/diagnostic_service.dart';
import 'package:nte_translation_launcher/services/game_language_service.dart';
import 'package:nte_translation_launcher/services/game_platform_service.dart';
import 'package:nte_translation_launcher/services/installation_service.dart';
import 'package:path/path.dart' as p;

const _languageEn = 'zUs1iPOD6DH9WVA/j/WFQGymGOWDheFjSanKLCRlfZ4=';
const _languageEs = 'dG7l0Y2k2m9f6v7y8w3x5uymGOWDheFjSanKLCRlfZ4=';
const _languageFr = 'Lm88wdHSFnR2x5z6Z1s5umymGOWDheFjSanKLCRlfZ4=';
const _localeEn = 'de0DvvQ7z4UvvV6EWBKSQAl+l+fR2Cyd408uYnmPbXw=';

Future<Directory> _createClientExecutable(Directory dir) async {
  final exe = File(
    p.join(
      dir.path,
      'Client',
      'WindowsNoEditor',
      'HT',
      'Binaries',
      'Win64',
      'HTGame.exe',
    ),
  );
  await exe.parent.create(recursive: true);
  await exe.writeAsBytes(const [77, 90]);
  return dir;
}

void main() {
  late Directory sandbox;
  late AppPaths paths;
  late LauncherLog log;
  late InstallationService installer;

  setUp(() async {
    sandbox = await Directory.systemTemp.createTemp('nte-hd-diag-');
    paths = AppPaths.forTesting(Directory(p.join(sandbox.path, 'app')));
    await paths.root.create(recursive: true);
    log = LauncherLog(paths.logFile);
    installer = InstallationService(paths, log);
  });

  tearDown(() => sandbox.delete(recursive: true));

  group(
    'DiagnosticService HD logs, automation history and version.dll telemetry',
    () {
      test(
        'collects parent NTEGlobal logs and Saved_GlobalHd HT.log for hd client',
        () async {
          final root = Directory(p.join(sandbox.path, 'Neverness To Everness'));
          final hd = await _createClientExecutable(
            Directory(p.join(root.path, 'hd')),
          );
          await File(
            p.join(root.path, 'NTEGlobalLauncher.exe'),
          ).writeAsBytes(const [77, 90]);

          final parentLogDir = Directory(
            p.join(root.path, 'NTEGlobal', 'UserData', 'Log'),
          );
          await parentLogDir.create(recursive: true);
          await File(
            p.join(parentLogDir.path, 'NTEGlobalGame.log'),
          ).writeAsString('all ready, wait for start game\n');
          await File(
            p.join(parentLogDir.path, 'NTEGlobalUpdate.log'),
          ).writeAsString('update check ok\n');

          final localAppData = Directory(p.join(sandbox.path, 'LocalAppData'));
          final hdUnrealLog = File(
            p.join(localAppData.path, 'HT', 'Saved_GlobalHd', 'Logs', 'HT.log'),
          );
          await hdUnrealLog.parent.create(recursive: true);
          await hdUnrealLog.writeAsString(
            'LogPakFile: Mount pakchunk999_ptbr.pak\n'
            'LogLocalization: culture=es\n',
          );

          final diagnostics = DiagnosticService(
            paths: paths,
            log: log,
            installer: installer,
            localAppData: localAppData.path,
          );

          final reportFile = await diagnostics.export(
            launcherState: const {'status': 'ready'},
            gameDirectory: hd.path,
            gamePlatform: null,
            manifest: null,
          );

          final report =
              jsonDecode(await reportFile.readAsString())
                  as Map<String, Object?>;
          final embedded = report['embeddedLogs'] as Map<String, Object?>;
          final gameLogs = (embedded['game'] as List)
              .cast<Map<String, Object?>>();
          final collectedPaths = gameLogs
              .map((e) => e['path'].toString())
              .toList();

          expect(
            collectedPaths.any((path) => path.endsWith('NTEGlobalGame.log')),
            isTrue,
          );
          expect(
            collectedPaths.any((path) => path.endsWith('NTEGlobalUpdate.log')),
            isTrue,
          );
          expect(
            collectedPaths.any(
              (path) =>
                  path.contains('Saved_GlobalHd') && path.endsWith('HT.log'),
            ),
            isTrue,
          );
        },
      );

      test(
        'maintains bounded officialLaunchAutomationHistory across attempts',
        () async {
          final diagnostics = DiagnosticService(
            paths: paths,
            log: log,
            installer: installer,
          );
          await paths.diagnostics.create(recursive: true);

          for (var i = 1; i <= 12; i++) {
            await paths.officialLaunchResultFile.writeAsString(
              jsonEncode({
                'schemaVersion': 1,
                'attemptId': 'attempt-$i',
                'recordedAt':
                    '2026-12-26T12:00:${i.toString().padLeft(2, '0')}Z',
                'exitCode': i == 12 ? 0 : 14,
                'stage': i == 12
                    ? 'game_start_confirmed_by_process'
                    : 'game_start_confirmation_timeout',
              }),
            );
            await diagnostics.syncOfficialLaunchAutomationHistory();
          }

          // Updating the same attemptId should replace in place, not duplicate.
          await paths.officialLaunchResultFile.writeAsString(
            jsonEncode({
              'schemaVersion': 1,
              'attemptId': 'attempt-12',
              'recordedAt': '2026-12-26T12:00:59Z',
              'exitCode': 0,
              'stage': 'game_start_confirmed',
            }),
          );
          final history = await diagnostics
              .syncOfficialLaunchAutomationHistory();

          expect(history, hasLength(10));
          expect(history.first['attemptId'], 'attempt-3');
          expect(history.last['attemptId'], 'attempt-12');
          expect(history.last['stage'], 'game_start_confirmed');
        },
      );

      test(
        'reports versionDllTelemetry when version.dll vanishes after official launch',
        () async {
          final root = await _createClientExecutable(
            Directory(p.join(sandbox.path, 'Neverness To Everness')),
          );
          await File(
            p.join(root.path, 'NTEGlobalLauncher.exe'),
          ).writeAsBytes(const [77, 90]);

          final storage = await installer.receipts.storageFor(root.path);
          await installer.receipts.write(
            root.path,
            InstallReceipt(
              schemaVersion: 2,
              translationVersion: 'nte-test-1',
              gameDirectory: storage.gameDirectory,
              installedAt: DateTime.utc(2026, 12, 26, 12),
              manifestPublishedAt: DateTime.utc(2026, 12, 26, 11),
              files: const [
                InstalledFileReceipt(
                  relativePath:
                      'Client/WindowsNoEditor/HT/Binaries/Win64/version.dll',
                  installedSize: 128,
                  installedSha256:
                      '0000000000000000000000000000000000000000000000000000000000000000',
                  originalExisted: false,
                ),
              ],
            ),
          );

          final diagnostics = DiagnosticService(
            paths: paths,
            log: log,
            installer: installer,
          );
          await diagnostics.record('game_launch_dispatched');
          await diagnostics.record(
            'version_dll_missing_detected',
            details: {'gameDirectory': root.path},
          );

          final reportFile = await diagnostics.export(
            launcherState: const {'status': 'ready'},
            gameDirectory: root.path,
            gamePlatform: null,
            manifest: null,
          );

          final report =
              jsonDecode(await reportFile.readAsString())
                  as Map<String, Object?>;
          final game = report['game'] as Map<String, Object?>;
          final loader = game['translationRuntime'] as Map<String, Object?>;
          final telemetry =
              loader['versionDllTelemetry'] as Map<String, Object?>;

          expect(telemetry['present'], isFalse);
          expect(telemetry['hasManagedReceipt'], isTrue);
          expect(telemetry['missingAfterOfficialLaunch'], isTrue);
          expect(telemetry['detectedMissingEventsCount'], 1);
          expect(telemetry['lastDetectedMissingAt'], isNotNull);
        },
      );
    },
  );

  group('GameLanguageService Saved_GlobalHd support', () {
    Future<({Directory root, File settings})> writeProfile(
      Directory localAppData,
      String name,
    ) async {
      final root = Directory(p.join(localAppData.path, 'HT', name));
      final settings = File(
        p.join(root.path, 'Config', 'Windows', 'GameUserSettings.ini'),
      );
      await settings.parent.create(recursive: true);
      await settings.writeAsString(
        '$_languageEn\r\n$_localeEn\r\n$_languageEn\r\n',
      );
      return (root: root, settings: settings);
    }

    test(
      'targets Saved_GlobalHd when hd client is selected and standard profile coexists',
      () async {
        final localAppData = Directory(p.join(sandbox.path, 'LocalAppData'));
        final standard = await writeProfile(localAppData, 'Saved_Global');
        final hdProfile = await writeProfile(localAppData, 'Saved_GlobalHd');
        final gameRoot = Directory(
          p.join(sandbox.path, 'Neverness To Everness'),
        );
        final hdGame = Directory(p.join(gameRoot.path, 'hd'));
        await hdGame.create(recursive: true);

        final service = GameLanguageService(localAppData: localAppData.path);
        final result = await service.ensureCulture(
          'fr',
          gameDirectory: hdGame.path,
        );

        expect(result.changed, isTrue);
        expect(
          p.normalize(result.receipt!.configPath),
          p.normalize(hdProfile.settings.path),
        );
        expect(
          await hdProfile.settings.readAsString(),
          '$_languageEn\r\n$_localeEn\r\n$_languageFr\r\n',
        );
        expect(
          await standard.settings.readAsString(),
          '$_languageEn\r\n$_localeEn\r\n$_languageEn\r\n',
        );
      },
    );

    test(
      'targets Saved_Global for root client when Saved_GlobalHd also exists',
      () async {
        final localAppData = Directory(p.join(sandbox.path, 'LocalAppData'));
        final standard = await writeProfile(localAppData, 'Saved_Global');
        final hdProfile = await writeProfile(localAppData, 'Saved_GlobalHd');
        final gameRoot = Directory(
          p.join(sandbox.path, 'Neverness To Everness'),
        );
        await gameRoot.create(recursive: true);

        final service = GameLanguageService(localAppData: localAppData.path);
        final result = await service.ensureCulture(
          'fr',
          gameDirectory: gameRoot.path,
        );

        expect(result.changed, isTrue);
        expect(
          p.normalize(result.receipt!.configPath),
          p.normalize(standard.settings.path),
        );
        expect(
          await standard.settings.readAsString(),
          '$_languageEn\r\n$_localeEn\r\n$_languageFr\r\n',
        );
        expect(
          await hdProfile.settings.readAsString(),
          '$_languageEn\r\n$_localeEn\r\n$_languageEn\r\n',
        );
      },
    );

    test('accepts Saved_GlobalHd from Config.ini dataPath', () async {
      final localAppData = Directory(p.join(sandbox.path, 'LocalAppData'));
      final hdProfile = await writeProfile(localAppData, 'Saved_GlobalHd');
      final gameRoot = Directory(p.join(sandbox.path, 'Neverness To Everness'));
      final hdGame = Directory(p.join(gameRoot.path, 'hd'));
      await hdGame.create(recursive: true);
      final config = File(
        p.join(gameRoot.path, 'NTEGlobal', 'UserData', 'Config', 'Config.ini'),
      );
      await config.parent.create(recursive: true);
      await config.writeAsString('[Game]\ndataPath=${hdProfile.root.path}\n');

      final service = GameLanguageService(localAppData: localAppData.path);
      final result = await service.ensureCulture(
        'fr',
        gameDirectory: hdGame.path,
      );

      expect(result.changed, isTrue);
      expect(
        p.normalize(result.receipt!.configPath),
        p.normalize(hdProfile.settings.path),
      );
      expect(_languageEs, isNotEmpty);
    });
  });

  group('GamePlatformService official launcher workingDirectory', () {
    test('uses the parent directory of NTEGlobalLauncher.exe', () {
      final exe = p.join(
        'D:',
        'Jogos',
        'Neverness To Everness',
        'NTEGlobalLauncher.exe',
      );
      expect(
        GamePlatformService.officialLauncherWorkingDirectory(exe),
        p.join('D:', 'Jogos', 'Neverness To Everness'),
      );
    });
  });

  group('InstallationService structured directory rejection (issue #62)', () {
    test(
      'reports missingClient when only NTEGlobalLauncher.exe is present',
      () async {
        final dir = Directory(p.join(sandbox.path, 'LauncherOnly'));
        await dir.create(recursive: true);
        await File(
          p.join(dir.path, 'NTEGlobalLauncher.exe'),
        ).writeAsBytes(const [77, 90]);

        final result = await installer.inspectGameDirectory(dir.path);

        expect(result.isValid, isFalse);
        expect(
          result.rejection!.code,
          GameDirectoryRejectionCode.missingClient,
        );
        expect(result.rejection!.missingMarkers, ['HTGame.exe']);
        expect(result.rejection!.userMessage, contains('HTGame.exe'));
      },
    );

    test(
      'accepts split client-only installation when only HTGame.exe is present',
      () async {
        final dir = await _createClientExecutable(
          Directory(p.join(sandbox.path, 'ClientOnly')),
        );

        final result = await installer.inspectGameDirectory(dir.path);

        expect(result.isValid, isTrue);
        expect(
          result.resolution!.gameDirectory,
          p.normalize(p.absolute(dir.path)),
        );
        expect(result.resolution!.isSplitInstallation, isTrue);
        expect(result.resolution!.launcherExecutable, isNull);
      },
    );

    test('reports missingBoth when neither marker is present', () async {
      final dir = Directory(p.join(sandbox.path, 'EmptyFolder'));
      await dir.create(recursive: true);

      final result = await installer.inspectGameDirectory(dir.path);

      expect(result.isValid, isFalse);
      expect(result.rejection!.code, GameDirectoryRejectionCode.missingBoth);
      expect(result.rejection!.missingMarkers, [
        'HTGame.exe',
        'NTEGlobalLauncher.exe',
      ]);
    });

    test('reports notFound when folder does not exist', () async {
      final result = await installer.inspectGameDirectory(
        p.join(sandbox.path, 'DoesNotExist'),
      );

      expect(result.isValid, isFalse);
      expect(result.rejection!.code, GameDirectoryRejectionCode.notFound);
    });
  });
}
