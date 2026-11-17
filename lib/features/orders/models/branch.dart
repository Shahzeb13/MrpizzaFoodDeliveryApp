import '../../../core/geo/geo.dart';
import '../../profile/models/profile.dart';

/// A restaurant branch from the `branches` table.
class Branch {
  final String id;
  final String name;
  final double? latitude;
  final double? longitude;

  const Branch({
    required this.id,
    required this.name,
    this.latitude,
    this.longitude,
  });

  factory Branch.fromMap(Map<String, dynamic> map) {
    return Branch(
      id: map['id'] as String,
      name: (map['name'] as String?) ?? '',
      latitude: (map['latitude'] as num?)?.toDouble(),
      longitude: (map['longitude'] as num?)?.toDouble(),
    );
  }

  /// Great-circle distance (km) from this branch to a point.
  double? distanceTo(double lat, double lng) {
    final branchLat = latitude;
    final branchLng = longitude;
    if (branchLat == null || branchLng == null) return null;
    return haversineKm(branchLat, branchLng, lat, lng);
  }

  /// Haversine distance in kilometers between two lat/lng points.
  static double haversineKm(double lat1, double lon1, double lat2, double lon2) =>
      Geo.haversineKm(lat1, lon1, lat2, lon2);
}

/// Whether a branch charges tax, and at what percentage, from `store_settings`.
///
/// The rate is a percentage (8 means 8%), matching what the dashboard card
/// writes. The defaults mirror the app's historical behaviour — tax on at 8% —
/// so a branch without a settings row, or a deployment where the columns do not
/// exist yet, keeps charging what it always charged instead of silently
/// changing the prices customers see.
class BranchTaxSettings {
  final bool enabled;
  final double ratePercent;

  const BranchTaxSettings({
    required this.enabled,
    required this.ratePercent,
  });

  static const BranchTaxSettings defaults =
      BranchTaxSettings(enabled: true, ratePercent: 8);

  factory BranchTaxSettings.fromRow(Map<String, dynamic>? row) {
    if (row == null) return defaults;
    final rate = row['tax_rate'];
    final enabledRaw = row['tax_enabled'];
    return BranchTaxSettings(
      enabled: enabledRaw is bool ? enabledRaw : true,
      ratePercent: rate is num ? rate.toDouble() : defaults.ratePercent,
    );
  }
}

/// Outcome of trying to pick the branch nearest to a delivery address.
///
/// [isNearestToAddress] is false whenever we could not prove a branch was the
/// closest one — either because the address has no coordinates yet, or because
/// the branch records have no coordinates. Callers must not describe the branch
/// as "nearest" in that case.
class BranchSelection {
  final Branch? branch;
  final bool isNearestToAddress;

  const BranchSelection({required this.branch, required this.isNearestToAddress});

  static const BranchSelection none =
      BranchSelection(branch: null, isNearestToAddress: false);

  /// Picks the branch with the smallest straight-line distance to [address].
  ///
  /// Requires coordinates on both sides. When either side is missing, no
  /// nearest branch is claimed: [branch] is left null for an unpinned address
  /// (the customer must choose) and falls back to the first branch when only
  /// the branch records are missing coordinates.
  static BranchSelection selectNearestBranch(
    UserAddress address,
    List<Branch> branches,
  ) {
    return selectNearestBranchToPoint(
      latitude: address.latitude,
      longitude: address.longitude,
      branches: branches,
    );
  }

  /// Picks the branch closest to a raw coordinate, with no saved address
  /// involved.
  ///
  /// This is the path a live map pin takes: the customer chose a position on
  /// screen, so the closest branch can be worked out even when nothing has been
  /// saved to the `addresses` table yet. When no branch carries coordinates
  /// the first branch is returned but no nearest claim is made, because nothing
  /// was actually compared.
  static BranchSelection selectNearestBranchToPoint({
    required double? latitude,
    required double? longitude,
    required List<Branch> branches,
  }) {
    if (branches.isEmpty) return none;
    if (latitude == null || longitude == null) return none;

    Branch? nearest;
    var minDistance = double.infinity;
    for (final branch in branches) {
      final distance = branch.distanceTo(latitude, longitude);
      if (distance == null) continue;
      if (distance < minDistance) {
        minDistance = distance;
        nearest = branch;
      }
    }

    if (nearest != null) {
      return BranchSelection(branch: nearest, isNearestToAddress: true);
    }
    return BranchSelection(
      branch: branches.first,
      isNearestToAddress: false,
    );
  }
}

/// How far a branch will carry an order, in a straight line.
///
/// The branches serve Abbottabad and Mansehra; 25 km around each covers both
/// cities with room to spare, while a city the shop has never delivered to —
/// Lahore is more than 300 km away — reads as unmistakably outside. It is a
/// straight-line coverage check ("is this even our city?"), not a route
/// estimate, and it is derived from real branch coordinates rather than an
/// invented area table.
const double branchDeliveryRadiusKm = 25.0;

/// Straight-line km from the point to the nearest branch that has
/// coordinates, or null.
///
/// Null when the point or every branch lacks coordinates: coverage cannot be
/// judged, and callers must never refuse an order they could not measure.
double? distanceToNearestBranch({
  required double? latitude,
  required double? longitude,
  required List<Branch> branches,
}) {
  if (latitude == null || longitude == null) return null;
  double? nearest;
  for (final branch in branches) {
    final distance = branch.distanceTo(latitude, longitude);
    if (distance == null) continue;
    if (nearest == null || distance < nearest) nearest = distance;
  }
  return nearest;
}

/// True when the point is measurably beyond EVERY branch's delivery radius.
///
/// Only coordinates on both sides can prove "outside", so a point the app
/// could not locate (a typed address that never geocoded, branch rows without
/// coordinates) reads false — the app must not refuse an order it could not
/// measure. Measured against the NEAREST branch on purpose: the question is
/// whether the customer's area is served at all. An in-area address paired
/// with a far branch is a branch-selection matter, and the delivery note on
/// checkout already names the branch that will actually fulfil the order.
bool isOutsideDeliveryArea({
  required double? latitude,
  required double? longitude,
  required List<Branch> branches,
}) {
  final nearest = distanceToNearestBranch(
    latitude: latitude,
    longitude: longitude,
    branches: branches,
  );
  return nearest != null && nearest > branchDeliveryRadiusKm;
}