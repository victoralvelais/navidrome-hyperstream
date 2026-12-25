part of 'external_sources.dart';

const _upstream =
    'https://raw.githubusercontent.com/mornyeapp/Mornye-Extension/main';
const _hostVersion = '5.6.0';
const _unsupportedSharedDevice = 'unsupported_shared_device_verification';

bool _requiresSharedDevice(Object failure) =>
    failure is MornyeHostException &&
    failure.detail == _unsupportedSharedDevice;

String _sharedDeviceStatus(String version) =>
    'Version $version requires shared device verification with an unsupported configuration.';

const _packages = {
  'spotify-web': 'spotify-web',
  'qobuz-web': 'qobuz-web',
  'tidal-web': 'tidal-web',
  'soundcloud': 'soundcloud',
  'ytmusic-spotiflac': 'ytmusic-spotiflac',
  'amazon': 'amzn',
  'deezer': 'deezer',
};
final _releaseNumber = RegExp(
  r'^(0|[1-9][0-9]{0,8})\.(0|[1-9][0-9]{0,8})\.(0|[1-9][0-9]{0,8})$',
);

List<int> _parts(String value) {
  if (!_releaseNumber.hasMatch(value)) throw const FormatException();
  return value.split('.').map(int.parse).toList();
}

int _compareRelease(String a, String b) {
  final left = _parts(a), right = _parts(b);
  for (var i = 0; i < 3; i++) {
    if (left[i] != right[i]) return left[i].compareTo(right[i]);
  }
  return 0;
}

class _RegistryRelease {
  _RegistryRelease(Map entry, MornyeExtension installed)
    : version = entry['version'] as String,
      minimum = entry['min_app_version'] as String,
      url = Uri.parse(entry['download_url'] as String),
      digest = entry['sha256'] as String {
    final file = '${_packages[installed.id]}.sflx';
    _parts(version);
    _parts(minimum);
    if (entry['runtime'] != 'javascript' ||
        !RegExp(r'^[0-9a-f]{64}$').hasMatch(digest) ||
        url.toString() != '$_upstream/extensions/$file' ||
        installed.url.pathSegments.last != file) {
      throw const FormatException();
    }
  }
  final String version, minimum, digest;
  final Uri url;
}

bool _hasUpstreamRegistry(MornyeExtension extension) {
  final file = _packages[extension.id];
  final path = extension.url.pathSegments;
  return file != null &&
      path.length == 5 &&
      RegExp(r'^[0-9a-f]{40}$').hasMatch(path[2]) &&
      extension.url.toString() ==
          'https://raw.githubusercontent.com/mornyeapp/Mornye-Extension/${path[2]}/extensions/$file.sflx';
}

Future<void> _checkInstalledUpdates(
  MornyeSources sources, {
  required bool refreshCatalog,
  Set<String>? onlyProviders,
}) async {
  if (sources._disposed) return;
  if (refreshCatalog) {
    try {
      await sources.refresh();
    } on Object {
      for (final e in sources.extensions.where(
        (e) => e.installed && _packages.containsKey(e.id),
      )) {
        sources._setUpdateStatus(
          e.id,
          'Installed version check failed · retry available',
        );
      }
      return;
    }
  }
  if (sources._disposed) return;
  final installed = sources.extensions
      .where(
        (e) =>
            e.installed &&
            _packages.containsKey(e.id) &&
            (onlyProviders == null || onlyProviders.contains(e.id)),
      )
      .toList();
  sources._newlyInstalled.removeAll(installed.map((e) => e.id));
  if (installed.isEmpty) return;
  final failed = <String>{};
  final status = sources._setUpdateStatus;

  for (final e in installed) {
    if (sources._disposed) return;
    try {
      if (e.rolledBackFrom != null) {
        status(e.id, 'Previous version restored');
      }
      if (e.updateAvailable && e.rolledBackFrom != e.pinnedVersion) {
        status(e.id, 'Updating to ${e.pinnedVersion}…');
        await sources._installVerifiedPackage(e);
        if (sources._disposed) return;
        await sources.refresh();
      }
    } on Object catch (failure) {
      failed.add(e.id);
      status(
        e.id,
        _requiresSharedDevice(failure)
            ? _sharedDeviceStatus(e.pinnedVersion)
            : 'Update failed · retry available',
      );
    }
  }
  if (sources._disposed) return;
  // Only entries pinned from the supported upstream repository have a registry.
  final registryProviders = installed.where(_hasUpstreamRegistry).toList();
  if (registryProviders.isEmpty) return;
  List entries;
  try {
    final bytes = await sources._registryBytes(
      Uri.parse('$_upstream/registry-unified.json'),
    );
    if (bytes.length > 512 * 1024) throw const FormatException();
    final root = jsonDecode(utf8.decode(bytes));
    if (root is! Map || root['version'] != 1 || root['extensions'] is! List) {
      throw const FormatException();
    }
    entries = root['extensions'] as List;
  } on Object {
    for (final e in registryProviders.where((e) => !failed.contains(e.id))) {
      status(
        e.id,
        e.rolledBackFrom == null
            ? 'Update check failed · retry available'
            : 'Previous version restored · update check failed',
      );
    }
    return;
  }
  for (final e in registryProviders) {
    if (sources._disposed) return;
    final current = sources.extensions
        .where((item) => item.id == e.id && item.installed)
        .firstOrNull;
    if (current == null) continue;
    String? attemptedVersion;
    try {
      final entry = entries.whereType<Map>().singleWhere(
        (r) => r['id'] == e.id,
      );
      final release = _RegistryRelease(entry, current);
      final compared = _compareRelease(release.version, current.version);
      final pinned = _parts(e.pinnedVersion),
          candidate = _parts(release.version);
      String? blocked;
      if (release.version == current.rolledBackFrom) {
        blocked = 'Previous version restored · awaiting another release';
      } else if (compared <= 0) {
        blocked = compared == 0
            ? 'Up to date'
            : 'Installed version is newer than registry';
      } else if (_compareRelease(release.version, e.pinnedVersion) <= 0) {
        blocked = 'Registry version is at or below the bundled version';
      } else if (candidate[0] > pinned[0]) {
        blocked = 'Version ${release.version} awaits compatibility review';
      } else if (candidate[0] != _parts(current.version)[0]) {
        blocked =
            'Install bundled version ${e.pinnedVersion} to receive updates';
      } else if (_compareRelease(release.minimum, _hostVersion) > 0) {
        blocked =
            'Version ${release.version} requires Mornye ${release.minimum} or later';
      }
      if (blocked != null) {
        if (!failed.contains(e.id)) status(e.id, blocked);
        continue;
      }
      if (sources._unsupportedPackages.contains((e.id, release.digest))) {
        status(e.id, _sharedDeviceStatus(release.version));
        continue;
      }
      attemptedVersion = release.version;
      status(e.id, 'Updating to ${release.version}…');
      await sources._installVerifiedPackage(current, release: release);
      if (sources._disposed) return;
      await sources.refresh();
      status(e.id, 'Updated to ${release.version}');
    } on Object catch (failure) {
      if (attemptedVersion != null && _requiresSharedDevice(failure)) {
        status(e.id, _sharedDeviceStatus(attemptedVersion));
      } else if (attemptedVersion != null || !failed.contains(e.id)) {
        status(e.id, 'Update check or installation failed · retry available');
      }
    }
  }
}
