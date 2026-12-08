import 'dart:convert';

import 'adb_cancellation_token.dart';
import 'adb_client_base.dart';
import 'adb_command.dart';
import 'adb_exception.dart';

enum AdbApplicationType { user, system }

enum AdbApplicationOperation { start, stop }

final class AdbApplicationOperationException implements Exception {
  const AdbApplicationOperationException({
    required this.operation,
    required this.packageName,
    required this.message,
    this.cause,
  });

  final AdbApplicationOperation operation;
  final String packageName;
  final String message;
  final Object? cause;

  @override
  String toString() =>
      'AdbApplicationOperationException($operation, $packageName, $message)';
}

final class AdbApplication {
  const AdbApplication({
    required this.packageName,
    required this.name,
    required this.type,
    required this.enabled,
    this.versionName,
    this.versionCode,
    this.apkPath,
    this.uid,
    this.launchable = false,
    this.systemVersionName,
    this.systemVersionCode,
    this.systemApkPath,
  });

  final String packageName;
  final String name;
  final AdbApplicationType type;
  final bool enabled;
  final String? versionName;
  final int? versionCode;
  final String? apkPath;
  final int? uid;
  final bool launchable;

  /// 系统分区预装底包版本（`Hidden system packages`）；无更新包时为空。
  final String? systemVersionName;
  final int? systemVersionCode;
  final String? systemApkPath;

  /// 当前生效安装是否在 `/data/app`（覆盖安装 / 更新包）。
  bool get isDataInstall =>
      apkPath != null && !AdbApplicationParser._isSystemPath(apkPath!);

  AdbApplication copyWith({String? name}) => AdbApplication(
    packageName: packageName,
    name: name ?? this.name,
    type: type,
    enabled: enabled,
    versionName: versionName,
    versionCode: versionCode,
    apkPath: apkPath,
    uid: uid,
    launchable: launchable,
    systemVersionName: systemVersionName,
    systemVersionCode: systemVersionCode,
    systemApkPath: systemApkPath,
  );

  bool matches(String query) {
    final normalized = query.trim().toLowerCase();
    return normalized.isEmpty ||
        name.toLowerCase().contains(normalized) ||
        packageName.toLowerCase().contains(normalized);
  }
}

final class AdbApplicationParser {
  const AdbApplicationParser._();

  static Set<String> launcherPackages(String output) {
    final packages = <String>{};
    final pattern = RegExp(r'^\s*([A-Za-z0-9_.]+)/\S+\s*$');
    for (final line in const LineSplitter().convert(output)) {
      final match = pattern.firstMatch(line);
      if (match == null) continue;
      packages.add(match.group(1)!);
    }
    return packages;
  }

  static List<AdbApplication> merge({
    required String packageListOutput,
    required String packageDumpOutput,
    String launcherActivitiesOutput = '',
  }) {
    final launchablePackages = launcherPackages(launcherActivitiesOutput);
    final dump = _parsePackageDump(packageDumpOutput);
    final result = <AdbApplication>[];
    final linePattern = RegExp(
      r'^package:(.+)=([A-Za-z0-9_]+(?:\.[A-Za-z0-9_]+)+|android)((?:\s+.*)?)$',
    );
    for (final rawLine in const LineSplitter().convert(packageListOutput)) {
      final match = linePattern.firstMatch(rawLine.trim());
      if (match == null) continue;
      final packageName = match.group(2)!;
      if (!_looksLikePackageName(packageName)) continue;
      final apkPath = match.group(1)!;
      final metadata = match.group(3)!;
      final details = dump[packageName];
      result.add(
        AdbApplication(
          packageName: packageName,
          name: packageName,
          type: _isSystemPath(apkPath)
              ? AdbApplicationType.system
              : AdbApplicationType.user,
          enabled: details?.enabled ?? true,
          versionName: details?.versionName,
          versionCode:
              int.tryParse(
                RegExp(r'\bversionCode:(\d+)').firstMatch(metadata)?.group(1) ??
                    '',
              ) ??
              details?.versionCode,
          apkPath: apkPath,
          uid: int.tryParse(
            RegExp(r'\buid:(\d+)').firstMatch(metadata)?.group(1) ?? '',
          ),
          launchable: launchablePackages.contains(packageName),
        ),
      );
    }
    result.sort((a, b) {
      final byName = a.name.toLowerCase().compareTo(b.name.toLowerCase());
      return byName != 0 ? byName : a.packageName.compareTo(b.packageName);
    });
    return List<AdbApplication>.unmodifiable(result);
  }

  /// 解析 `dumpsys package <name>` / `dumpsys package packages` 输出中的版本信息。
  static Map<String, ({String? versionName, int? versionCode, bool enabled})>
  parsePackageDump(String output) => {
    for (final entry in parsePackageInstallDump(output).entries)
      entry.key: (
        versionName: entry.value.versionName,
        versionCode: entry.value.versionCode,
        enabled: entry.value.enabled,
      ),
  };

  /// 解析包安装详情，含当前生效包与 Hidden system 底包。
  static Map<String, AdbPackageInstallDump> parsePackageInstallDump(
    String output,
  ) {
    final result = <String, AdbPackageInstallDump>{};
    String? packageName;
    String? versionName;
    int? versionCode;
    String? codePath;
    var enabled = true;
    var inHiddenSystem = false;
    String? hiddenPackageName;
    String? hiddenVersionName;
    int? hiddenVersionCode;
    String? hiddenCodePath;

    void commitActive() {
      final name = packageName;
      if (name == null) return;
      final existing = result[name];
      result[name] = AdbPackageInstallDump(
        versionName: versionName,
        versionCode: versionCode,
        enabled: enabled,
        codePath: codePath,
        systemVersionName: existing?.systemVersionName,
        systemVersionCode: existing?.systemVersionCode,
        systemCodePath: existing?.systemCodePath,
      );
    }

    void commitHidden() {
      final name = hiddenPackageName;
      if (name == null) return;
      final existing = result[name];
      result[name] = AdbPackageInstallDump(
        versionName: existing?.versionName,
        versionCode: existing?.versionCode,
        enabled: existing?.enabled ?? true,
        codePath: existing?.codePath,
        systemVersionName: hiddenVersionName,
        systemVersionCode: hiddenVersionCode,
        systemCodePath: hiddenCodePath,
      );
    }

    for (final line in const LineSplitter().convert(output)) {
      final trimmed = line.trim();
      if (trimmed.startsWith('Hidden system packages:')) {
        commitActive();
        packageName = null;
        inHiddenSystem = true;
        continue;
      }
      final packageMatch = RegExp(r'^Package \[([^\]]+)\]').firstMatch(trimmed);
      if (packageMatch != null) {
        if (inHiddenSystem) {
          commitHidden();
          hiddenPackageName = packageMatch.group(1);
          hiddenVersionName = null;
          hiddenVersionCode = null;
          hiddenCodePath = null;
        } else {
          commitActive();
          packageName = packageMatch.group(1);
          versionName = null;
          versionCode = null;
          codePath = null;
          enabled = true;
        }
        continue;
      }
      if (inHiddenSystem) {
        if (hiddenPackageName == null) continue;
        if (trimmed.startsWith('versionCode=')) {
          hiddenVersionCode = int.tryParse(
            RegExp(r'versionCode=(\d+)').firstMatch(trimmed)?.group(1) ?? '',
          );
        } else if (trimmed.startsWith('versionName=')) {
          final value = trimmed.substring('versionName='.length).trim();
          hiddenVersionName = value == 'null' || value.isEmpty ? null : value;
        } else if (trimmed.startsWith('codePath=')) {
          hiddenCodePath = trimmed.substring('codePath='.length).trim();
        }
        continue;
      }
      if (packageName == null) continue;
      if (trimmed.startsWith('versionCode=')) {
        versionCode = int.tryParse(
          RegExp(r'versionCode=(\d+)').firstMatch(trimmed)?.group(1) ?? '',
        );
      } else if (trimmed.startsWith('versionName=')) {
        final value = trimmed.substring('versionName='.length).trim();
        versionName = value == 'null' || value.isEmpty ? null : value;
      } else if (trimmed.startsWith('codePath=')) {
        codePath = trimmed.substring('codePath='.length).trim();
      } else if (trimmed.startsWith('User 0:')) {
        final state = int.tryParse(
          RegExp(r'\benabled=(\d+)').firstMatch(trimmed)?.group(1) ?? '',
        );
        if (state != null) enabled = state == 0 || state == 1;
      }
    }
    if (inHiddenSystem) {
      commitHidden();
    } else {
      commitActive();
    }
    return result;
  }

  static Map<String, ({String? versionName, int? versionCode, bool enabled})>
  _parsePackageDump(String output) => parsePackageDump(output);

  /// 从 `pm path` 输出中优先取 `/data/app` 路径。
  static String? preferredApkPath(String output) {
    String? fallback;
    for (final line in const LineSplitter().convert(output)) {
      final match = RegExp(r'^package:(.+)$').firstMatch(line.trim());
      if (match == null) continue;
      final path = match.group(1)!;
      if (!_isSystemPath(path)) return path;
      fallback ??= path;
    }
    return fallback;
  }

  static bool _isSystemPath(String path) =>
      !path.startsWith('/data/app/') && !path.startsWith('/mnt/expand/');

  static bool _looksLikePackageName(String value) =>
      value == 'android' ||
      RegExp(r'^[A-Za-z0-9_]+(?:\.[A-Za-z0-9_]+)+$').hasMatch(value);
}

final class AdbApplicationManager {
  const AdbApplicationManager({required this.adbClient, required this.serial});

  final AdbClient adbClient;
  final String serial;

  Future<void> startApplication(
    String packageName, {
    bool forceStopFirst = false,
    AdbCancellationToken? cancellationToken,
  }) async {
    _validatePackageName(packageName);
    if (forceStopFirst) {
      await stopApplication(packageName, cancellationToken: cancellationToken);
    }
    final resolved = await adbClient.shell(serial, <String>[
      'cmd',
      'package',
      'resolve-activity',
      '--brief',
      '-a',
      'android.intent.action.MAIN',
      '-c',
      'android.intent.category.LAUNCHER',
      packageName,
    ], cancellationToken: cancellationToken);
    final resolveOutput = _decodeResult(resolved);
    final component = const LineSplitter()
        .convert(resolveOutput)
        .map((line) => line.trim())
        .where((line) => line.contains('/') && !line.contains(' '))
        .lastOrNull;
    if (!resolved.isSuccess || component == null) {
      throw AdbApplicationOperationException(
        operation: AdbApplicationOperation.start,
        packageName: packageName,
        message: 'Application has no launchable activity',
        cause: resolveOutput.trim(),
      );
    }
    final started = await adbClient.shell(serial, <String>[
      'am',
      'start',
      '-n',
      component,
    ], cancellationToken: cancellationToken);
    if (!started.isSuccess || _decodeResult(started).contains('Error:')) {
      throw AdbApplicationOperationException(
        operation: AdbApplicationOperation.start,
        packageName: packageName,
        message: 'Unable to start application',
        cause: _decodeResult(started).trim(),
      );
    }
  }

  Future<void> stopApplication(
    String packageName, {
    AdbCancellationToken? cancellationToken,
  }) async {
    _validatePackageName(packageName);
    final result = await adbClient.shell(serial, <String>[
      'am',
      'force-stop',
      packageName,
    ], cancellationToken: cancellationToken);
    if (!result.isSuccess) {
      throw AdbApplicationOperationException(
        operation: AdbApplicationOperation.stop,
        packageName: packageName,
        message: 'Unable to stop application',
        cause: _decodeResult(result).trim(),
      );
    }
  }

  /// 查询单个包名的安装信息；未安装时返回 null。
  ///
  /// 对「系统预装 + /data 覆盖安装」的包，[AdbApplication.versionName] 为当前生效版本，
  /// [AdbApplication.systemVersionName] 为 Hidden system 底包版本。
  Future<AdbApplication?> getApplication(
    String packageName, {
    AdbCancellationToken? cancellationToken,
  }) async {
    _validatePackageName(packageName);
    final dumpResult = await adbClient.shell(serial, <String>[
      'dumpsys',
      'package',
      packageName,
    ], cancellationToken: cancellationToken);
    if (!dumpResult.isSuccess) return null;
    final dumpOutput = utf8.decode(dumpResult.stdout, allowMalformed: true);
    final details =
        AdbApplicationParser.parsePackageInstallDump(dumpOutput)[packageName];
    if (details == null ||
        (details.versionName == null &&
            details.versionCode == null &&
            details.codePath == null &&
            details.systemVersionName == null)) {
      return null;
    }

    String? apkPath = details.codePath;
    final pathResult = await adbClient.shell(serial, <String>[
      'pm',
      'path',
      packageName,
    ], cancellationToken: cancellationToken);
    if (pathResult.isSuccess) {
      apkPath =
          AdbApplicationParser.preferredApkPath(
            utf8.decode(pathResult.stdout, allowMalformed: true),
          ) ??
          apkPath;
    }

    return AdbApplication(
      packageName: packageName,
      name: packageName,
      type: apkPath != null && AdbApplicationParser._isSystemPath(apkPath)
          ? AdbApplicationType.system
          : AdbApplicationType.user,
      enabled: details.enabled,
      versionName: details.versionName,
      versionCode: details.versionCode,
      apkPath: apkPath,
      systemVersionName: details.systemVersionName,
      systemVersionCode: details.systemVersionCode,
      systemApkPath: details.systemCodePath,
    );
  }

  Future<List<AdbApplication>> listApplications({
    AdbCancellationToken? cancellationToken,
  }) async {
    final results = await Future.wait(<Future<AdbCommandResult>>[
      adbClient.shell(serial, const <String>[
        'pm',
        'list',
        'packages',
        '-f',
        '-U',
        '--show-versioncode',
      ], cancellationToken: cancellationToken),
      adbClient.shell(serial, const <String>[
        'dumpsys',
        'package',
        'packages',
      ], cancellationToken: cancellationToken),
      adbClient.shell(serial, const <String>[
        'cmd',
        'package',
        'query-activities',
        '--brief',
        '-a',
        'android.intent.action.MAIN',
        '-c',
        'android.intent.category.LAUNCHER',
      ], cancellationToken: cancellationToken),
    ]);
    if (!results[0].isSuccess) {
      throw AdbException(
        AdbErrorCode.commandFailed,
        'Unable to list Android packages',
        exitCode: results[0].exitCode,
      );
    }
    String decode(AdbCommandResult result) =>
        utf8.decode(result.stdout, allowMalformed: true);
    return AdbApplicationParser.merge(
      packageListOutput: decode(results[0]),
      packageDumpOutput: results[1].isSuccess ? decode(results[1]) : '',
      launcherActivitiesOutput: results[2].isSuccess ? decode(results[2]) : '',
    );
  }

  static void _validatePackageName(String packageName) {
    if (!AdbApplicationParser._looksLikePackageName(packageName)) {
      throw ArgumentError.value(
        packageName,
        'packageName',
        'Invalid package name',
      );
    }
  }

  static String _decodeResult(AdbCommandResult result) => utf8.decode(<int>[
    ...result.stdout,
    ...result.stderr,
  ], allowMalformed: true);
}

final class AdbPackageInstallDump {
  const AdbPackageInstallDump({
    this.versionName,
    this.versionCode,
    this.enabled = true,
    this.codePath,
    this.systemVersionName,
    this.systemVersionCode,
    this.systemCodePath,
  });

  final String? versionName;
  final int? versionCode;
  final bool enabled;
  final String? codePath;
  final String? systemVersionName;
  final int? systemVersionCode;
  final String? systemCodePath;
}
