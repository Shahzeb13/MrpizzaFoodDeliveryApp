import '../models/rider_delivery.dart';

/// The database transitions a rider can trigger.
enum RiderAction {
  accept,
  decline,
  markPickedUp,
  complete,
  fail,
  collectCash,
}

/// The label and action for the dashboard's one big button.
class RiderActionButton {
  final String label;
  final RiderAction action;

  const RiderActionButton({required this.label, required this.action});
}

/// The single next step for the active job, or null when there is nothing to do
/// yet (an unaccepted offer) or nothing left to do (finished).
///
/// Kept free of Flutter and Supabase so the lifecycle can be tested directly.
RiderActionButton? primaryActionFor(RiderDelivery delivery) {
  switch (delivery.assignmentStatus) {
    case 'accepted':
      return const RiderActionButton(
          label: "I've Picked Up", action: RiderAction.markPickedUp);
    case 'picked_up':
      return const RiderActionButton(
          label: 'Mark Delivered', action: RiderAction.complete);
    default:
      return null;
  }
}

/// The secondary action under the primary button, or null when there is nothing
/// extra to do.
///
/// Only ever "Cash Collected", and only once the job is finished: the primary
/// button is the delivery lifecycle, and taking the money is a separate fact
/// about the same job. Shown only for cash orders that are not settled yet,
/// because for an online order the money is already recorded and a button to
/// collect it would be a lie.
RiderActionButton? secondaryActionFor(RiderDelivery delivery) {
  if (delivery.assignmentStatus != 'delivered') return null;
  if (delivery.paymentMethod != 'cod') return null;
  if (delivery.paymentStatus == 'paid') return null;

  return const RiderActionButton(
      label: 'Cash Collected', action: RiderAction.collectCash);
}

/// Jobs waiting for this rider to accept or decline.
List<RiderDelivery> pendingOffersFor(List<RiderDelivery> deliveries) =>
    deliveries.where((d) => d.isOffer).toList();

/// Jobs the shop took back — a cancel or an unassign.
///
/// The rider declined nothing here, so these need their own notice on the
/// dashboard instead of quietly joining the history pile.
List<RiderDelivery> revokedDeliveriesFor(List<RiderDelivery> deliveries) =>
    deliveries.where((d) => d.isRevokedByAdmin).toList();

/// Jobs this rider is currently doing — accepted or picked up.
///
/// More than one at a time is legitimate: the old one-active-job-per-rider
/// unique index is gone, and the dashboard lists every active job so nothing
/// hides. There is no cap.
List<RiderDelivery> activeDeliveriesFor(List<RiderDelivery> deliveries) =>
    deliveries.where((d) => d.isActive).toList();

/// The job this rider is doing, if any — the first active one.
RiderDelivery? activeDeliveryFor(List<RiderDelivery> deliveries) {
  for (final delivery in deliveries) {
    if (delivery.isActive) return delivery;
  }
  return null;
}

/// Everything that has ended, newest first.
List<RiderDelivery> deliveredHistoryFor(List<RiderDelivery> deliveries) {
  final history = deliveries.where((d) => d.isHistory).toList()
    ..sort((a, b) {
      final aTime = a.deliveredAt ?? a.pickedUpAt ?? a.assignedAt;
      final bTime = b.deliveredAt ?? b.pickedUpAt ?? b.assignedAt;
      if (aTime == null || bTime == null) return 0;
      return bTime.compareTo(aTime);
    });
  return history;
}

/// How many deliveries this rider has completed.
int completedCountFor(List<RiderDelivery> deliveries) =>
    deliveries.where((d) => d.assignmentStatus == 'delivered').length;
