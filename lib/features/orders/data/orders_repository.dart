import 'package:supabase_flutter/supabase_flutter.dart';

import '../../../core/network/supabase_client.dart';
import '../models/branch.dart';
import '../models/order.dart';

/// The branches the app can offer, plus whether they are real database rows or
/// the bundled offline stand-ins.
///
/// The bundled branches do not have real `branches.id` UUIDs, so an order built
/// on them would fail the `orders.branch_id` foreign key. Callers must check
/// [usedFallbackData] and tell the user, instead of pretending the data is live.
class BranchCatalog {
  final List<Branch> branches;

  /// True when [branches] came from [OrdersRepository.bundledBranches] rather
  /// than from the `branches` table.
  final bool usedFallbackData;

  const BranchCatalog({required this.branches, required this.usedFallbackData});

  factory BranchCatalog.bundledFallback() => const BranchCatalog(
        branches: OrdersRepository.bundledBranches,
        usedFallbackData: true,
      );
}

/// A clear, user-facing reason the order was not placed. The Edge Function
/// sends validation messages from the database; those must reach the customer
/// instead of a generic network error.
class OrderPlacementException implements Exception {
  final String message;

  const OrderPlacementException(this.message);

  @override
  String toString() => message;
}

class OrdersRepository {
  /// Resolved lazily, mirroring `RiderRepository`: a test can construct this
  /// without the global Supabase client having been initialised.
  final SupabaseClient? _injectedClient;

  OrdersRepository({SupabaseClient? client}) : _injectedClient = client;

  SupabaseClient get client => _injectedClient ?? supabase;

  Future<BranchCatalog> fetchBranches() async {
    try {
      final res = await client.from('branches').select();
      return buildBranchCatalogFromRows(
        (res as List).cast<Map<String, dynamic>>(),
      );
    } catch (_) {
      return BranchCatalog.bundledFallback();
    }
  }

  /// Bundled branches used when the `branches` table is empty or unreachable,
  /// so checkout always has something to offer (mirrors the menu fallback).
  static const List<Branch> bundledBranches = [
    Branch(
      id: 'branch_abbottabad',
      name: 'Mr. Pizza – Abbottabad',
      latitude: 34.1688,
      longitude: 73.2215,
    ),
    Branch(
      id: 'branch_mansehra',
      name: 'Mr. Pizza – Mansehra',
      latitude: 34.3302,
      longitude: 73.1969,
    ),
  ];

  /// Turns raw `branches` rows into a [BranchCatalog], falling back to the
  /// bundled branches when the table has no rows.
  static BranchCatalog buildBranchCatalogFromRows(
    List<Map<String, dynamic>> rows,
  ) {
    if (rows.isEmpty) return BranchCatalog.bundledFallback();
    final branches = rows.map(Branch.fromMap).toList()
      ..sort((a, b) => a.name.compareTo(b.name));
    return BranchCatalog(branches: branches, usedFallbackData: false);
  }

  /// The delivery fee charged by [branchId], or null when that branch has no
  /// settings row yet.
  ///
  /// Read per branch because the fee is a per-branch decision. A single-row
  /// read would be wrong the moment a second branch exists, and `.limit(1)`
  /// would silently return whichever branch happened to be first.
  Future<double?> fetchBranchDeliveryFee(String branchId) async {
    final row = await client
        .from('store_settings')
        .select('delivery_fee')
        .eq('branch_id', branchId)
        .maybeSingle();

    final fee = row?['delivery_fee'];
    return fee is num ? fee.toDouble() : null;
  }

  /// Whether [branchId] charges tax and at what percentage.
  ///
  /// Read per branch like the delivery fee: the two branches can decide
  /// differently. A missing settings row or a read failure (including the
  /// columns not existing before the migration is applied) returns the
  /// historical default — tax on at 8% — rather than failing checkout over a
  /// configuration gap.
  Future<BranchTaxSettings> fetchBranchTaxSettings(String branchId) async {
    try {
      final row = await client
          .from('store_settings')
          .select('tax_enabled, tax_rate')
          .eq('branch_id', branchId)
          .maybeSingle();
      return BranchTaxSettings.fromRow(row);
    } catch (_) {
      return BranchTaxSettings.defaults;
    }
  }

  /// Inserts the order header plus one `order_items` row per cart line, and
  /// returns the new order's id.
  ///
  /// The id comes back because a voucher can only be redeemed once the order
  /// exists — `redeem_voucher` reads the subtotal and menu items back off the
  /// order rows instead of trusting the cart the customer was shown.
  Future<String> placeOrder(Order order) async {
    late final FunctionResponse response;
    try {
      response = await client.functions.invoke(
        'create-order',
        body: order.toEdgePayload(),
      );
    } on FunctionException catch (error) {
      // Non-2xx responses are thrown by functions_client with the JSON body
      // attached as `details`, so the friendly server message survives.
      final details = error.details;
      final message = details is Map<String, dynamic>
          ? details['error']?.toString()
          : details?.toString();
      throw OrderPlacementException(_cleanOrderError(message));
    }

    final data = response.data;
    if (data is Map<String, dynamic> && data['ok'] == true) {
      final orderId = data['order_id']?.toString();
      if (orderId != null && orderId.isNotEmpty) return orderId;
    }

    final message = data is Map<String, dynamic>
        ? data['error']?.toString()
        : data?.toString();
    throw OrderPlacementException(_cleanOrderError(message));
  }

  static String _cleanOrderError(String? message) {
    if (message == null || message.isEmpty || message == 'null') {
      return 'The order could not be placed. Please try again.';
    }
    return message;
  }
}