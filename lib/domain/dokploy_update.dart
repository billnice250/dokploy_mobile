/// Only stable, numeric Dokploy releases are eligible for in-app upgrades.
class DokployVersion implements Comparable<DokployVersion> {
  const DokployVersion._(this.major, this.minor, this.patch);

  final int major;
  final int minor;
  final int patch;

  static DokployVersion? parse(Object? raw) {
    if (raw is! String || raw.length > 32) return null;
    final value = raw.trim();
    final match = RegExp(
      r'^v?(0|[1-9][0-9]{0,8})\.(0|[1-9][0-9]{0,8})\.(0|[1-9][0-9]{0,8})$',
    ).firstMatch(value);
    if (match == null || match.end != value.length) return null;
    return DokployVersion._(
      int.parse(match[1]!),
      int.parse(match[2]!),
      int.parse(match[3]!),
    );
  }

  @override
  int compareTo(DokployVersion other) {
    if (major != other.major) return major.compareTo(other.major);
    if (minor != other.minor) return minor.compareTo(other.minor);
    return patch.compareTo(other.patch);
  }

  @override
  String toString() => 'v$major.$minor.$patch';
}

class DokployUpdate {
  const DokployUpdate({this.installed, this.latest, this.offered = false});

  final DokployVersion? installed;
  final DokployVersion? latest;
  final bool offered;

  bool get available =>
      offered &&
      installed != null &&
      latest != null &&
      latest!.compareTo(installed!) > 0;
}
