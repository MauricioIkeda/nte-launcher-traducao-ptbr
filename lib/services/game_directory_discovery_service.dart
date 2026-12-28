import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';

import 'package:ffi/ffi.dart';

import 'package:path/path.dart' as p;

import 'installation_service.dart';

typedef WindowsRegistryReader = Future<List<String>> Function();
typedef DrivesProvider = Future<List<String>> Function();

class OfficialLauncherConfig {
  const OfficialLauncherConfig({
    this.category,
    this.gameListVariants = const [],
    this.configuredPaths = const [],
    this.configFilePath,
  });

  final String? category;
  final List<String> gameListVariants;
  final List<String> configuredPaths;
  final String? configFilePath;
}

class GameDirectoryDiscoveryResult {
  const GameDirectoryDiscoveryResult({
    this.resolution,
    this.candidatesChecked = const [],
    this.sourcesChecked = const [],
    this.discoveredOfficialLauncher,
  });

  final GameDirectoryResolution? resolution;
  final List<String> candidatesChecked;
  final List<String> sourcesChecked;
  final String? discoveredOfficialLauncher;

  bool get found => resolution != null;

  Map<String, Object?> toDiagnosticJson() => {
    'found': found,
    'gameDirectory': resolution?.gameDirectory,
    'launcherExecutable': resolution?.launcherExecutable,
    'isSplitInstallation': resolution?.isSplitInstallation ?? false,
    'discoveredOfficialLauncher': discoveredOfficialLauncher,
    'sourcesChecked': sourcesChecked,
    'candidatesCheckedCount': candidatesChecked.length,
  };
}

class GameDirectoryDiscoveryService {
  GameDirectoryDiscoveryService({
    WindowsRegistryReader? registryReader,
    DrivesProvider? drivesProvider,
    List<Directory>? steamRoots,
    File? epicInstallationsFile,
    Directory? epicManifestDirectory,
    bool useIsolateForDiskScan = true,
  }) : this._(
         registryReader,
         drivesProvider,
         steamRoots,
         epicInstallationsFile,
         epicManifestDirectory,
         useIsolateForDiskScan,
       );

  GameDirectoryDiscoveryService._(
    this._registryReader,
    this._drivesProvider,
    this._steamRootsOverride,
    this._epicInstallationsFile,
    this._epicManifestDirectory,
    this._useIsolateForDiskScan,
  );

  final WindowsRegistryReader? _registryReader;
  final DrivesProvider? _drivesProvider;
  final List<Directory>? _steamRootsOverride;
  final File? _epicInstallationsFile;
  final Directory? _epicManifestDirectory;
  final bool _useIsolateForDiskScan;

  static const _registryUninstallKeys = <String>[
    r'HKLM\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\NTEGlobal',
    r'HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\NTEGlobal',
    r'HKCU\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\NTEGlobal',
  ];

  static const _commonRelativeRoots = <List<String>>[
    ['Neverness To Everness'],
    ['NTEGlobal'],
    ['Program Files', 'Neverness To Everness'],
    ['Program Files (x86)', 'Neverness To Everness'],
    ['Games', 'Neverness To Everness'],
    ['Jogos', 'Neverness To Everness'],
    ['Games', 'NTE'],
    ['Jogos', 'NTE'],
    ['SteamLibrary', 'steamapps', 'common', 'Neverness To Everness'],
    ['Steam', 'steamapps', 'common', 'Neverness To Everness'],
    ['Epic Games', 'Neverness To Everness'],
    ['Epic Games', 'NevernessToEverness'],
    ['Program Files', 'Epic Games', 'Neverness To Everness'],
    ['Program Files', 'Epic Games', 'NevernessToEverness'],
  ];

  static const _steamGameFolderNames = <String>[
    'Neverness To Everness',
    'NevernessToEverness',
    'NTE',
  ];

  static const _pathKeyHints = <String>[
    'installpath',
    'gamepath',
    'clientpath',
    'rootpath',
    'datapath',
    'gameinstallpath',
    'gamedir',
    'installdir',
    'clientdir',
    'path',
    'dir',
  ];

  bool get hasCustomProviders =>
      _registryReader != null ||
      _drivesProvider != null ||
      _steamRootsOverride != null ||
      _epicInstallationsFile != null ||
      _epicManifestDirectory != null;

  /// Reads the official NTE launcher `Config.ini` under [root] (checking
  /// `NTEGlobal\UserData\Config\Config.ini`, `NTE Global\...` and
  /// `UserData\Config\Config.ini`).
  static Future<OfficialLauncherConfig> readOfficialLauncherConfig(
    String root,
  ) async {
    final normalizedRoot = p.normalize(p.absolute(root));
    for (final directory in const ['', 'NTEGlobal', 'NTE Global']) {
      final configFile = File(
        p.joinAll([
          normalizedRoot,
          if (directory.isNotEmpty) directory,
          'UserData',
          'Config',
          'Config.ini',
        ]),
      );
      if (!await configFile.exists()) {
        continue;
      }
      try {
        final lines = await configFile.readAsLines();
        return parseOfficialLauncherConfig(
          lines,
          configFilePath: configFile.path,
        );
      } on FileSystemException {
        continue;
      } on FormatException {
        continue;
      }
    }
    return const OfficialLauncherConfig();
  }

  static OfficialLauncherConfig parseOfficialLauncherConfig(
    List<String> lines, {
    String? configFilePath,
  }) {
    String? category;
    final gameListVariants = <String>[];
    final configuredPaths = <String>[];
    var currentSection = '';

    for (final rawLine in lines) {
      final line = rawLine.trim();
      if (line.isEmpty || line.startsWith(';') || line.startsWith('#')) {
        continue;
      }
      if (line.startsWith('[') && line.endsWith(']')) {
        currentSection = line
            .substring(1, line.length - 1)
            .trim()
            .toLowerCase();
        continue;
      }
      final separator = line.indexOf('=');
      if (separator <= 0) {
        continue;
      }
      final key = line.substring(0, separator).trim().toLowerCase();
      final rawValue = line.substring(separator + 1).trim();
      if (rawValue.isEmpty) {
        continue;
      }

      if (currentSection == 'mulclient') {
        if (key == 'category') {
          category = rawValue.toLowerCase();
        } else if (key == 'gamelist') {
          for (final entry in rawValue.split('|')) {
            final normalizedEntry = entry.trim().toLowerCase();
            if (normalizedEntry.startsWith('game_') &&
                normalizedEntry.length > 5) {
              final variant = normalizedEntry.substring(5);
              if (variant.isNotEmpty && !gameListVariants.contains(variant)) {
                gameListVariants.add(variant);
              }
            }
          }
        }
      }

      final decodedValue = decodeConfigValue(rawValue);
      if (_looksLikePathKey(key) &&
          _looksLikeAbsoluteDirectoryPath(decodedValue)) {
        final cleaned = _cleanDirectoryPath(decodedValue);
        if (cleaned != null && !configuredPaths.contains(cleaned)) {
          configuredPaths.add(cleaned);
        }
      }
    }

    return OfficialLauncherConfig(
      category: category,
      gameListVariants: List.unmodifiable(gameListVariants),
      configuredPaths: List.unmodifiable(configuredPaths),
      configFilePath: configFilePath,
    );
  }

  /// Decodes `HEX...` UTF-16LE values used by the official NTE launcher in
  /// `Config.ini` (e.g. `HEX4E0054004500...`), returning the original value
  /// when not hex-encoded.
  static String decodeConfigValue(String raw) {
    final trimmed = raw.trim();
    if (!trimmed.startsWith('HEX') || trimmed.length < 7) {
      return trimmed;
    }
    final hex = trimmed.substring(3);
    if (hex.length % 4 != 0 || !RegExp(r'^[0-9a-fA-F]+$').hasMatch(hex)) {
      return trimmed;
    }
    final codeUnits = <int>[];
    for (var i = 0; i < hex.length; i += 4) {
      final low = int.parse(hex.substring(i, i + 2), radix: 16);
      final high = int.parse(hex.substring(i + 2, i + 4), radix: 16);
      final unit = low | (high << 8);
      if (unit == 0) {
        break;
      }
      codeUnits.add(unit);
    }
    return String.fromCharCodes(codeUnits).trim();
  }

  Future<GameDirectoryDiscoveryResult> discover({
    required InstallationService installer,
    String? seedOfficialLauncherDirectory,
    bool includeMultiDriveScan = true,
  }) async {
    final sourcesChecked = <String>[];
    final candidateRoots = <String>[];
    final seenRoots = <String>{};

    void addCandidate(String? value) {
      if (value == null) return;
      final cleaned = _cleanDirectoryPath(value);
      if (cleaned == null) return;
      final key = cleaned.toLowerCase();
      if (seenRoots.add(key)) {
        candidateRoots.add(cleaned);
      }
    }

    String? discoveredLauncher;
    Future<void> considerLauncherFrom(String directory) async {
      if (discoveredLauncher != null) return;
      final found = await InstallationService.findGameLauncher(directory);
      if (found != null) {
        discoveredLauncher = found.path;
      }
    }

    // 1. Seed directory (e.g. when user selected NTEGlobal) + its Config.ini
    if (seedOfficialLauncherDirectory != null &&
        seedOfficialLauncherDirectory.trim().isNotEmpty) {
      sourcesChecked.add('config_ini');
      final seedNorm = p.normalize(
        p.absolute(seedOfficialLauncherDirectory.trim()),
      );
      await considerLauncherFrom(seedNorm);
      final parent = p.dirname(seedNorm);
      if (parent != seedNorm) {
        await considerLauncherFrom(parent);
      }
      for (final root in {seedNorm, parent}) {
        final config = await readOfficialLauncherConfig(root);
        for (final configured in config.configuredPaths) {
          addCandidate(configured);
        }
      }
      addCandidate(seedNorm);
      if (parent != seedNorm) {
        addCandidate(parent);
      }
    }

    // 2. Windows Registry (Uninstall keys) + Config.ini inside registered folders
    sourcesChecked.add('registry');
    final registryDirs = await readRegistryInstallDirectories();
    for (final dir in registryDirs) {
      addCandidate(dir);
      await considerLauncherFrom(dir);
      final config = await readOfficialLauncherConfig(dir);
      for (final configured in config.configuredPaths) {
        addCandidate(configured);
      }
    }

    // 3. Steam libraryfolders.vdf
    sourcesChecked.add('steam');
    final steamCandidates = await readSteamInstallDirectories();
    for (final dir in steamCandidates) {
      addCandidate(dir);
      await considerLauncherFrom(dir);
    }

    // 4. Epic Games LauncherInstalled.dat and Manifests/*.item
    sourcesChecked.add('epic');
    final epicCandidates = await readEpicInstallDirectories();
    for (final dir in epicCandidates) {
      addCandidate(dir);
      await considerLauncherFrom(dir);
    }

    // 5. Fast multi-drive scan (non-blocking via Isolate.run)
    if (includeMultiDriveScan) {
      sourcesChecked.add('multi_drive_scan');
      final scanned = await scanMultiDriveDirectories();
      for (final dir in scanned) {
        addCandidate(dir);
        await considerLauncherFrom(dir);
      }
    }

    // Evaluate candidates: prefer a complete non-split installation first,
    // falling back to a valid split installation linked to discoveredLauncher.
    GameDirectoryResolution? bestSplit;
    final checked = <String>[];

    for (final root in candidateRoots) {
      checked.add(root);
      final result = await installer.inspectGameDirectory(
        root,
        preferredLauncherExecutable: discoveredLauncher,
      );
      final resolution = result.resolution;
      if (resolution == null) {
        continue;
      }
      if (!resolution.isSplitInstallation) {
        return GameDirectoryDiscoveryResult(
          resolution: resolution,
          candidatesChecked: List.unmodifiable(checked),
          sourcesChecked: List.unmodifiable(sourcesChecked),
          discoveredOfficialLauncher:
              discoveredLauncher ?? resolution.launcherExecutable,
        );
      }
      bestSplit ??= resolution;
    }

    return GameDirectoryDiscoveryResult(
      resolution: bestSplit,
      candidatesChecked: List.unmodifiable(checked),
      sourcesChecked: List.unmodifiable(sourcesChecked),
      discoveredOfficialLauncher:
          discoveredLauncher ?? bestSplit?.launcherExecutable,
    );
  }

  Future<List<String>> readRegistryInstallDirectories() async {
    final custom = _registryReader;
    if (custom != null) {
      return custom();
    }
    if (!Platform.isWindows) {
      return const [];
    }
    return _defaultReadWindowsRegistry();
  }

  Future<List<String>> readSteamInstallDirectories() async {
    final roots = _steamRootsOverride ?? await _defaultSteamRoots();
    final libraries = <String>[];
    final seenLibraries = <String>{};

    void addLibrary(String path) {
      final cleaned = _cleanDirectoryPath(path);
      if (cleaned == null) return;
      if (seenLibraries.add(cleaned.toLowerCase())) {
        libraries.add(cleaned);
      }
    }

    for (final root in roots) {
      addLibrary(root.path);
      final vdf = File(p.join(root.path, 'steamapps', 'libraryfolders.vdf'));
      if (!await vdf.exists()) {
        continue;
      }
      try {
        final content = await vdf.readAsString();
        for (final match in RegExp(
          r'"path"\s+"([^"]+)"',
          caseSensitive: false,
        ).allMatches(content)) {
          final rawPath = match.group(1);
          if (rawPath != null && rawPath.trim().isNotEmpty) {
            addLibrary(rawPath.replaceAll(r'\\', r'\'));
          }
        }
      } on FileSystemException {
        continue;
      } on FormatException {
        continue;
      }
    }

    final candidates = <String>[];
    for (final library in libraries) {
      for (final folderName in _steamGameFolderNames) {
        final candidate = p.join(library, 'steamapps', 'common', folderName);
        if (await Directory(candidate).exists()) {
          candidates.add(p.normalize(p.absolute(candidate)));
        }
      }
    }
    return candidates;
  }

  Future<List<String>> readEpicInstallDirectories() async {
    final candidates = <String>[];
    final seen = <String>{};

    void addIfMatching(String? location, {String? name}) {
      if (location == null || location.trim().isEmpty) return;
      final combined =
          '${location.toLowerCase()} ${(name ?? '').toLowerCase()}';
      if (!combined.contains('neverness') &&
          !RegExp(r'\bnte\b').hasMatch(combined) &&
          !combined.contains('nteglobal')) {
        return;
      }
      final cleaned = _cleanDirectoryPath(location);
      if (cleaned != null && seen.add(cleaned.toLowerCase())) {
        candidates.add(cleaned);
      }
    }

    final installationsFile =
        _epicInstallationsFile ?? _defaultEpicInstallationsFile();
    if (await installationsFile.exists()) {
      try {
        final decoded = jsonDecode(await installationsFile.readAsString());
        if (decoded is Map && decoded['InstallationList'] is List) {
          for (final item in decoded['InstallationList'] as List) {
            if (item is Map) {
              addIfMatching(
                item['InstallLocation'] as String?,
                name: item['AppName'] as String?,
              );
            }
          }
        }
      } catch (_) {
        // Ignore malformed Epic metadata.
      }
    }

    final manifestDir =
        _epicManifestDirectory ?? _defaultEpicManifestDirectory();
    if (await manifestDir.exists()) {
      try {
        await for (final entity in manifestDir.list(followLinks: false)) {
          if (entity is! File || !entity.path.toLowerCase().endsWith('.item')) {
            continue;
          }
          try {
            final decoded = jsonDecode(await entity.readAsString());
            if (decoded is Map) {
              addIfMatching(
                decoded['InstallLocation'] as String?,
                name:
                    '${decoded['DisplayName'] ?? ''} ${decoded['AppName'] ?? ''}',
              );
            }
          } catch (_) {
            continue;
          }
        }
      } on FileSystemException {
        // Ignore unreadable Epic manifest directory.
      }
    }

    final existing = <String>[];
    for (final candidate in candidates) {
      if (await Directory(candidate).exists()) {
        existing.add(candidate);
      }
    }
    return existing;
  }

  /// Global upper bound for the multi-drive scan, so a slow/unresponsive
  /// drive can never block startup or leave the UI stuck on "BUSCANDO...".
  static const multiDriveScanTimeout = Duration(seconds: 7);

  static const _driveRemovable = 2;
  static const _driveFixed = 3;

  Future<List<String>> scanMultiDriveDirectories() async {
    try {
      return await _scanMultiDriveDirectoriesUnbounded().timeout(
        multiDriveScanTimeout,
        onTimeout: () => const <String>[],
      );
    } catch (_) {
      return const <String>[];
    }
  }

  Future<List<String>> _scanMultiDriveDirectoriesUnbounded() async {
    final customDrives = _drivesProvider;
    if (customDrives != null) {
      final drives = await customDrives();
      return _scanCommonPathsSync(drives);
    }
    if (!Platform.isWindows) {
      return const [];
    }
    if (_useIsolateForDiskScan) {
      return Isolate.run(_scanAllWindowsDrivesSync);
    }
    return _scanAllWindowsDrivesSync();
  }

  /// Returns true for local fixed or removable drives only (Win32
  /// `GetDriveTypeW`), skipping network (`DRIVE_REMOTE`), optical
  /// (`DRIVE_CDROM`), unknown and missing roots.
  static bool isScannableDriveType(int driveType) =>
      driveType == _driveFixed || driveType == _driveRemovable;

  static int _windowsDriveType(String root) {
    try {
      final kernel32 = DynamicLibrary.open('kernel32.dll');
      final getDriveType = kernel32
          .lookupFunction<
            Uint32 Function(Pointer<Utf16>),
            int Function(Pointer<Utf16>)
          >('GetDriveTypeW');
      final pointer = root.toNativeUtf16();
      try {
        return getDriveType(pointer);
      } finally {
        malloc.free(pointer);
      }
    } catch (_) {
      return 0;
    }
  }

  static List<String> _scanAllWindowsDrivesSync() {
    final drives = <String>[];
    for (var code = 67; code <= 90; code++) {
      // C: through Z:
      final drive = '${String.fromCharCode(code)}:\\';
      try {
        if (!isScannableDriveType(_windowsDriveType(drive))) {
          continue;
        }
        if (Directory(drive).existsSync()) {
          drives.add(drive);
        }
      } on FileSystemException {
        continue;
      }
    }
    return _scanCommonPathsSync(drives);
  }

  static List<String> _scanCommonPathsSync(List<String> drives) {
    final found = <String>[];
    final seen = <String>{};
    for (final drive in drives) {
      final trimmed = drive.trim();
      if (trimmed.isEmpty) continue;
      for (final segments in _commonRelativeRoots) {
        final candidate = p.normalize(p.joinAll([trimmed, ...segments]));
        try {
          if (Directory(candidate).existsSync()) {
            final key = candidate.toLowerCase();
            if (seen.add(key)) {
              found.add(candidate);
            }
          }
        } on FileSystemException {
          continue;
        }
      }
    }
    return found;
  }

  static Future<List<String>> _defaultReadWindowsRegistry() async {
    final results = <String>[];
    final seen = <String>{};

    void addPath(String? raw) {
      if (raw == null || raw.trim().isEmpty) return;
      var value = raw.trim();
      if (value.startsWith('"') && value.endsWith('"') && value.length >= 2) {
        value = value.substring(1, value.length - 1).trim();
      }
      final commaIndex = value.indexOf(',');
      if (commaIndex > 0 && value.toLowerCase().contains('.exe,')) {
        value = value.substring(0, commaIndex).trim();
      }
      if (value.toLowerCase().endsWith('.exe')) {
        value = p.dirname(value);
      }
      final cleaned = _cleanDirectoryPath(value);
      if (cleaned != null && seen.add(cleaned.toLowerCase())) {
        results.add(cleaned);
      }
    }

    for (final key in _registryUninstallKeys) {
      try {
        for (final value in _readRegistryValuesNative(key)) {
          addPath(value);
        }
      } catch (_) {
        continue;
      }
    }
    return results;
  }

  static const _hkeyLocalMachine = 0x80000002;
  static const _hkeyCurrentUser = 0x80000001;
  static const _keyRead = 0x20019;
  static const _regSz = 1;
  static const _regExpandSz = 2;
  static const _errorSuccess = 0;
  static const _errorMoreData = 234;

  /// Reads `InstallLocation`, `DisplayIcon` and `UninstallString` directly
  /// through the Win32 registry API (`RegOpenKeyExW`/`RegQueryValueExW`),
  /// which returns UTF-16 strings, so paths with accents (e.g.
  /// `C:\Users\Usuário\Área de Trabalho\...`) are decoded losslessly,
  /// unlike redirected `reg query` output that depends on the console code
  /// page.
  /// Test hook for the native UTF-16 registry reader.
  static List<String> readRegistryValuesNativeForTesting(String fullKey) =>
      _readRegistryValuesNative(fullKey);

  static List<String> _readRegistryValuesNative(String fullKey) {
    if (!Platform.isWindows) return const [];
    final separator = fullKey.indexOf('\\');
    if (separator <= 0) return const [];
    final hiveName = fullKey.substring(0, separator).toUpperCase();
    final subKey = fullKey.substring(separator + 1);
    final hive = switch (hiveName) {
      'HKLM' || 'HKEY_LOCAL_MACHINE' => _hkeyLocalMachine,
      'HKCU' || 'HKEY_CURRENT_USER' => _hkeyCurrentUser,
      _ => null,
    };
    if (hive == null) return const [];

    final advapi32 = DynamicLibrary.open('advapi32.dll');
    final openKey = advapi32
        .lookupFunction<
          Int32 Function(
            IntPtr,
            Pointer<Utf16>,
            Uint32,
            Uint32,
            Pointer<IntPtr>,
          ),
          int Function(int, Pointer<Utf16>, int, int, Pointer<IntPtr>)
        >('RegOpenKeyExW');
    final queryValue = advapi32
        .lookupFunction<
          Int32 Function(
            IntPtr,
            Pointer<Utf16>,
            Pointer<Uint32>,
            Pointer<Uint32>,
            Pointer<Uint8>,
            Pointer<Uint32>,
          ),
          int Function(
            int,
            Pointer<Utf16>,
            Pointer<Uint32>,
            Pointer<Uint32>,
            Pointer<Uint8>,
            Pointer<Uint32>,
          )
        >('RegQueryValueExW');
    final closeKey = advapi32
        .lookupFunction<Int32 Function(IntPtr), int Function(int)>(
          'RegCloseKey',
        );

    final values = <String>[];
    final subKeyPtr = subKey.toNativeUtf16();
    final handlePtr = calloc<IntPtr>();
    try {
      if (openKey(hive, subKeyPtr, 0, _keyRead, handlePtr) != _errorSuccess) {
        return const [];
      }
      final handle = handlePtr.value;
      try {
        for (final name in const [
          'InstallLocation',
          'DisplayIcon',
          'UninstallString',
        ]) {
          final value = _queryRegistryString(queryValue, handle, name);
          if (value != null) values.add(value);
        }
      } finally {
        closeKey(handle);
      }
    } finally {
      calloc.free(subKeyPtr);
      calloc.free(handlePtr);
    }
    return values;
  }

  static String? _queryRegistryString(
    int Function(
      int,
      Pointer<Utf16>,
      Pointer<Uint32>,
      Pointer<Uint32>,
      Pointer<Uint8>,
      Pointer<Uint32>,
    )
    queryValue,
    int handle,
    String name,
  ) {
    final namePtr = name.toNativeUtf16();
    final typePtr = calloc<Uint32>();
    final sizePtr = calloc<Uint32>();
    Pointer<Uint8> dataPtr = nullptr;
    try {
      var status = queryValue(
        handle,
        namePtr,
        nullptr,
        typePtr,
        nullptr,
        sizePtr,
      );
      if (status != _errorSuccess && status != _errorMoreData) {
        return null;
      }
      if (typePtr.value != _regSz && typePtr.value != _regExpandSz) {
        return null;
      }
      final byteCount = sizePtr.value;
      if (byteCount == 0) return null;
      // Allocate one extra UTF-16 unit to guarantee NUL termination.
      dataPtr = calloc<Uint8>(byteCount + 2);
      sizePtr.value = byteCount;
      status = queryValue(handle, namePtr, nullptr, typePtr, dataPtr, sizePtr);
      if (status != _errorSuccess) {
        return null;
      }
      final units = dataPtr.cast<Uint16>();
      final unitCount = sizePtr.value ~/ 2;
      final codeUnits = <int>[];
      for (var i = 0; i < unitCount; i++) {
        final unit = units[i];
        if (unit == 0) break;
        codeUnits.add(unit);
      }
      var value = String.fromCharCodes(codeUnits);
      if (typePtr.value == _regExpandSz) {
        value = value.replaceAllMapped(RegExp(r'%([^%]+)%'), (match) {
          return Platform.environment[match.group(1)!] ?? match.group(0)!;
        });
      }
      return value;
    } finally {
      calloc.free(namePtr);
      calloc.free(typePtr);
      calloc.free(sizePtr);
      if (dataPtr != nullptr) calloc.free(dataPtr);
    }
  }

  Future<List<Directory>> _defaultSteamRoots() async {
    final roots = <Directory>[];
    final programFilesX86 =
        Platform.environment['ProgramFiles(x86)'] ?? r'C:\Program Files (x86)';
    final programFiles =
        Platform.environment['ProgramFiles'] ?? r'C:\Program Files';
    for (final candidate in [
      p.join(programFilesX86, 'Steam'),
      p.join(programFiles, 'Steam'),
    ]) {
      final dir = Directory(candidate);
      if (await dir.exists()) {
        roots.add(dir);
      }
    }
    return roots;
  }

  static File _defaultEpicInstallationsFile() {
    final programData =
        Platform.environment['ProgramData'] ?? r'C:\ProgramData';
    return File(
      p.join(
        programData,
        'Epic',
        'UnrealEngineLauncher',
        'LauncherInstalled.dat',
      ),
    );
  }

  static Directory _defaultEpicManifestDirectory() {
    final programData =
        Platform.environment['ProgramData'] ?? r'C:\ProgramData';
    return Directory(
      p.join(programData, 'Epic', 'EpicGamesLauncher', 'Data', 'Manifests'),
    );
  }

  static bool _looksLikePathKey(String lowerKey) {
    for (final hint in _pathKeyHints) {
      if (lowerKey == hint || lowerKey.endsWith(hint)) {
        return true;
      }
    }
    return false;
  }

  static bool _looksLikeAbsoluteDirectoryPath(String value) {
    final trimmed = value.trim();
    if (trimmed.length < 3) return false;
    if (RegExp(r'^[a-zA-Z]:[\\/]').hasMatch(trimmed)) {
      return true;
    }
    if (trimmed.startsWith('/')) {
      return true;
    }
    return false;
  }

  static String? _cleanDirectoryPath(String value) {
    var trimmed = value.trim();
    if (trimmed.isEmpty) return null;
    if (trimmed.startsWith('"') &&
        trimmed.endsWith('"') &&
        trimmed.length >= 2) {
      trimmed = trimmed.substring(1, trimmed.length - 1).trim();
    }
    if (trimmed.isEmpty) return null;
    return p.normalize(p.absolute(trimmed));
  }
}
