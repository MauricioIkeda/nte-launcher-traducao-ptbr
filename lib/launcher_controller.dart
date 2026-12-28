import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';

import 'core/app_paths.dart';
import 'core/launcher_log.dart';
import 'models/app_update_manifest.dart';
import 'models/loaded_translation_manifest.dart';
import 'models/pre_installation_check.dart';
import 'models/translation_installation.dart';
import 'models/translation_manifest.dart';
import 'services/app_update_service.dart';
import 'services/download_service.dart';
import 'services/diagnostic_service.dart';
import 'services/elevation_service.dart';
import 'services/game_directory_discovery_service.dart';
import 'services/game_platform_service.dart';
import 'services/installation_service.dart';
import 'services/legacy_migration_service.dart';
import 'services/manifest_repository.dart';
import 'services/pre_installation_service.dart';
import 'services/settings_service.dart';
import 'services/translation_verification_service.dart';

enum LauncherStatus {
  starting,
  loadingManifest,
  verifying,
  preparing,
  ready,
  downloading,
  installing,
  updating,
  repairing,
  completed,
  removing,
  error,
}

class LauncherController extends ChangeNotifier {
  LauncherController({
    required this.paths,
    required this.log,
    required this.appUpdates,
    required this.manifests,
    required this.downloads,
    required this.elevation,
    required this.gamePlatforms,
    required this.installer,
    required this.settings,
    required this.verifier,
    required this.migration,
    PreInstallationService? preInstallation,
    DiagnosticService? diagnostics,
    GameDirectoryDiscoveryService? directoryDiscovery,
    this.autoInstall = false,
  }) : preInstallation =
           preInstallation ??
           PreInstallationService(installer: installer, elevation: elevation),
       diagnostics =
           diagnostics ??
           DiagnosticService(paths: paths, log: log, installer: installer),
       directoryDiscovery =
           directoryDiscovery ?? GameDirectoryDiscoveryService();

  final AppPaths paths;
  final LauncherLog log;
  final AppUpdateService appUpdates;
  final ManifestRepository manifests;
  final DownloadService downloads;
  final ElevationService elevation;
  final GamePlatformService gamePlatforms;
  final InstallationService installer;
  final LauncherSettings settings;
  final TranslationVerificationService verifier;
  final LegacyMigrationService migration;
  final PreInstallationService preInstallation;
  final DiagnosticService diagnostics;
  final GameDirectoryDiscoveryService directoryDiscovery;
  final bool autoInstall;

  LauncherStatus status = LauncherStatus.starting;
  LoadedTranslationManifest? loadedManifest;
  String? gameDirectory;
  String? officialLauncherExecutable;
  GamePlatformInfo? gamePlatform;
  String? persistedInstalledVersion;
  TranslationVerificationResult verification =
      const TranslationVerificationResult.checking();
  String appVersion = '...';
  AppUpdateManifest? availableAppUpdate;
  bool checkingAppUpdate = false;
  bool updatingLauncher = false;
  bool automaticLauncherUpdates = false;
  bool officialLaunchAutomation = false;
  int appUpdateReceivedBytes = 0;
  int appUpdateTotalBytes = 0;
  String? errorMessage;
  String? rejectedGameDirectory;
  String? gameDirectorySelectionError;
  GameDirectoryRejection? gameDirectorySelectionRejection;
  final List<Map<String, Object?>> _recentDirectorySelectionRejections =
      <Map<String, Object?>>[];
  bool validatingGameDirectory = false;
  bool searchingGameDirectory = false;
  PreInstallationReport? preInstallationReport;
  String currentFile = '';
  int receivedBytes = 0;
  int totalBytes = 0;
  int verifiedFiles = 0;
  int verificationTotalFiles = 0;
  bool _cancelRequested = false;
  int _operationGeneration = 0;
  bool _disposed = false;

  TranslationManifest? get manifest => loadedManifest?.manifest;
  ManifestSource? get manifestSource => loadedManifest?.source;
  bool get offlineMode => loadedManifest?.isOffline ?? false;
  String? get installedVersion =>
      verification.detectedVersion ?? verification.receiptVersion;
  bool get mandatoryLauncherUpdatePending =>
      availableAppUpdate?.mandatory == true;
  double get progress {
    if (status == LauncherStatus.verifying) {
      return verificationTotalFiles <= 0
          ? 0
          : (verifiedFiles / verificationTotalFiles).clamp(0, 1);
    }
    return totalBytes <= 0 ? 0 : (receivedBytes / totalBytes).clamp(0, 1);
  }

  bool get _canRunSystemDiscovery =>
      !paths.testing || directoryDiscovery.hasCustomProviders;

  bool get isBusy =>
      validatingGameDirectory ||
      searchingGameDirectory ||
      updatingLauncher ||
      status == LauncherStatus.starting ||
      status == LauncherStatus.loadingManifest ||
      status == LauncherStatus.verifying ||
      status == LauncherStatus.preparing ||
      status == LauncherStatus.downloading ||
      status == LauncherStatus.installing ||
      status == LauncherStatus.updating ||
      status == LauncherStatus.repairing ||
      status == LauncherStatus.removing;
  bool get canChangeGameDirectory =>
      !mandatoryLauncherUpdatePending &&
      !validatingGameDirectory &&
      !searchingGameDirectory &&
      !updatingLauncher &&
      status != LauncherStatus.starting &&
      status != LauncherStatus.loadingManifest &&
      status != LauncherStatus.preparing &&
      status != LauncherStatus.downloading &&
      status != LauncherStatus.installing &&
      status != LauncherStatus.updating &&
      status != LauncherStatus.repairing &&
      status != LauncherStatus.removing;
  bool get isInstalled => verification.hasInstalledFiles;
  bool get translationIsCurrent =>
      verification.status == TranslationInstallationStatus.installedCurrent;
  bool get translationUpdateAvailable =>
      verification.status == TranslationInstallationStatus.installedOutdated;
  bool get translationNeedsRepair =>
      verification.needsRepair && verification.receiptVersion != null;
  bool get hasUnmanagedChanges =>
      verification.needsRepair && verification.receiptVersion == null;
  bool get canInstall =>
      !mandatoryLauncherUpdatePending &&
      !isBusy &&
      manifest != null &&
      gameDirectory != null &&
      !hasUnmanagedChanges &&
      verification.status != TranslationInstallationStatus.unverifiable;
  bool get canRemove =>
      !mandatoryLauncherUpdatePending &&
      !isBusy &&
      gameDirectory != null &&
      verification.receiptVersion != null;

  Future<void> initialize() async {
    await diagnostics.syncOfficialLaunchAutomationHistory();
    await diagnostics.record(
      'launcher_initialize_started',
      details: {'autoInstall': autoInstall},
    );
    final operation = ++_operationGeneration;
    status = LauncherStatus.starting;
    verification = const TranslationVerificationResult.checking();
    _notify();
    try {
      await diagnostics.record(
        'launcher_initialize_stage',
        details: {'stage': 'settings'},
      );
      final savedGameDirectory = await settings.getGameDirectory();
      persistedInstalledVersion = await settings.getInstalledVersion();
      automaticLauncherUpdates = await settings.getAutomaticLauncherUpdates();
      officialLaunchAutomation = await settings.getOfficialLaunchAutomation();
      // Force every existing installation away from the unsafe cold
      // /autoplay path, including users who previously enabled the option.
      await settings.setOfficialAutoplay(false);
      // Update the launcher before inspecting the game. A detection or
      // translation error must not prevent a mandatory launcher repair.
      await diagnostics.record(
        'launcher_initialize_stage',
        details: {'stage': 'launcher_update_check'},
      );
      await checkLauncherUpdates();
      if (!_isCurrent(operation)) {
        return;
      }
      final launcherUpdate = availableAppUpdate;
      if (launcherUpdate != null &&
          launcherUpdate.shouldInstallAutomatically(automaticLauncherUpdates)) {
        await installLauncherUpdate();
        return;
      }
      await diagnostics.record(
        'launcher_initialize_stage',
        details: {'stage': 'game_directory_resolution'},
      );
      final savedOfficialLauncher = await settings
          .getOfficialLauncherExecutable();
      var initialSource = _InitialGameDirectorySource.none;
      GameDirectoryResolution? resolvedInitial = savedGameDirectory == null
          ? null
          : await installer.resolveGameDirectory(
              savedGameDirectory,
              preferredLauncherExecutable: savedOfficialLauncher,
            );
      if (resolvedInitial != null) {
        initialSource = _InitialGameDirectorySource.saved;
      }
      if (resolvedInitial == null) {
        const defaultPath = r'C:\Program Files\Neverness To Everness';
        resolvedInitial = await installer.resolveGameDirectory(
          defaultPath,
          preferredLauncherExecutable: savedOfficialLauncher,
        );
        if (resolvedInitial != null) {
          initialSource = _InitialGameDirectorySource.defaultPath;
        }
      }
      if (resolvedInitial == null && _canRunSystemDiscovery) {
        final discovered = await directoryDiscovery.discover(
          installer: installer,
          includeMultiDriveScan: true,
        );
        resolvedInitial = discovered.resolution;
        if (resolvedInitial != null) {
          initialSource = _InitialGameDirectorySource.autoDiscovery;
        }
      }
      if (resolvedInitial != null) {
        gameDirectory = resolvedInitial.gameDirectory;
        // A saved folder that is temporarily unavailable (e.g. an external
        // drive disconnected) must never be overwritten by a fallback found
        // through the default path or auto-discovery: the fallback is used
        // only for this session.
        final mayPersist =
            initialSource == _InitialGameDirectorySource.saved ||
            savedGameDirectory == null;
        if (mayPersist) {
          await _persistOfficialLauncherForResolution(resolvedInitial);
        } else {
          officialLauncherExecutable = resolvedInitial.isSplitInstallation
              ? resolvedInitial.launcherExecutable
              : null;
        }
        if (initialSource == _InitialGameDirectorySource.saved &&
            resolvedInitial.wasAdjusted) {
          await settings.setGameDirectory(gameDirectory!);
          await log.info(
            'Pasta do jogo normalizada de $savedGameDirectory para '
            '$gameDirectory.',
          );
        } else if (savedGameDirectory == null) {
          await settings.setGameDirectory(gameDirectory!);
        } else if (!mayPersist) {
          await log.info(
            'Pasta salva $savedGameDirectory indisponível; usando '
            '$gameDirectory apenas nesta sessão (preferência preservada).',
          );
        }
      } else {
        gameDirectory = null;
        officialLauncherExecutable = savedOfficialLauncher;
      }
      if (!_isCurrent(operation)) {
        return;
      }
      if (gameDirectory != null) {
        await diagnostics.record(
          'launcher_initialize_stage',
          details: {'stage': 'platform_detection'},
        );
        await _detectGamePlatform(operation);
      }

      await diagnostics.record(
        'launcher_initialize_stage',
        details: {'stage': 'manifest_load'},
      );
      status = LauncherStatus.loadingManifest;
      _notify();
      loadedManifest = await manifests.load();
      if (!_isCurrent(operation)) {
        return;
      }
      totalBytes = manifest?.totalBytes ?? 0;
      await diagnostics.record(
        'launcher_initialize_stage',
        details: {'stage': 'translation_recovery'},
      );
      if (loadedManifest != null && gameDirectory != null) {
        final recovery = await installer.recoverAbandoned(
          gameDirectory!,
          manifest!,
        );
        if (!recovery.complete) {
          verification = TranslationVerificationResult(
            status: TranslationInstallationStatus.unverifiable,
            error:
                'Operação abandonada requer diagnóstico: '
                '${recovery.unresolvedPaths.join(', ')}',
          );
        } else {
          await diagnostics.record(
            'launcher_initialize_stage',
            details: {'stage': 'legacy_migration'},
          );
          await migration.migrateWhenProvable(
            gameDirectory: gameDirectory!,
            loadedManifest: loadedManifest!,
          );
          await diagnostics.record(
            'launcher_initialize_stage',
            details: {'stage': 'translation_verification'},
          );
          await _verifyCurrent(operation);
        }
      } else {
        verification = const TranslationVerificationResult(
          status: TranslationInstallationStatus.notInstalled,
        );
      }
      if (!_isCurrent(operation)) {
        return;
      }

      await diagnostics.record(
        'launcher_initialize_stage',
        details: {'stage': 'finalizing'},
      );
      status = LauncherStatus.ready;
      await log.info(
        'Launcher inicializado; estado da tradução: '
        '${verification.status.name}.',
      );
      await diagnostics.record(
        'launcher_initialize_completed',
        details: {
          'verification': verification.status.name,
          'gameDirectory': gameDirectory,
          'platform': gamePlatform?.toDiagnosticJson(),
          'manifestSource': manifestSource?.name,
        },
      );
      _notify();

      if (autoInstall && gameDirectory != null && _requiresWriteOperation) {
        await installOrUpdate(repair: translationNeedsRepair);
        return;
      }
      if (translationUpdateAvailable &&
          loadedManifest?.isAuthoritative == true &&
          gameDirectory != null) {
        await log.info(
          'Atualização automática comprovada: '
          '$installedVersion -> ${manifest!.translationVersion}.',
        );
        await installOrUpdate();
      }
    } catch (error, stackTrace) {
      if (_isCurrent(operation)) {
        await _setError(
          'Não foi possível iniciar o launcher.',
          error,
          stackTrace,
        );
      }
    }
    _notify();
  }

  bool get _requiresWriteOperation =>
      verification.status == TranslationInstallationStatus.notInstalled ||
      verification.status == TranslationInstallationStatus.installedOutdated ||
      translationNeedsRepair;

  Future<void> chooseGameDirectory() async {
    if (!canChangeGameDirectory) {
      return;
    }
    final selected = await FilePicker.getDirectoryPath(
      dialogTitle: 'Selecione a pasta principal de Neverness To Everness',
    );
    if (selected != null) {
      await selectGameDirectory(selected);
    }
  }

  Future<void> selectGameDirectory(String selected) async {
    if (!canChangeGameDirectory) {
      return;
    }

    final candidate = selected.trim();
    await diagnostics.record(
      'game_directory_selection_started',
      details: {'selected': candidate},
    );
    final operation = ++_operationGeneration;
    validatingGameDirectory = true;
    rejectedGameDirectory = candidate;
    gameDirectorySelectionError = null;
    gameDirectorySelectionRejection = null;
    _notify();

    GameDirectoryValidationResult inspection;
    try {
      inspection = await installer.inspectGameDirectory(
        candidate,
        preferredLauncherExecutable: officialLauncherExecutable,
      );
      if (inspection.resolution == null &&
          (inspection.rejection?.isOfficialLauncherDirectory ?? false) &&
          _canRunSystemDiscovery) {
        final discovered = await directoryDiscovery.discover(
          installer: installer,
          seedOfficialLauncherDirectory: candidate,
          includeMultiDriveScan: false,
        );
        if (discovered.resolution != null) {
          inspection = GameDirectoryValidationResult.valid(
            GameDirectoryResolution(
              gameDirectory: discovered.resolution!.gameDirectory,
              launcherExecutable:
                  discovered.resolution!.launcherExecutable ??
                  discovered.discoveredOfficialLauncher,
              selectedDirectory: candidate,
              isSplitInstallation: discovered.resolution!.isSplitInstallation,
            ),
          );
        }
      }
    } catch (error, stackTrace) {
      if (_isCurrent(operation)) {
        validatingGameDirectory = false;
        gameDirectorySelectionError =
            'Não foi possível verificar a pasta selecionada.';
        await log.error(
          'Falha ao validar o diretório candidato $candidate: '
          '$error\n$stackTrace',
        );
        _notify();
      }
      return;
    }

    if (!_isCurrent(operation)) {
      return;
    }

    final resolution = inspection.resolution;
    if (resolution == null) {
      final rejection = inspection.rejection;
      validatingGameDirectory = false;
      gameDirectorySelectionRejection = rejection;
      gameDirectorySelectionError =
          rejection?.userMessage ??
          'Não foi possível localizar uma instalação completa do NTE. '
              'Selecione a pasta principal do jogo ou a pasta NTEGlobal.';
      if (rejection != null) {
        _recentDirectorySelectionRejections.add({
          'at': DateTime.now().toUtc().toIso8601String(),
          ...rejection.toDiagnosticJson(),
        });
        if (_recentDirectorySelectionRejections.length > 5) {
          _recentDirectorySelectionRejections.removeAt(0);
        }
      }
      await diagnostics.record(
        'game_directory_selection_rejected',
        details: {
          'selected': candidate,
          'reason': gameDirectorySelectionError,
          if (rejection != null) 'code': rejection.code.code,
          if (rejection != null) 'missingMarkers': rejection.missingMarkers,
          if (rejection != null)
            'rootHtGameExePresent': rejection.rootHtGameExePresent,
          if (rejection != null)
            'rootHtGameExeSizeBytes': rejection.rootHtGameExeSizeBytes,
          if (rejection != null)
            'isOfficialLauncherDirectory':
                rejection.isOfficialLauncherDirectory,
          if (rejection != null)
            'candidates': [
              for (final item in rejection.candidates) item.toDiagnosticJson(),
            ],
        },
      );
      _notify();
      return;
    }

    validatingGameDirectory = false;
    rejectedGameDirectory = null;
    gameDirectorySelectionError = null;
    gameDirectorySelectionRejection = null;
    verification = const TranslationVerificationResult.checking();
    preInstallationReport = null;
    gamePlatform = null;
    errorMessage = null;
    status = LauncherStatus.verifying;
    gameDirectory = resolution.gameDirectory;
    _notify();

    await settings.setGameDirectory(gameDirectory!);
    await _persistOfficialLauncherForResolution(resolution);
    if (resolution.wasAdjusted) {
      await log.info(
        'Pasta selecionada $candidate normalizada para $gameDirectory.',
      );
    }
    await _detectGamePlatform(operation);
    if (loadedManifest != null && _isCurrent(operation)) {
      await _verifyCurrent(operation);
    }
    if (_isCurrent(operation)) {
      status = LauncherStatus.ready;
      await diagnostics.record(
        'game_directory_selection_completed',
        details: {
          'selected': candidate,
          'normalized': gameDirectory,
          'wasAdjusted': resolution.wasAdjusted,
          'isSplitInstallation': resolution.isSplitInstallation,
          'officialLauncherExecutable': officialLauncherExecutable,
          'platform': gamePlatform?.toDiagnosticJson(),
        },
      );
      _notify();
    }
  }

  Future<void> _persistOfficialLauncherForResolution(
    GameDirectoryResolution resolution,
  ) async {
    if (resolution.isSplitInstallation) {
      final launcher = resolution.launcherExecutable;
      if (launcher != null && launcher.trim().isNotEmpty) {
        officialLauncherExecutable = launcher;
        await settings.setOfficialLauncherExecutable(launcher);
      } else {
        officialLauncherExecutable = null;
        await settings.clearOfficialLauncherExecutable();
      }
    } else {
      officialLauncherExecutable = null;
      await settings.clearOfficialLauncherExecutable();
    }
  }

  Future<bool> autoDetectGameDirectory() async {
    if (!canChangeGameDirectory) {
      return false;
    }

    final operation = ++_operationGeneration;
    searchingGameDirectory = true;
    gameDirectorySelectionError = null;
    gameDirectorySelectionRejection = null;
    _notify();

    await diagnostics.record(
      'game_directory_autodetect_started',
      details: {'seed': rejectedGameDirectory},
    );

    GameDirectoryDiscoveryResult discovered;
    try {
      discovered = await directoryDiscovery.discover(
        installer: installer,
        seedOfficialLauncherDirectory: rejectedGameDirectory,
        includeMultiDriveScan: true,
      );
    } catch (error, stackTrace) {
      if (_isCurrent(operation)) {
        searchingGameDirectory = false;
        gameDirectorySelectionError =
            'Não foi possível concluir a busca automática nos discos.';
        await log.error(
          'Falha na busca automática da instalação do NTE: $error\n$stackTrace',
        );
        _notify();
      }
      return false;
    }

    if (!_isCurrent(operation)) {
      return false;
    }

    final resolution = discovered.resolution;
    if (resolution == null) {
      searchingGameDirectory = false;
      gameDirectorySelectionError =
          'A busca automática não encontrou uma instalação do NTE no '
          'Registro, Steam, Epic ou pastas comuns dos discos. Use '
          '"Escolher outra pasta" e selecione a pasta que contém Client.';
      await diagnostics.record(
        'game_directory_autodetect_not_found',
        details: discovered.toDiagnosticJson(),
      );
      _notify();
      return false;
    }

    searchingGameDirectory = false;
    rejectedGameDirectory = null;
    gameDirectorySelectionError = null;
    gameDirectorySelectionRejection = null;
    verification = const TranslationVerificationResult.checking();
    preInstallationReport = null;
    gamePlatform = null;
    errorMessage = null;
    status = LauncherStatus.verifying;
    gameDirectory = resolution.gameDirectory;
    _notify();

    await settings.setGameDirectory(gameDirectory!);
    await _persistOfficialLauncherForResolution(resolution);
    await log.info(
      'Instalação do NTE localizada automaticamente em $gameDirectory.',
    );
    await _detectGamePlatform(operation);
    if (loadedManifest != null && _isCurrent(operation)) {
      await _verifyCurrent(operation);
    }
    if (_isCurrent(operation)) {
      status = LauncherStatus.ready;
      await diagnostics.record(
        'game_directory_autodetect_completed',
        details: {
          ...discovered.toDiagnosticJson(),
          'platform': gamePlatform?.toDiagnosticJson(),
        },
      );
      _notify();
    }
    return true;
  }

  Future<void> verifyAgain() async {
    if (isBusy || gameDirectory == null || loadedManifest == null) {
      return;
    }
    final operation = ++_operationGeneration;
    await _verifyCurrent(operation);
    if (_isCurrent(operation)) {
      status = LauncherStatus.ready;
      _notify();
    }
  }

  Future<void> _verifyCurrent(int operation) async {
    final directory = gameDirectory;
    final loaded = loadedManifest;
    if (directory == null || loaded == null) {
      return;
    }
    final directorySnapshot = directory;
    final manifestSnapshot = loaded;
    status = LauncherStatus.verifying;
    verification = const TranslationVerificationResult.checking();
    verifiedFiles = 0;
    verificationTotalFiles = loaded.manifest.files.length;
    currentFile = '';
    _notify();
    final result = await verifier.verify(
      loadedManifest: manifestSnapshot,
      gameDirectory: directorySnapshot,
      isCancelled: () =>
          !_isCurrent(operation) ||
          gameDirectory != directorySnapshot ||
          loadedManifest != manifestSnapshot,
      onProgress: (file, verified, total) {
        if (!_isCurrent(operation) ||
            gameDirectory != directorySnapshot ||
            loadedManifest != manifestSnapshot) {
          return;
        }
        currentFile = file;
        verifiedFiles = verified;
        verificationTotalFiles = total;
        _notify();
      },
    );
    if (!_isCurrent(operation) ||
        gameDirectory != directorySnapshot ||
        loadedManifest != manifestSnapshot) {
      return;
    }
    verification = result;
    currentFile = '';
    if (result.status == TranslationInstallationStatus.notInstalled &&
        persistedInstalledVersion != null) {
      await log.info(
        'Versão persistida $persistedInstalledVersion não foi confirmada '
        'pelo disco e será descartada.',
      );
      await settings.clearInstalledVersion();
      persistedInstalledVersion = null;
    } else if (result.isVerified && result.detectedVersion != null) {
      persistedInstalledVersion = result.detectedVersion;
      await settings.setInstalledVersion(result.detectedVersion!);
    }
    final versionDllMissing = result.missingFiles.any(
      (relative) =>
          relative
              .replaceAll('\\', '/')
              .toLowerCase()
              .endsWith('/version.dll') ||
          relative.toLowerCase() == 'version.dll',
    );
    final previouslyManaged =
        result.receiptVersion != null ||
        persistedInstalledVersion != null ||
        result.validFiles.isNotEmpty ||
        result.modifiedFiles.isNotEmpty;
    if (versionDllMissing && previouslyManaged) {
      await log.info(
        'Telemetria: version.dll ausente em instalação previamente gerenciada '
        '(${result.status.name}) em $directorySnapshot.',
      );
      await diagnostics.record(
        'version_dll_missing_detected',
        details: {
          'gameDirectory': directorySnapshot,
          'verificationStatus': result.status.name,
          'receiptVersion': result.receiptVersion,
          'persistedInstalledVersion': persistedInstalledVersion,
          'validFilesCount': result.validFiles.length,
          'missingFiles': result.missingFiles,
          'modifiedFilesCount': result.modifiedFiles.length,
        },
      );
    }
    await log.info(
      'Verificação concluída: ${result.status.name}; '
      '${result.validFiles.length} válidos, '
      '${result.missingFiles.length} ausentes, '
      '${result.modifiedFiles.length} modificados.',
    );
  }

  Future<void> installOrUpdate({bool repair = false}) async {
    if (mandatoryLauncherUpdatePending) {
      await installLauncherUpdate();
      return;
    }
    final selectedManifest = manifest;
    final selectedGameDirectory = gameDirectory;
    final selectedLoadedManifest = loadedManifest;
    if (selectedManifest == null ||
        selectedLoadedManifest == null ||
        selectedGameDirectory == null ||
        isBusy ||
        hasUnmanagedChanges) {
      return;
    }
    if (translationUpdateAvailable && !selectedLoadedManifest.isAuthoritative) {
      await _setError(
        'Atualização bloqueada.',
        const InstallationException(
          'Um manifesto offline não pode provocar atualização ou downgrade.',
        ),
        StackTrace.current,
      );
      _notify();
      return;
    }

    final operation = ++_operationGeneration;
    final operationName = repair
        ? 'repair'
        : translationUpdateAvailable
        ? 'update'
        : 'install';
    await diagnostics.record(
      'translation_operation_started',
      details: {
        'operation': operationName,
        'gameDirectory': selectedGameDirectory,
        'targetVersion': selectedManifest.translationVersion,
        'verificationBefore': verification.status.name,
      },
    );
    _cancelRequested = false;
    errorMessage = null;
    currentFile = '';
    receivedBytes = 0;
    totalBytes = selectedManifest.totalBytes;
    preInstallationReport = null;
    status = LauncherStatus.preparing;
    _notify();

    try {
      final report = await preInstallation.run(
        manifest: selectedManifest,
        gameDirectory: selectedGameDirectory,
        downloadDirectory: paths.downloads.path,
      );
      if (!_isCurrent(operation)) {
        return;
      }
      preInstallationReport = report;
      await log.info(
        'Pré-instalação: ${report.passedCount} aprovações, '
        '${report.warningCount} avisos, ${report.failures.length} falhas.',
      );
      if (!report.canProceed) {
        throw InstallationException(report.failureSummary);
      }
      status = LauncherStatus.downloading;
      _notify();
      final stage = await downloads.download(
        selectedManifest,
        onProgress: (received, total, file) {
          if (!_isCurrent(operation)) {
            return;
          }
          receivedBytes = received;
          totalBytes = total;
          currentFile = file;
          _notify();
        },
        isCancelled: () => _cancelRequested || !_isCurrent(operation),
      );
      if (_cancelRequested || !_isCurrent(operation)) {
        throw const DownloadCancelledException();
      }

      status = repair
          ? LauncherStatus.repairing
          : translationUpdateAvailable
          ? LauncherStatus.updating
          : LauncherStatus.installing;
      currentFile = repair
          ? 'Reparando arquivos com segurança'
          : 'Aplicando arquivos com segurança';
      _notify();
      await elevation.ensureWritableOrRestart(
        selectedGameDirectory,
        allowRestart: !autoInstall,
      );
      if (!_isCurrent(operation) ||
          gameDirectory != selectedGameDirectory ||
          loadedManifest != selectedLoadedManifest) {
        throw const InstallationException(
          'O diretório ou o manifesto mudou durante a operação.',
        );
      }
      await installer.install(selectedManifest, stage, selectedGameDirectory);
      persistedInstalledVersion = selectedManifest.translationVersion;
      await settings.setInstalledVersion(selectedManifest.translationVersion);
      await _verifyCurrent(operation);
      if (!translationIsCurrent) {
        throw InstallationException(
          'A validação pós-instalação retornou '
          '${verification.status.name}.',
        );
      }
      receivedBytes = totalBytes;
      currentFile = '';
      status = LauncherStatus.completed;
      await log.info(
        'Operação concluída e verificada para '
        '${selectedManifest.translationVersion}.',
      );
      await diagnostics.record(
        'translation_operation_completed',
        details: {
          'operation': operationName,
          'version': selectedManifest.translationVersion,
          'verificationAfter': verification.status.name,
        },
      );
    } on DownloadCancelledException {
      if (_isCurrent(operation)) {
        status = LauncherStatus.ready;
        currentFile = '';
        await log.info('Download cancelado pelo usuário.');
      }
    } catch (error, stackTrace) {
      if (_isCurrent(operation)) {
        await _setError(
          repair
              ? 'Não foi possível reparar a tradução.'
              : 'Não foi possível instalar a tradução.',
          error,
          stackTrace,
        );
      }
    }
    _notify();
  }

  Future<void> repairTranslation() => installOrUpdate(repair: true);

  void cancelDownload() {
    if (status == LauncherStatus.downloading) {
      _cancelRequested = true;
      currentFile = 'Cancelando...';
      _notify();
    }
  }

  Future<void> removeTranslation() async {
    final directory = gameDirectory;
    if (isBusy || !canRemove || directory == null) {
      return;
    }
    final operation = ++_operationGeneration;
    await diagnostics.record(
      'translation_removal_started',
      details: {
        'gameDirectory': directory,
        'installedVersion': installedVersion,
      },
    );
    status = LauncherStatus.removing;
    errorMessage = null;
    _notify();
    try {
      final result = await installer.uninstall(directory);
      if (!result.complete) {
        throw InstallationException(
          '${result.restoredFiles.isEmpty ? 'Remoção bloqueada antes de alterar arquivos.' : 'Remoção parcial.'} '
          'Arquivos modificados preservados: '
          '${result.preservedModifiedFiles.length}; falhas: '
          '${result.failedFiles.length}. Recibo e backups foram mantidos. '
          'Se instalou uma tradução de teste pelo Studio ou outro gerenciador, '
          'desfaça primeiro essa instalação nele. Não apague arquivos manualmente.',
        );
      }
      await settings.clearInstalledVersion();
      persistedInstalledVersion = null;
      await _verifyCurrent(operation);
      status = LauncherStatus.ready;
      await diagnostics.record(
        'translation_removal_completed',
        details: {
          'gameDirectory': directory,
          'verificationAfter': verification.status.name,
        },
      );
    } catch (error, stackTrace) {
      await _verifyCurrent(operation);
      await _setError(
        'Não foi possível remover completamente a tradução.',
        error,
        stackTrace,
      );
    }
    _notify();
  }

  Future<void> launchGame({bool allowInvalidTranslation = false}) async {
    if (mandatoryLauncherUpdatePending) {
      await installLauncherUpdate();
      return;
    }
    final directory = gameDirectory;
    if (directory == null || isBusy) {
      return;
    }
    final invalid =
        verification.status == TranslationInstallationStatus.incomplete ||
        verification.status == TranslationInstallationStatus.modified ||
        verification.status == TranslationInstallationStatus.unverifiable ||
        verification.status ==
            TranslationInstallationStatus.incompatibleGameBuild;
    if (invalid && !allowInvalidTranslation) {
      errorMessage =
          'A tradução não está íntegra. Repare ou remova a tradução antes '
          'de jogar; você também pode confirmar a abertura por sua conta.';
      status = LauncherStatus.error;
      _notify();
      return;
    }
    try {
      final platform = gamePlatform ?? await gamePlatforms.detect(directory);
      gamePlatform = platform;
      await diagnostics.record(
        'game_launch_started',
        details: {
          'gameDirectory': directory,
          'platform': platform.toDiagnosticJson(),
          'automaticOfficialPlay': officialLaunchAutomation,
          'allowInvalidTranslation': allowInvalidTranslation,
          'verification': verification.status.name,
        },
      );
      await log.info('Abrindo o jogo pela plataforma ${platform.label}.');
      await gamePlatforms.launch(
        platform,
        directory,
        automateOfficialPlay: officialLaunchAutomation,
      );
      await log.info('Jogo acionado com sucesso; encerrando o launcher.');
      await diagnostics.record(
        'game_launch_dispatched',
        details: {
          'platform': platform.toDiagnosticJson(),
          'automaticOfficialPlay': officialLaunchAutomation,
        },
      );
      await Future<void>.delayed(const Duration(milliseconds: 350));
      exit(0);
    } catch (error, stackTrace) {
      await _setError('Não foi possível abrir o jogo.', error, stackTrace);
      _notify();
    }
  }

  Future<void> checkLauncherUpdates() async {
    if (checkingAppUpdate || updatingLauncher) {
      return;
    }
    checkingAppUpdate = true;
    _notify();
    try {
      appVersion = await appUpdates.currentVersion();
      availableAppUpdate = await appUpdates.check();
    } catch (error, stackTrace) {
      await log.error(
        'Não foi possível verificar atualizações do launcher.',
        error: error,
        stackTrace: stackTrace,
      );
    } finally {
      checkingAppUpdate = false;
      _notify();
    }
  }

  Future<void> setAutomaticLauncherUpdates(bool value) async {
    automaticLauncherUpdates = value;
    await settings.setAutomaticLauncherUpdates(value);
    _notify();
  }

  Future<void> setOfficialLaunchAutomation(bool value) async {
    officialLaunchAutomation = value;
    await settings.setOfficialLaunchAutomation(value);
    await log.info(
      'Play automático do launcher oficial '
      '${value ? 'ativado' : 'desativado'}.',
    );
    _notify();
  }

  Future<void> installLauncherUpdate() async {
    final update = availableAppUpdate;
    if (update == null || updatingLauncher) {
      return;
    }
    updatingLauncher = true;
    appUpdateReceivedBytes = 0;
    appUpdateTotalBytes = update.installerSize;
    errorMessage = null;
    _notify();
    try {
      final installer = await appUpdates.downloadInstaller(
        update,
        onProgress: (received, total) {
          appUpdateReceivedBytes = received;
          appUpdateTotalBytes = total;
          _notify();
        },
      );
      await appUpdates.startInstaller(installer);
      await log.info(
        'Instalador ${update.version} iniciado; encerrando launcher.',
      );
      await Future<void>.delayed(const Duration(milliseconds: 350));
      exit(0);
    } catch (error, stackTrace) {
      updatingLauncher = false;
      await _setError(
        'Não foi possível atualizar o launcher.',
        error,
        stackTrace,
      );
      _notify();
    }
  }

  Future<void> _detectGamePlatform(int operation) async {
    final directory = gameDirectory;
    if (directory == null) {
      gamePlatform = null;
      return;
    }
    final detected = await gamePlatforms.detect(
      directory,
      officialLauncherExecutable: officialLauncherExecutable,
    );
    if (_isCurrent(operation) && gameDirectory == directory) {
      gamePlatform = detected;
      await log.info('Plataforma detectada: ${detected.label}.');
    }
  }

  void clearError() {
    errorMessage = null;
    status = LauncherStatus.ready;
    _notify();
  }

  Future<File> exportDiagnostics({bool reveal = true}) async {
    final file = await diagnostics.export(
      launcherState: {
        'launcherVersion': appVersion,
        'status': status.name,
        'gameDirectory': gameDirectory,
        'officialLauncherExecutable': officialLauncherExecutable,
        'platform': gamePlatform?.toDiagnosticJson(),
        'manifestSource': manifestSource?.name,
        'availableTranslationVersion': manifest?.translationVersion,
        'installedTranslationVersion': installedVersion,
        'verificationStatus': verification.status.name,
        'verification': {
          'status': verification.status.name,
          'detectedVersion': verification.detectedVersion,
          'receiptVersion': verification.receiptVersion,
          'validFiles': verification.validFiles,
          'missingFiles': verification.missingFiles,
          'modifiedFiles': verification.modifiedFiles,
          'unverifiableFiles': verification.unverifiableFiles,
          'managedDirectory': verification.managedDirectory,
          'error': verification.error?.toString(),
        },
        'offlineMode': offlineMode,
        'settings': {
          'automaticLauncherUpdates': automaticLauncherUpdates,
          'officialLaunchAutomation': officialLaunchAutomation,
        },
        'launcherUpdate': {
          'checking': checkingAppUpdate,
          'installing': updatingLauncher,
          'availableVersion': availableAppUpdate?.version,
          'mandatory': availableAppUpdate?.mandatory,
          'installerSize': availableAppUpdate?.installerSize,
          'receivedBytes': appUpdateReceivedBytes,
          'totalBytes': appUpdateTotalBytes,
        },
        'operation': {
          'currentFile': currentFile,
          'receivedBytes': receivedBytes,
          'totalBytes': totalBytes,
          'verifiedFiles': verifiedFiles,
          'verificationTotalFiles': verificationTotalFiles,
          'cancelRequested': _cancelRequested,
        },
        'directorySelection': {
          'validating': validatingGameDirectory,
          'rejectedDirectory': rejectedGameDirectory,
          'error': gameDirectorySelectionError,
          'rejection': gameDirectorySelectionRejection?.toDiagnosticJson(),
          'recentRejections': List<Map<String, Object?>>.unmodifiable(
            _recentDirectorySelectionRejections,
          ),
        },
        'preInstallationChecks': [
          for (final check in preInstallationReport?.checks ?? const [])
            {
              'id': check.id,
              'status': check.status.name,
              'detail': check.detail,
            },
        ],
        'lastError': errorMessage,
      },
      gameDirectory: gameDirectory,
      gamePlatform: gamePlatform,
      manifest: manifest,
      officialLauncherExecutable: officialLauncherExecutable,
    );
    if (reveal && Platform.isWindows) {
      await Process.start('explorer.exe', ['/select,', file.path]);
    }
    return file;
  }

  Future<void> _setError(
    String context,
    Object error,
    StackTrace stackTrace,
  ) async {
    errorMessage = '$context\n${_friendlyError(error)}';
    status = LauncherStatus.error;
    await log.error(context, error: error, stackTrace: stackTrace);
    await diagnostics.record(
      'launcher_error',
      details: {
        'context': context,
        'errorType': error.runtimeType.toString(),
        'error': error.toString(),
        'status': status.name,
        'gameDirectory': gameDirectory,
        'platform': gamePlatform?.toDiagnosticJson(),
      },
    );
  }

  String _friendlyError(Object error) {
    if (error is HandshakeException) {
      return 'Falha ao validar a conexão segura. Consulte o log.';
    }
    if (error is SocketException) {
      return 'Sem conexão com a internet ou endereço indisponível.';
    }
    if (error is HttpException) {
      return error.message;
    }
    return error.toString();
  }

  bool _isCurrent(int operation) =>
      !_disposed && operation == _operationGeneration;

  void _notify() {
    if (!_disposed) {
      notifyListeners();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _operationGeneration++;
    super.dispose();
  }
}

enum _InitialGameDirectorySource { none, saved, defaultPath, autoDiscovery }
