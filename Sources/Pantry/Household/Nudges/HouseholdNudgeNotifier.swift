import Foundation
import UserNotifications

/// Turns a nudge that arrived over CloudKit into something the user actually
/// sees.
///
/// **Why the alert is built here rather than carried in the push.** A shared
/// CloudKit database only supports zone- and database-level subscriptions —
/// `CKQuerySubscription`, the one that can filter by record type and
/// interpolate field values into an alert, is private-database only. So the
/// push is deliberately *silent* (`shouldSendContentAvailable`), and it says
/// nothing: it wakes the app, the app fetches the zone, and the sentence is
/// written on the receiving device from the record it just read. That is both
/// richer than anything the payload could have carried and more private —
/// what the household needs never passes through a notification server.
///
/// **The push is a shortcut, not the delivery mechanism.** Silent pushes are
/// low priority and iOS throttles or drops them freely. The nudge is a record,
/// so a dropped push costs lateness and not the message: the 60-second poll
/// and the next foreground sync both find it. Anything built on top of this
/// must keep that property.
@MainActor
enum HouseholdNudgeNotifier {
  /// Asks for permission, once, at the point the user first raises or receives
  /// a nudge — not at launch. Someone who never shares a household is never
  /// asked, which is the same rule the rest of this feature follows.
  @discardableResult
  static func requestAuthorizationIfNeeded() async -> Bool {
    let center = UNUserNotificationCenter.current()
    let settings = await center.notificationSettings()
    switch settings.authorizationStatus {
    case .authorized, .provisional, .ephemeral:
      return true
    case .denied:
      // Asking again does nothing — iOS shows the prompt once. The in-app
      // banner is the fallback, and it is why a denied prompt is not a dead
      // end for this feature.
      return false
    case .notDetermined:
      return (try? await center.requestAuthorization(options: [.alert, .sound])) ?? false
    @unknown default:
      return false
    }
  }

  /// Posts one local notification per nudge that is new to this device.
  ///
  /// Silent on an empty list, and silent for nudges this phone raised —
  /// `NudgeStore.applyRemote` has already filtered those out, because being
  /// notified about your own request is the fastest way to make someone turn
  /// notifications off.
  static func present(_ nudges: [UrgentRequest]) async {
    guard !nudges.isEmpty else { return }
    guard await requestAuthorizationIfNeeded() else { return }
    let center = UNUserNotificationCenter.current()
    let share = HouseholdShareStore.shared
    for nudge in nudges {
      let content = UNMutableNotificationContent()
      content.title = "Needed now"
      content.body = nudge.alertBody(from: share.attribution(for: nudge.addedBy))
      content.sound = .default
      // Keyed on the nudge, so asking again for the same thing replaces the
      // banner rather than stacking a second one beside it.
      let request = UNNotificationRequest(
        identifier: "nudge-\(nudge.id.uuidString)", content: content, trigger: nil)
      try? await center.add(request)
    }
  }

  /// Withdraws banners for nudges that have been answered or have expired, so
  /// Notification Centre does not keep asking for coriander somebody bought an
  /// hour ago.
  static func withdraw(_ ids: [UUID]) {
    guard !ids.isEmpty else { return }
    UNUserNotificationCenter.current()
      .removeDeliveredNotifications(withIdentifiers: ids.map { "nudge-\($0.uuidString)" })
  }
}
