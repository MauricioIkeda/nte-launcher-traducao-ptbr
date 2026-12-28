import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../core/app_paths.dart';
import '../core/launcher_log.dart';
import '../models/install_receipt.dart';
import '../models/translation_manifest.dart';
import 'file_integrity_service.dart';
import 'game_directory_discovery_service.dart';
import 'game_language_service.dart';
import 'receipt_repository.dart';
import 'safe_path_service.dart';

class InstallationService {
  InstallationService(
    this.paths,
    this.log, {
    FileIntegrityService? integrity,
    SafePathService? safePaths,
    ReceiptRepository? receipts,
    GameLanguageService? gameLanguage,
    this.afterDestinationReplaced,
  }) : integrity = integrity ?? FileIntegrityService(),
       safePaths = safePaths ?? SafePathService(),
       gameLanguage = gameLanguage ?? GameLanguageService(),
       receipts =
           receipts ??
           ReceiptRepository(paths, log, safePaths ?? SafePathService());

  static const gameExecutable = 'NTEGlobalLauncher.exe';
  static const alternateGameExecutable = 'NTE Global Launcher.exe';
  static const _launcherDirectories = ['', 'NTEGlobal', 'NTE Global'];
  static const _clientExecutableSegments = [
    'Client',
    'WindowsNoEditor',
    'HT',
    'Binaries',
    'Win64',
    'HTGame.exe',
  ];
  static const _hdDirectoryName = 'hd';
  static const _fhdDirectoryName = 'fhd';
  static const _uhdDirectoryName = 'uhd';
  static const _knownVariantDirectoryNames = <String>[
    _hdDirectoryName,
    _fhdDirectoryName,
    _uhdDirectoryName,
  ];
  static const _ignoredVariantSubfolders = <String>{
    'nteglobal',
    'client',
    'engine',
    'userdata',
    'config',
    'driver',
    'i18n',
    'locales',
    'plugins',
    'resfilesm',
  };

  final AppPaths paths;
  final LauncherLog log;
  final FileIntegrityService integrity;
  final SafePathService safePaths;
  final ReceiptRepository receipts;
  final GameLanguageService gameLanguage;
  final Future<void> Function(File destination)? afterDestinationReplaced;

  Future<bool> hasReceipt(String gameDirectory) async =>
      (await receipts.read(gameDirectory)).receipt != null;

  Future<bool> isValidGameDirectory(
    String path, {
    String? preferredLauncherExecutable,
  }) async =>
      await resolveGameDirectory(
        path,
        preferredLauncherExecutable: preferredLauncherExecutable,
      ) !=
      null;

  static String _compactName(String directoryPath) => p
      .basename(p.normalize(p.absolute(directoryPath)))
      .replaceAll(RegExp(r'[\s_-]+'), '')
      .toLowerCase();

  /// Returns `'hd'`, `'fhd'` or `null` when [gameDirectory] is one of the
  /// known client variant subfolders.
  static String? clientVariantName(String? gameDirectory) {
    final trimmed = gameDirectory?.trim();
    if (trimmed == null || trimmed.isEmpty) {
      return null;
    }
    final compact = _compactName(trimmed);
    if (_knownVariantDirectoryNames.contains(compact)) {
      return compact;
    }
    return null;
  }

  /// Returns true when [gameDirectory] points to an `hd` client subfolder.
  static bool isHdClientDirectory(String? gameDirectory) =>
      clientVariantName(gameDirectory) == _hdDirectoryName;

  /// Returns true when [gameDirectory] points to an `fhd` client subfolder.
  static bool isFhdClientDirectory(String? gameDirectory) =>
      clientVariantName(gameDirectory) == _fhdDirectoryName;

  /// Returns true when [gameDirectory] points to a `uhd` client subfolder.
  static bool isUhdClientDirectory(String? gameDirectory) =>
      clientVariantName(gameDirectory) == _uhdDirectoryName;

  /// Returns true when [gameDirectory] is a known client variant subfolder
  /// (`hd`, `fhd` or `uhd`).
  static bool isClientVariantDirectory(String? gameDirectory) =>
      clientVariantName(gameDirectory) != null;

  static bool _parentHostsOfficialLauncherSync(String directory) {
    final parent = p.dirname(directory);
    if (parent == directory) return false;
    final compact = _compactName(directory);
    if (compact == 'nteglobal') return false;
    // Only consider parent for dynamic variant subfolders when this folder
    // actually contains the real game client executable.
    if (!_clientExecutableFile(directory).existsSync()) {
      return false;
    }
    for (final marker in const [
      'NTEGlobal',
      'NTE Global',
      gameExecutable,
      alternateGameExecutable,
    ]) {
      final candidate = p.join(parent, marker);
      if (Directory(candidate).existsSync() || File(candidate).existsSync()) {
        return true;
      }
    }
    return false;
  }

  /// Returns the directories where `NTEGlobal` / `NTEGlobalLauncher.exe` and
  /// store manifests may live for [gameDirectory].
  ///
  /// For variant installations (`<root>/hd/Client/...`, `<root>/fhd/Client/...`,
  /// etc.), the game client sits inside the variant subfolder while
  /// `NTEGlobalLauncher.exe`, `NTEGlobal/`, and Steam/Epic store manifests
  /// remain in `<root>`. For split installations, [officialLauncherPath]
  /// contributes its own directory (and parent when inside `NTEGlobal`).
  static List<String> launcherSearchRoots(
    String gameDirectory, {
    String? officialLauncherPath,
  }) {
    final normalized = p.normalize(p.absolute(gameDirectory));
    final roots = <String>[normalized];
    final seen = <String>{normalized.toLowerCase()};

    void addRoot(String value) {
      final norm = p.normalize(p.absolute(value));
      if (seen.add(norm.toLowerCase())) {
        roots.add(norm);
      }
    }

    final parent = p.dirname(normalized);
    if (parent != normalized &&
        (isClientVariantDirectory(normalized) ||
            _parentHostsOfficialLauncherSync(normalized))) {
      addRoot(parent);
    }

    final trimmedLauncher = officialLauncherPath?.trim();
    if (trimmedLauncher != null && trimmedLauncher.isNotEmpty) {
      final launcherNorm = p.normalize(p.absolute(trimmedLauncher));
      final launcherDir = launcherNorm.toLowerCase().endsWith('.exe')
          ? p.dirname(launcherNorm)
          : launcherNorm;
      addRoot(launcherDir);
      if (_compactName(launcherDir) == 'nteglobal') {
        final launcherParent = p.dirname(launcherDir);
        if (launcherParent != launcherDir) {
          addRoot(launcherParent);
        }
      }
    }

    return roots;
  }

  /// True when [path]'s basename is an allowed official launcher executable
  /// (`NTEGlobalLauncher.exe` or `NTE Global Launcher.exe`).
  static bool isOfficialLauncherExecutableName(String path) {
    final name = p.basename(path.trim()).toLowerCase();
    return name == gameExecutable.toLowerCase() ||
        name == alternateGameExecutable.toLowerCase();
  }

  static File _clientExecutableFile(String root) =>
      File(p.joinAll([root, ..._clientExecutableSegments]));

  /// Walks up to 6 parent directories from [directory] looking for a valid
  /// client root (`<ancestor>\Client\WindowsNoEditor\HT\Binaries\Win64\HTGame.exe`).
  static Future<String?> _findAncestorClientRoot(String directory) async {
    var current = p.normalize(p.absolute(directory));
    for (var depth = 0; depth < 6; depth++) {
      final parent = p.dirname(current);
      if (parent == current) {
        break;
      }
      current = parent;
      if (await _clientExecutableFile(current).exists()) {
        return current;
      }
    }
    return null;
  }

  /// Safely checks immediate child directories (depth 1, no blind recursion)
  /// under [root] for any variant subfolder containing the real client
  /// executable.
  static Future<List<String>> _discoverImmediateVariantSubfolders(
    String root,
  ) async {
    final directory = Directory(root);
    if (!await directory.exists()) {
      return const [];
    }
    final found = <String>[];
    try {
      await for (final entity in directory.list(followLinks: false)) {
        // Per-entry resilience: a permission/IO error on one subfolder must
        // not discard valid variants already found.
        try {
          if (entity is! Directory) continue;
          final compact = _compactName(entity.path);
          if (compact.isEmpty || _ignoredVariantSubfolders.contains(compact)) {
            continue;
          }
          if (await _clientExecutableFile(entity.path).exists()) {
            found.add(p.normalize(p.absolute(entity.path)));
          }
        } on FileSystemException {
          continue;
        }
      }
    } on FileSystemException {
      // Keep whatever was found before the listing failed.
    }
    found.sort((a, b) => a.toLowerCase().compareTo(b.toLowerCase()));
    return found;
  }

  Future<GameDirectoryResolution?> resolveGameDirectory(
    String path, {
    String? preferredLauncherExecutable,
  }) async => (await inspectGameDirectory(
    path,
    preferredLauncherExecutable: preferredLauncherExecutable,
  )).resolution;

  Future<GameDirectoryValidationResult> inspectGameDirectory(
    String path, {
    String? preferredLauncherExecutable,
  }) async {
    final selected = path.trim();
    if (selected.isEmpty) {
      return const GameDirectoryValidationResult.rejected(
        GameDirectoryRejection(
          selectedDirectory: '',
          code: GameDirectoryRejectionCode.emptyPath,
          missingMarkers: ['HTGame.exe', gameExecutable],
          candidates: [],
          userMessage: 'Nenhuma pasta do jogo foi informada.',
        ),
      );
    }

    var selectedDirectory = p.normalize(p.absolute(selected));
    final selectedAsFile = File(selectedDirectory);
    if (await selectedAsFile.exists()) {
      selectedDirectory = p.dirname(selectedDirectory);
    }

    if (!await Directory(selectedDirectory).exists()) {
      return GameDirectoryValidationResult.rejected(
        GameDirectoryRejection(
          selectedDirectory: selectedDirectory,
          code: GameDirectoryRejectionCode.notFound,
          missingMarkers: const ['HTGame.exe', gameExecutable],
          candidates: const [],
          userMessage: 'A pasta selecionada não existe.',
        ),
      );
    }

    final compactName = _compactName(selectedDirectory);
    final candidates = <String>[];
    final seenCandidates = <String>{};

    void addCandidate(String value) {
      final normalized = p.normalize(p.absolute(value));
      if (seenCandidates.add(normalized.toLowerCase())) {
        candidates.add(normalized);
      }
    }

    // 1. If the user selected a subfolder inside the client tree (e.g. Client,
    // WindowsNoEditor, HT, Binaries, Win64, or a file inside it), climb up to
    // the valid client root automatically.
    final ancestorClientRoot = await _findAncestorClientRoot(selectedDirectory);
    if (ancestorClientRoot != null) {
      addCandidate(ancestorClientRoot);
    }

    // 2. If the user directly selected a known variant folder (hd/fhd), check
    // it first; otherwise inspect the selected folder (and parent when
    // NTEGlobal was chosen), respecting Config.ini Category/gameList/paths and
    // immediate variant subfolders.
    if (isClientVariantDirectory(selectedDirectory)) {
      addCandidate(selectedDirectory);
    } else {
      final roots = <String>[selectedDirectory];
      if (compactName == 'nteglobal') {
        final parent = p.dirname(selectedDirectory);
        if (parent != selectedDirectory) {
          roots.add(parent);
        }
      }

      for (final root in roots.toSet()) {
        final config =
            await GameDirectoryDiscoveryService.readOfficialLauncherConfig(
              root,
            );
        final category = config.category;
        final variantOrder = <String>[
          if (category != null &&
              category.isNotEmpty &&
              !_ignoredVariantSubfolders.contains(category))
            category,
          ...config.gameListVariants,
          ..._knownVariantDirectoryNames,
        ];

        if (category != null && category.isNotEmpty) {
          addCandidate(p.join(root, category));
          addCandidate(root);
        } else {
          addCandidate(root);
        }

        for (final variant in variantOrder) {
          addCandidate(p.join(root, variant));
        }

        // Also check any explicit absolute directory configured in Config.ini.
        for (final configuredPath in config.configuredPaths) {
          addCandidate(configuredPath);
          if (category != null && category.isNotEmpty) {
            addCandidate(p.join(configuredPath, category));
          }
          for (final variant in _knownVariantDirectoryNames) {
            addCandidate(p.join(configuredPath, variant));
          }
        }

        // Safe 1-level scan for any other client variant subfolder under root.
        for (final discoveredVariant
            in await _discoverImmediateVariantSubfolders(root)) {
          addCandidate(discoveredVariant);
        }
      }
    }

    // Validate preferredLauncherExecutable if provided (for split installs).
    File? validatedPreferredLauncher;
    final trimmedPreferred = preferredLauncherExecutable?.trim();
    if (trimmedPreferred != null && trimmedPreferred.isNotEmpty) {
      final preferredFile = File(p.normalize(p.absolute(trimmedPreferred)));
      if (isOfficialLauncherExecutableName(preferredFile.path) &&
          await preferredFile.exists()) {
        validatedPreferredLauncher = preferredFile;
      }
    }

    final inspected = <GameDirectoryCandidateDiagnostic>[];
    GameDirectoryCandidateDiagnostic? firstClientOnlyCandidate;

    for (final candidate in candidates) {
      final clientExecutable = _clientExecutableFile(candidate);
      final clientExists = await clientExecutable.exists();
      final localLauncher = await findGameLauncher(candidate);
      final launcherExists = localLauncher != null;
      final diagnostic = GameDirectoryCandidateDiagnostic(
        directory: candidate,
        clientExecutablePath: clientExecutable.path,
        clientExists: clientExists,
        launcherExecutablePath: localLauncher?.path,
        launcherExists: launcherExists,
      );
      inspected.add(diagnostic);

      if (clientExists && launcherExists) {
        return GameDirectoryValidationResult.valid(
          GameDirectoryResolution(
            gameDirectory: candidate,
            launcherExecutable: localLauncher.path,
            selectedDirectory: selectedDirectory,
            isSplitInstallation: false,
          ),
        );
      }

      if (clientExists && firstClientOnlyCandidate == null) {
        firstClientOnlyCandidate = diagnostic;
      }
    }

    // Split installation support: the real game client exists even though
    // NTEGlobalLauncher.exe is not in the same directory tree. Accept it and
    // link to the preferred/external official launcher when available.
    if (firstClientOnlyCandidate != null) {
      final splitLauncher =
          validatedPreferredLauncher ??
          await findGameLauncher(selectedDirectory);
      return GameDirectoryValidationResult.valid(
        GameDirectoryResolution(
          gameDirectory: firstClientOnlyCandidate.directory,
          launcherExecutable: splitLauncher?.path,
          selectedDirectory: selectedDirectory,
          isSplitInstallation: true,
        ),
      );
    }

    // Inspect whether a root HTGame.exe (e.g. the ~35.7 MB launcher component)
    // is present in the rejected directory or its NTEGlobal child.
    File? rootHtGameExe;
    for (final candidateFile in [
      File(p.join(selectedDirectory, 'HTGame.exe')),
      File(p.join(selectedDirectory, 'NTEGlobal', 'HTGame.exe')),
      File(p.join(selectedDirectory, 'NTE Global', 'HTGame.exe')),
    ]) {
      if (await candidateFile.exists()) {
        rootHtGameExe = candidateFile;
        break;
      }
    }
    int? rootHtGameExeSizeBytes;
    if (rootHtGameExe != null) {
      try {
        rootHtGameExeSizeBytes = await rootHtGameExe.length();
      } on FileSystemException {
        rootHtGameExeSizeBytes = null;
      }
    }

    final anyLauncherFound = inspected.any((item) => item.launcherExists);
    final isOfficialLauncherDir =
        compactName == 'nteglobal' || anyLauncherFound || rootHtGameExe != null;

    final GameDirectoryRejectionCode code;
    final List<String> missingMarkers;
    final String userMessage;
    if (isOfficialLauncherDir) {
      code = GameDirectoryRejectionCode.missingClient;
      missingMarkers = const ['HTGame.exe'];
      if (rootHtGameExe != null) {
        final sizeMb = rootHtGameExeSizeBytes == null
            ? ''
            : ' (${(rootHtGameExeSizeBytes / (1024 * 1024)).toStringAsFixed(1)} MB)';
        userMessage =
            'Esta é a pasta do launcher oficial do NTE, não a pasta do cliente '
            'do jogo. O arquivo HTGame.exe encontrado na raiz$sizeMb faz parte '
            'do launcher oficial; o cliente completo fica em '
            'Client\\WindowsNoEditor\\HT\\Binaries\\Win64\\HTGame.exe. '
            'Use "Buscar automaticamente" ou selecione a pasta onde o jogo '
            'foi baixado (ex.: hd, fhd ou outro disco).';
      } else {
        userMessage =
            'Esta é a pasta do launcher oficial do NTE, mas o cliente completo '
            'do jogo (Client\\WindowsNoEditor\\HT\\Binaries\\Win64\\HTGame.exe) '
            'não foi encontrado aqui. Use "Buscar automaticamente" ou selecione '
            'a pasta onde o jogo foi baixado (ex.: hd, fhd ou outro disco).';
      }
    } else {
      code = GameDirectoryRejectionCode.missingBoth;
      missingMarkers = const ['HTGame.exe', gameExecutable];
      userMessage =
          'Não foi possível localizar uma instalação completa do NTE nessa pasta '
          '(Client\\WindowsNoEditor\\HT\\Binaries\\Win64\\HTGame.exe). '
          'Use "Buscar automaticamente" ou selecione a pasta onde o jogo '
          'está instalado.';
    }

    return GameDirectoryValidationResult.rejected(
      GameDirectoryRejection(
        selectedDirectory: selectedDirectory,
        code: code,
        missingMarkers: missingMarkers,
        candidates: List.unmodifiable(inspected),
        userMessage: userMessage,
        rootHtGameExePresent: rootHtGameExe != null,
        rootHtGameExeSizeBytes: rootHtGameExeSizeBytes,
        isOfficialLauncherDirectory: isOfficialLauncherDir,
      ),
    );
  }

  static Future<File?> findGameLauncher(
    String gameDirectory, {
    String? officialLauncherPath,
  }) async {
    final trimmedOfficial = officialLauncherPath?.trim();
    if (trimmedOfficial != null &&
        trimmedOfficial.isNotEmpty &&
        isOfficialLauncherExecutableName(trimmedOfficial)) {
      final explicitFile = File(p.normalize(p.absolute(trimmedOfficial)));
      if (await explicitFile.exists()) {
        return explicitFile;
      }
    }

    final searchRoots = <String>[
      ...launcherSearchRoots(
        gameDirectory,
        officialLauncherPath: officialLauncherPath,
      ),
    ];
    // Also check parent directory for dynamic variant subfolders (e.g. uhd/)
    // only when gameDirectory actually contains the real game client.
    final normalized = p.normalize(p.absolute(gameDirectory));
    final parent = p.dirname(normalized);
    if (parent != normalized &&
        !searchRoots.any((r) => r.toLowerCase() == parent.toLowerCase()) &&
        await _clientExecutableFile(normalized).exists()) {
      searchRoots.add(parent);
    }

    for (final root in searchRoots) {
      for (final directory in _launcherDirectories) {
        for (final executable in const [
          gameExecutable,
          alternateGameExecutable,
        ]) {
          final candidate = File(
            p.joinAll([root, if (directory.isNotEmpty) directory, executable]),
          );
          if (await candidate.exists()) {
            return candidate;
          }
        }
      }
    }
    return null;
  }

  Future<void> install(
    TranslationManifest manifest,
    Directory stage,
    String gameDirectory,
  ) async {
    final resolved = await resolveGameDirectory(gameDirectory);
    if (resolved == null) {
      throw const InstallationException(
        'A instalação completa do NTE não foi encontrada na pasta selecionada.',
      );
    }
    gameDirectory = resolved.gameDirectory;
    final storage = await receipts.storageFor(gameDirectory);
    final operationLock = await _acquireOperationLock(storage);
    try {
      final receiptRead = await receipts.read(gameDirectory);
      if (receiptRead.isInvalid) {
        throw InstallationException(
          'O recibo existente é inválido; a instalação foi bloqueada.',
          cause: receiptRead.error,
        );
      }
      final previousReceipt = receiptRead.receipt;
      await _protectExistingGameContainers(
        manifest,
        gameDirectory,
        previousReceipt,
      );
      await storage.transactions.create(recursive: true);
      final transaction = Directory(
        p.join(
          storage.transactions.path,
          DateTime.now().microsecondsSinceEpoch.toString(),
        ),
      );
      await transaction.create(recursive: true);
      final journal = _TransactionJournal(
        gameDirectory: storage.gameDirectory,
        state: 'prepared',
        entries: [],
      );
      await _writeJournal(transaction, journal);

      Object? originalError;
      StackTrace? originalStack;
      LanguageSwitchResult? languageSwitch;
      try {
        final stageOperation = integrity.startOperation();
        for (final asset in manifest.files) {
          final source = File(p.join(stage.path, asset.name));
          final verified = await stageOperation.verify(
            file: source,
            expectedSize: asset.size,
            expectedSha256: asset.sha256,
          );
          if (!verified.isValid) {
            throw InstallationException(
              'Arquivo de download inválido: ${asset.name} '
              '(${verified.status.name}).',
            );
          }
        }

        final previousByPath = {
          for (final entry
              in previousReceipt?.files ?? const <InstalledFileReceipt>[])
            entry.relativePath.toLowerCase(): entry,
        };
        final receiptEntries = <InstalledFileReceipt>[];
        for (final asset in manifest.files) {
          final relative = safePaths.normalizeRelative(
            asset.relativeDestination,
          );
          final source = File(p.join(stage.path, asset.name));
          final destination = await safePaths.resolveFile(
            gameDirectory,
            relative,
          );
          final transactionBackup = await safePaths.resolveFile(
            p.join(transaction.path, 'previous'),
            relative,
          );
          final destinationExisted = await destination.exists();
          if (destinationExisted) {
            await transactionBackup.parent.create(recursive: true);
            await destination.copy(transactionBackup.path);
          }
          journal.entries.add(
            _TransactionEntry(
              relativePath: relative,
              destinationExisted: destinationExisted,
            ),
          );
          journal.state = 'backups-made';
          await _writeJournal(transaction, journal);

          var original = previousByPath[relative.toLowerCase()];
          if (original == null) {
            if (destinationExisted) {
              final originalSize = await destination.length();
              final originalHash = await integrity.calculateSha256(destination);
              final permanentBackup = await safePaths.resolveFile(
                storage.originals.path,
                relative,
              );
              await permanentBackup.parent.create(recursive: true);
              await destination.copy(permanentBackup.path);
              final backupCheck = await integrity.startOperation().verify(
                file: permanentBackup,
                expectedSize: originalSize,
                expectedSha256: originalHash,
              );
              if (!backupCheck.isValid) {
                throw InstallationException(
                  'Não foi possível validar o backup original de $relative.',
                );
              }
              original = InstalledFileReceipt(
                relativePath: relative,
                installedSize: asset.size,
                installedSha256: asset.sha256,
                originalExisted: true,
                originalSize: originalSize,
                originalSha256: originalHash,
              );
            } else {
              original = InstalledFileReceipt(
                relativePath: relative,
                installedSize: asset.size,
                installedSha256: asset.sha256,
                originalExisted: false,
              );
            }
          }

          await destination.parent.create(recursive: true);
          final temporary = File('${destination.path}.nte-new');
          if (await temporary.exists()) {
            await temporary.delete();
          }
          await source.copy(temporary.path);
          final temporaryCheck = await integrity.startOperation().verify(
            file: temporary,
            expectedSize: asset.size,
            expectedSha256: asset.sha256,
          );
          if (!temporaryCheck.isValid) {
            throw InstallationException(
              'O temporário de $relative falhou na validação.',
            );
          }
          if (await destination.exists()) {
            await destination.delete();
          }
          await temporary.rename(destination.path);
          await afterDestinationReplaced?.call(destination);
          final finalCheck = await integrity.startOperation().verify(
            file: destination,
            expectedSize: asset.size,
            expectedSha256: asset.sha256,
          );
          if (!finalCheck.isValid) {
            throw InstallationException(
              'O destino final de $relative falhou na validação.',
            );
          }
          receiptEntries.add(
            InstalledFileReceipt(
              relativePath: relative,
              installedSize: asset.size,
              installedSha256: asset.sha256,
              originalExisted: original.originalExisted,
              originalSize: original.originalSize,
              originalSha256: original.originalSha256,
            ),
          );
          journal.state = 'files-replaced';
          await _writeJournal(transaction, journal);
        }

        for (final asset in manifest.files) {
          final destination = await safePaths.resolveFile(
            gameDirectory,
            asset.relativeDestination,
          );
          final finalCheck = await integrity.startOperation().verify(
            file: destination,
            expectedSize: asset.size,
            expectedSha256: asset.sha256,
          );
          if (!finalCheck.isValid) {
            throw InstallationException(
              'A validação final falhou para ${asset.name}.',
            );
          }
        }
        journal.state = 'destinations-validated';
        await _writeJournal(transaction, journal);

        final installationCulture = manifest.localization?.installationCulture;
        if (installationCulture != null) {
          languageSwitch = await gameLanguage.ensureCulture(
            installationCulture,
            previous: previousReceipt?.textLanguage,
            gameDirectory: gameDirectory,
          );
          if (languageSwitch.migratedFromCulture != null) {
            await log.info(
              'Migração da tradução hospedada no slot '
              '${languageSwitch.migratedFromCulture} para '
              '$installationCulture concluída na mesma transação; '
              'o recibo anterior será substituído somente após a validação.',
            );
          } else if (languageSwitch.changed) {
            await log.info(
              'Idioma textual do NTE alterado automaticamente para '
              '$installationCulture.',
            );
          } else if (languageSwitch.reason != null) {
            await log.info(
              'Idioma textual não foi alterado automaticamente: '
              '${languageSwitch.reason}',
            );
          }
        }

        await receipts.write(
          gameDirectory,
          InstallReceipt(
            schemaVersion: InstallReceipt.currentSchemaVersion,
            translationVersion: manifest.translationVersion,
            installedAt: DateTime.now().toUtc(),
            gameDirectory: storage.gameDirectory,
            manifestPublishedAt: manifest.publishedAt,
            gameBuildId: manifest.gameBuildId,
            sourceHash: manifest.sourceHash,
            textLanguage:
                languageSwitch?.receipt ?? previousReceipt?.textLanguage,
            files: receiptEntries,
          ),
        );
        journal.state = 'receipt-confirmed';
        await _writeJournal(transaction, journal);
        await transaction.delete(recursive: true);
        await log.info(
          'Tradução ${manifest.translationVersion} instalada e verificada '
          'em ${storage.id.substring(0, 12)}.',
        );
      } catch (error, stackTrace) {
        originalError = error;
        originalStack = stackTrace;
        await log.error(
          'Instalação falhou; iniciando rollback.',
          error: error,
          stackTrace: stackTrace,
        );
        Object? rollbackError;
        if (languageSwitch?.changed == true) {
          final languageRollback = await gameLanguage.restore(
            languageSwitch?.receipt,
          );
          if (!languageRollback.restored) {
            rollbackError = InstallationException(
              'A restauração do idioma textual ficou incompleta: '
              '${languageRollback.reason ?? 'motivo desconhecido'}.',
            );
          }
        }
        try {
          journal.state = 'rollback-started';
          await _writeJournal(transaction, journal);
          await _rollback(transaction, journal);
          journal.state = 'rollback-completed';
          await _writeJournal(transaction, journal);
          await transaction.delete(recursive: true);
        } catch (error, stackTrace) {
          rollbackError ??= error;
          await log.error(
            'O rollback da instalação ficou incompleto.',
            error: error,
            stackTrace: stackTrace,
          );
        }
        throw InstallationException(
          'A instalação falhou: $originalError'
          '${rollbackError == null ? '' : ' Rollback incompleto: $rollbackError'}',
          cause: originalError,
          rollbackError: rollbackError,
          stackTrace: originalStack,
        );
      }
    } finally {
      await _releaseOperationLock(operationLock);
    }
  }

  Future<RemovalResult> uninstall(String gameDirectory) async {
    final storage = await receipts.storageFor(gameDirectory);
    final receiptRead = await receipts.read(gameDirectory);
    final receipt = receiptRead.receipt;
    if (receipt == null) {
      throw InstallationException(
        receiptRead.isInvalid
            ? 'O recibo desta instalação é inválido.'
            : 'Não existe instalação registrada nesta pasta.',
        cause: receiptRead.error,
      );
    }

    final operationLock = await _acquireOperationLock(storage);
    try {
      final restored = <String>[];
      final preserved = <String>[];
      final failed = <String>[];
      // Plan the complete removal before touching any payload. A foreign
      // installer (e.g. a Studio test build) must not leave a half-uninstalled
      // set merely because the changed container was encountered last.
      for (final entry in receipt.files) {
        try {
          final destination = await safePaths.resolveFile(
            gameDirectory,
            entry.relativePath,
          );
          final current = await integrity.startOperation().verify(
            file: destination,
            expectedSize: entry.installedSize,
            expectedSha256: entry.installedSha256,
          );
          if (!current.isValid &&
              current.status != FileIntegrityStatus.missing) {
            preserved.add(entry.relativePath);
            continue;
          }
          if (entry.originalExisted) {
            final original = await safePaths.resolveFile(
              storage.originals.path,
              entry.relativePath,
            );
            final backup = await integrity.startOperation().verify(
              file: original,
              expectedSize: entry.originalSize!,
              expectedSha256: entry.originalSha256!,
            );
            if (!backup.isValid) failed.add(entry.relativePath);
          }
        } catch (error, stackTrace) {
          failed.add(entry.relativePath);
          await log.error(
            'Preflight de remoção falhou para ${entry.relativePath}.',
            error: error,
            stackTrace: stackTrace,
          );
        }
      }
      if (preserved.isNotEmpty || failed.isNotEmpty) {
        await log.info(
          'Remoção bloqueada antes de alterar arquivos: '
          '${preserved.length} modificados e ${failed.length} backups/paths inválidos. '
          'O conjunto, o recibo e os backups foram preservados.',
        );
        return RemovalResult(
          complete: false,
          restoredFiles: const [],
          preservedModifiedFiles: preserved,
          failedFiles: failed,
        );
      }
      for (final entry in receipt.files.reversed) {
        try {
          final destination = await safePaths.resolveFile(
            gameDirectory,
            entry.relativePath,
          );
          final current = await integrity.startOperation().verify(
            file: destination,
            expectedSize: entry.installedSize,
            expectedSha256: entry.installedSha256,
          );
          if (current.status != FileIntegrityStatus.valid &&
              current.status != FileIntegrityStatus.missing) {
            preserved.add(entry.relativePath);
            await log.info(
              'Remoção preservou ${entry.relativePath}: arquivo alterado '
              'depois da instalação.',
            );
            continue;
          }

          if (entry.originalExisted) {
            final original = await safePaths.resolveFile(
              storage.originals.path,
              entry.relativePath,
            );
            final backup = await integrity.startOperation().verify(
              file: original,
              expectedSize: entry.originalSize!,
              expectedSha256: entry.originalSha256!,
            );
            if (!backup.isValid) {
              failed.add(entry.relativePath);
              continue;
            }
            await destination.parent.create(recursive: true);
            final temporary = File('${destination.path}.nte-restore');
            if (await temporary.exists()) {
              await temporary.delete();
            }
            await original.copy(temporary.path);
            final temporaryCheck = await integrity.startOperation().verify(
              file: temporary,
              expectedSize: entry.originalSize!,
              expectedSha256: entry.originalSha256!,
            );
            if (!temporaryCheck.isValid) {
              failed.add(entry.relativePath);
              continue;
            }
            if (await destination.exists()) {
              await destination.delete();
            }
            await temporary.rename(destination.path);
            final finalCheck = await integrity.startOperation().verify(
              file: destination,
              expectedSize: entry.originalSize!,
              expectedSha256: entry.originalSha256!,
            );
            if (!finalCheck.isValid) {
              failed.add(entry.relativePath);
              continue;
            }
          } else if (await destination.exists()) {
            await destination.delete();
          }
          restored.add(entry.relativePath);
        } catch (error, stackTrace) {
          failed.add(entry.relativePath);
          await log.error(
            'Falha ao remover ${entry.relativePath}.',
            error: error,
            stackTrace: stackTrace,
          );
        }
      }

      final complete = preserved.isEmpty && failed.isEmpty;
      if (complete) {
        final languageRestore = await gameLanguage.restore(
          receipt.textLanguage,
        );
        if (languageRestore.restored) {
          await log.info('Idioma textual anterior do NTE restaurado.');
        } else if (languageRestore.preservedUserChoice) {
          await log.info(
            'Idioma textual atual foi preservado porque o usuário o alterou '
            'depois da instalação.',
          );
        } else if (receipt.textLanguage != null) {
          await log.info(
            'Não foi possível restaurar automaticamente o idioma textual: '
            '${languageRestore.reason ?? 'motivo desconhecido'}.',
          );
        }
        await receipts.deleteCurrent(gameDirectory);
        if (await storage.originals.exists()) {
          await storage.originals.delete(recursive: true);
        }
        if (await storage.transactions.exists()) {
          await storage.transactions.delete(recursive: true);
        }
        if (await storage.root.exists()) {
          final remaining = await storage.root.list().isEmpty;
          if (remaining) {
            await storage.root.delete();
          }
        }
        await log.info(
          'Tradução removida e originais restaurados em '
          '${storage.id.substring(0, 12)}.',
        );
      } else {
        final unresolved = {...preserved, ...failed};
        await receipts.write(
          gameDirectory,
          InstallReceipt(
            schemaVersion: receipt.schemaVersion,
            translationVersion: receipt.translationVersion,
            installedAt: receipt.installedAt,
            gameDirectory: receipt.gameDirectory,
            manifestSha256: receipt.manifestSha256,
            manifestPublishedAt: receipt.manifestPublishedAt,
            gameBuildId: receipt.gameBuildId,
            sourceHash: receipt.sourceHash,
            textLanguage: receipt.textLanguage,
            files: receipt.files
                .where((entry) => unresolved.contains(entry.relativePath))
                .toList(growable: false),
          ),
        );
        await log.info(
          'Remoção parcial: ${preserved.length} preservados e '
          '${failed.length} falhas. Recibo e backups foram mantidos.',
        );
      }
      return RemovalResult(
        complete: complete,
        restoredFiles: restored,
        preservedModifiedFiles: preserved,
        failedFiles: failed,
      );
    } finally {
      await _releaseOperationLock(operationLock);
    }
  }

  Future<RecoveryResult> recoverAbandoned(
    String gameDirectory,
    TranslationManifest manifest,
  ) async {
    final storage = await receipts.storageFor(gameDirectory);
    final unresolved = <String>[];
    final lockFile = File(p.join(storage.root.path, 'operation.lock'));
    if (await lockFile.exists()) {
      try {
        final lockData = jsonDecode(await lockFile.readAsString());
        final lockPid = lockData is Map<String, dynamic>
            ? lockData['pid']
            : null;
        if (lockPid is! int || await _processExists(lockPid)) {
          unresolved.add(lockFile.path);
          await log.info(
            'Uma operação de outra instância ainda está ativa; '
            'a recuperação foi adiada.',
          );
          return RecoveryResult(complete: false, unresolvedPaths: unresolved);
        }
        await lockFile.delete();
        await log.info('Lock abandonado de operação foi removido.');
      } catch (error, stackTrace) {
        unresolved.add(lockFile.path);
        await log.error(
          'Lock abandonado inválido foi preservado.',
          error: error,
          stackTrace: stackTrace,
        );
        return RecoveryResult(complete: false, unresolvedPaths: unresolved);
      }
    }
    if (await storage.transactions.exists()) {
      await for (final entity in storage.transactions.list()) {
        if (entity is! Directory) {
          continue;
        }
        try {
          final journal = await _readJournal(entity);
          if (!safePaths.sameDirectory(
            journal.gameDirectory,
            storage.gameDirectory,
          )) {
            throw const FormatException(
              'Transação pertence a outro diretório.',
            );
          }
          if (journal.state == 'receipt-confirmed' ||
              journal.state == 'rollback-completed') {
            await entity.delete(recursive: true);
          } else {
            await _rollback(entity, journal);
            await entity.delete(recursive: true);
            await log.info('Transação abandonada recuperada por rollback.');
          }
        } catch (error, stackTrace) {
          unresolved.add(entity.path);
          await log.error(
            'Transação abandonada não pôde ser recuperada.',
            error: error,
            stackTrace: stackTrace,
          );
        }
      }
    }

    for (final asset in manifest.files) {
      final destination = await safePaths.resolveFile(
        gameDirectory,
        asset.relativeDestination,
      );
      for (final suffix in const ['.nte-new', '.nte-restore']) {
        final temporary = File('${destination.path}$suffix');
        if (!await temporary.exists()) {
          continue;
        }
        final destinationValid = (await integrity.startOperation().verify(
          file: destination,
          expectedSize: asset.size,
          expectedSha256: asset.sha256,
        )).isValid;
        if (destinationValid) {
          await temporary.delete();
        } else {
          unresolved.add(temporary.path);
        }
      }
    }
    return RecoveryResult(
      complete: unresolved.isEmpty,
      unresolvedPaths: unresolved,
    );
  }

  Future<void> _protectExistingGameContainers(
    TranslationManifest manifest,
    String gameDirectory,
    InstallReceipt? previousReceipt,
  ) async {
    final previousByPath = {
      for (final entry
          in previousReceipt?.files ?? const <InstalledFileReceipt>[])
        _portablePathKey(entry.relativePath): entry,
    };
    final collisions = <String>[];
    for (final asset in manifest.files) {
      final relative = safePaths.normalizeRelative(asset.relativeDestination);
      if (!_isGameContainer(relative)) {
        continue;
      }
      final previous = previousByPath[_portablePathKey(relative)];
      final destination = await safePaths.resolveFile(gameDirectory, relative);
      if (previous != null) {
        // Um arquivo gerenciado deve corresponder ao recibo ou ao payload
        // público exato que será instalado. Uma
        // atualização do NTE pode passar a ocupar o mesmo caminho depois da
        // primeira instalação; nesse caso jamais sobrescrevemos o novo nativo.
        if (previous.originalExisted) {
          collisions.add(relative);
          continue;
        }
        if (!await destination.exists()) {
          continue;
        }
        final current = await integrity.startOperation().verify(
          file: destination,
          expectedSize: previous.installedSize,
          expectedSha256: previous.installedSha256,
        );
        if (!current.isValid) {
          final target = await integrity.startOperation().verify(
            file: destination,
            expectedSize: asset.size,
            expectedSha256: asset.sha256,
          );
          if (!target.isValid) collisions.add(relative);
        }
        continue;
      }
      if (await destination.exists()) {
        collisions.add(relative);
      }
    }
    if (collisions.isEmpty) {
      return;
    }
    throw InstallationException(
      'A instalação foi bloqueada para proteger arquivos originais do jogo. '
      'Os seguintes contêineres não têm propriedade comprovada pelo recibo '
      'ou pelo pacote público atual: '
      '${collisions.join(', ')}. '
      'Se instalou uma versão de teste pelo Studio ou outro gerenciador, '
      'desfaça primeiro essa instalação nele e tente novamente. '
      'Arquivos desconhecidos não serão sobrescritos; exporte o diagnóstico '
      'se não souber a origem e não apague esses arquivos manualmente.',
    );
  }

  static bool _isGameContainer(String relativePath) {
    final normalized = _portablePathKey(relativePath);
    if (!normalized.startsWith('client/windowsnoeditor/ht/content/paks/')) {
      return false;
    }
    return const {
      '.pak',
      '.utoc',
      '.ucas',
    }.contains(p.posix.extension(normalized));
  }

  static String _portablePathKey(String relativePath) =>
      p.posix.normalize(relativePath.replaceAll('\\', '/')).toLowerCase();

  Future<void> _rollback(
    Directory transaction,
    _TransactionJournal journal,
  ) async {
    for (final entry in journal.entries.reversed) {
      final destination = await safePaths.resolveFile(
        journal.gameDirectory,
        entry.relativePath,
      );
      final backup = await safePaths.resolveFile(
        p.join(transaction.path, 'previous'),
        entry.relativePath,
      );
      if (entry.destinationExisted) {
        if (!await backup.exists()) {
          throw InstallationException(
            'Backup transacional ausente: ${entry.relativePath}.',
          );
        }
        await destination.parent.create(recursive: true);
        final temporary = File('${destination.path}.nte-restore');
        await backup.copy(temporary.path);
        if (await destination.exists()) {
          await destination.delete();
        }
        await temporary.rename(destination.path);
      } else if (await destination.exists()) {
        await destination.delete();
      }
    }
  }

  Future<_OperationLock> _acquireOperationLock(
    InstallationStorage storage,
  ) async {
    await storage.root.create(recursive: true);
    final file = File(p.join(storage.root.path, 'operation.lock'));
    var created = false;
    try {
      await file.create(exclusive: true);
      created = true;
      final handle = await file.open(mode: FileMode.write);
      await handle.writeString(
        jsonEncode({
          'pid': pid,
          'createdAt': DateTime.now().toUtc().toIso8601String(),
        }),
      );
      await handle.flush();
      return _OperationLock(file, handle);
    } on FileSystemException catch (error) {
      if (created && await file.exists()) {
        await file.delete();
      }
      throw InstallationException(
        'Outra operação já está modificando esta instalação.',
        cause: error,
      );
    }
  }

  Future<void> _releaseOperationLock(_OperationLock lock) async {
    try {
      await lock.handle.close();
      if (await lock.file.exists()) {
        await lock.file.delete();
      }
    } catch (error, stackTrace) {
      await log.error(
        'Não foi possível limpar o lock da operação.',
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  Future<bool> _processExists(int processId) async {
    try {
      if (Platform.isWindows) {
        final result = await Process.run('tasklist.exe', [
          '/FI',
          'PID eq $processId',
          '/NH',
        ]);
        return result.exitCode == 0 &&
            RegExp(
              '\\b${RegExp.escape(processId.toString())}\\b',
            ).hasMatch(result.stdout.toString());
      }
      final result = await Process.run('kill', ['-0', '$processId']);
      return result.exitCode == 0;
    } on ProcessException {
      return true;
    }
  }

  Future<void> _writeJournal(
    Directory transaction,
    _TransactionJournal journal,
  ) async {
    final file = File(p.join(transaction.path, 'transaction.json'));
    final temporary = File('${file.path}.tmp');
    await temporary.writeAsString(
      '${const JsonEncoder.withIndent('  ').convert(journal.toJson())}\n',
      flush: true,
    );
    final previous = File('${file.path}.previous');
    if (await previous.exists()) {
      await previous.delete();
    }
    if (await file.exists()) {
      await file.rename(previous.path);
    }
    try {
      await temporary.rename(file.path);
      if (await previous.exists()) {
        await previous.delete();
      }
    } catch (_) {
      if (!await file.exists() && await previous.exists()) {
        await previous.rename(file.path);
      }
      rethrow;
    }
  }

  Future<_TransactionJournal> _readJournal(Directory transaction) async {
    final file = File(p.join(transaction.path, 'transaction.json'));
    final previous = File('${file.path}.previous');
    if (!await file.exists() && await previous.exists()) {
      await previous.rename(file.path);
    }
    final decoded = jsonDecode(await file.readAsString());
    if (decoded is! Map<String, dynamic>) {
      throw const FormatException('Diário de transação inválido.');
    }
    return _TransactionJournal.fromJson(decoded);
  }
}

class RemovalResult {
  const RemovalResult({
    required this.complete,
    required this.restoredFiles,
    required this.preservedModifiedFiles,
    required this.failedFiles,
  });

  final bool complete;
  final List<String> restoredFiles;
  final List<String> preservedModifiedFiles;
  final List<String> failedFiles;
}

class RecoveryResult {
  const RecoveryResult({required this.complete, required this.unresolvedPaths});

  final bool complete;
  final List<String> unresolvedPaths;
}

class _TransactionJournal {
  _TransactionJournal({
    required this.gameDirectory,
    required this.state,
    required this.entries,
  });

  final String gameDirectory;
  String state;
  final List<_TransactionEntry> entries;

  factory _TransactionJournal.fromJson(Map<String, dynamic> json) {
    final gameDirectory = json['gameDirectory'];
    final state = json['state'];
    final entries = json['entries'];
    if (gameDirectory is! String || state is! String || entries is! List) {
      throw const FormatException('Diário de transação incompleto.');
    }
    return _TransactionJournal(
      gameDirectory: gameDirectory,
      state: state,
      entries: entries.map((value) {
        if (value is! Map<String, dynamic>) {
          throw const FormatException('Entrada de transação inválida.');
        }
        return _TransactionEntry.fromJson(value);
      }).toList(),
    );
  }

  Map<String, dynamic> toJson() => {
    'schemaVersion': 1,
    'gameDirectory': gameDirectory,
    'state': state,
    'entries': entries.map((entry) => entry.toJson()).toList(),
  };
}

class _OperationLock {
  const _OperationLock(this.file, this.handle);

  final File file;
  final RandomAccessFile handle;
}

class _TransactionEntry {
  const _TransactionEntry({
    required this.relativePath,
    required this.destinationExisted,
  });

  final String relativePath;
  final bool destinationExisted;

  factory _TransactionEntry.fromJson(Map<String, dynamic> json) {
    final relativePath = json['relativePath'];
    final destinationExisted = json['destinationExisted'];
    if (relativePath is! String || destinationExisted is! bool) {
      throw const FormatException('Entrada de transação incompleta.');
    }
    return _TransactionEntry(
      relativePath: relativePath,
      destinationExisted: destinationExisted,
    );
  }

  Map<String, dynamic> toJson() => {
    'relativePath': relativePath,
    'destinationExisted': destinationExisted,
  };
}

class GameDirectoryResolution {
  const GameDirectoryResolution({
    required this.gameDirectory,
    required this.launcherExecutable,
    required this.selectedDirectory,
    this.isSplitInstallation = false,
  });

  final String gameDirectory;
  final String? launcherExecutable;
  final String selectedDirectory;
  final bool isSplitInstallation;

  bool get wasAdjusted => !p.equals(gameDirectory, selectedDirectory);
}

enum GameDirectoryRejectionCode {
  emptyPath('empty_path'),
  notFound('not_found'),
  missingClient('missing_client'),
  missingLauncher('missing_launcher'),
  missingBoth('missing_both');

  const GameDirectoryRejectionCode(this.code);

  final String code;
}

class GameDirectoryCandidateDiagnostic {
  const GameDirectoryCandidateDiagnostic({
    required this.directory,
    required this.clientExecutablePath,
    required this.clientExists,
    required this.launcherExecutablePath,
    required this.launcherExists,
  });

  final String directory;
  final String clientExecutablePath;
  final bool clientExists;
  final String? launcherExecutablePath;
  final bool launcherExists;

  Map<String, Object?> toDiagnosticJson() => {
    'directory': directory,
    'clientExecutablePath': clientExecutablePath,
    'clientExists': clientExists,
    'launcherExecutablePath': launcherExecutablePath,
    'launcherExists': launcherExists,
  };
}

class GameDirectoryRejection {
  const GameDirectoryRejection({
    required this.selectedDirectory,
    required this.code,
    required this.missingMarkers,
    required this.candidates,
    required this.userMessage,
    this.rootHtGameExePresent = false,
    this.rootHtGameExeSizeBytes,
    this.isOfficialLauncherDirectory = false,
  });

  final String selectedDirectory;
  final GameDirectoryRejectionCode code;
  final List<String> missingMarkers;
  final List<GameDirectoryCandidateDiagnostic> candidates;
  final String userMessage;
  final bool rootHtGameExePresent;
  final int? rootHtGameExeSizeBytes;
  final bool isOfficialLauncherDirectory;

  Map<String, Object?> toDiagnosticJson() => {
    'selectedDirectory': selectedDirectory,
    'code': code.code,
    'missingMarkers': missingMarkers,
    'userMessage': userMessage,
    'rootHtGameExePresent': rootHtGameExePresent,
    'rootHtGameExeSizeBytes': rootHtGameExeSizeBytes,
    'isOfficialLauncherDirectory': isOfficialLauncherDirectory,
    'candidates': [
      for (final candidate in candidates) candidate.toDiagnosticJson(),
    ],
  };
}

class GameDirectoryValidationResult {
  const GameDirectoryValidationResult.valid(
    GameDirectoryResolution this.resolution,
  ) : rejection = null;

  const GameDirectoryValidationResult.rejected(
    GameDirectoryRejection this.rejection,
  ) : resolution = null;

  final GameDirectoryResolution? resolution;
  final GameDirectoryRejection? rejection;

  bool get isValid => resolution != null;
}

class InstallationException implements Exception {
  const InstallationException(
    this.message, {
    this.cause,
    this.rollbackError,
    this.stackTrace,
  });

  final String message;
  final Object? cause;
  final Object? rollbackError;
  final StackTrace? stackTrace;

  @override
  String toString() => message;
}
