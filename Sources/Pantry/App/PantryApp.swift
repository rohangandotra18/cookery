import CloudKit
import SwiftUI
import UIKit
import UserNotifications

@main
struct PantryApp: App {
  @State private var model = PantryModel()
  /// Only here to install `SceneDelegate` — see below. SwiftUI still owns the
  /// window and the scene's content.
  @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

  var body: some Scene {
    WindowGroup {
      RootView(model: model)
    }
  }
}

/// Two reasons to exist: giving the window scene a delegate that can be handed
/// an accepted CloudKit share, and receiving the silent pushes that carry
/// household nudges.
final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
  /// Claims the notification centre before launch finishes.
  ///
  /// Without a delegate, iOS suppresses every banner for an app that is already
  /// in the foreground — so a household nudge raised while somebody had Cookery
  /// open was posted, accepted, and shown to nobody. That is the case it
  /// matters most in: the person who can go and get the coriander is the one
  /// holding the phone.
  func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
  ) -> Bool {
    UNUserNotificationCenter.current().delegate = self
    return true
  }

  /// `nonisolated` with a completion handler rather than the `async` spelling:
  /// `UNUserNotificationCenter` and `UNNotification` are not `Sendable`, so the
  /// async form cannot be satisfied by a main-actor method. Nothing here
  /// touches either object, so there is nothing to hop for.
  nonisolated func userNotificationCenter(
    _ center: UNUserNotificationCenter,
    willPresent notification: UNNotification,
    withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
  ) {
    completionHandler([.banner, .sound, .list])
  }

  func application(
    _ application: UIApplication,
    configurationForConnecting connectingSceneSession: UISceneSession,
    options: UIScene.ConnectionOptions
  ) -> UISceneConfiguration {
    let configuration = UISceneConfiguration(
      name: nil, sessionRole: connectingSceneSession.role)
    configuration.delegateClass = SceneDelegate.self
    return configuration
  }

  /// Where a household change wakes the app.
  ///
  /// The payload is deliberately empty — CloudKit's zone subscription sends
  /// content-available and nothing else, and the sentence the user reads is
  /// written on this device after the fetch. See `HouseholdNudgeNotifier`.
  ///
  /// The completion handler's answer matters more than it looks: reporting
  /// `.noData` for a wake-up that *did* bring something is how iOS learns this
  /// app is not worth waking, and it throttles the pushes accordingly. So the
  /// result is whatever the sync actually found.
  func application(
    _ application: UIApplication,
    didReceiveRemoteNotification userInfo: [AnyHashable: Any],
    fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void
  ) {
    guard CKNotification(fromRemoteNotificationDictionary: userInfo) != nil else {
      completionHandler(.noData)
      return
    }
    Task { @MainActor in
      let changed = await HouseholdShareStore.shared.handleRemoteNotification()
      completionHandler(changed ? .newData : .noData)
    }
  }

  /// Registration failing is not an error the user can do anything about, and
  /// it is not fatal to the feature: the sixty-second poll in `remoteChanges`
  /// still carries every nudge, just later. Swallowed rather than surfaced.
  func application(
    _ application: UIApplication,
    didFailToRegisterForRemoteNotificationsWithError error: Error
  ) {}
}

/// Where a tapped household invitation lands.
///
/// Accepting a `CKShare` is not something an app can opt into from its own
/// code: iOS hands the metadata to the scene delegate, or to nobody. Without
/// this — and without `CKSharingSupported` in `Info.plist` — the invitation
/// link a user taps in Messages opens in Safari, `acceptShare` is never
/// called, and the only way into a household is pasting a raw CloudKit URL
/// into the fallback field on the sharing screen.
final class SceneDelegate: NSObject, UIWindowSceneDelegate {
  func windowScene(
    _ windowScene: UIWindowScene, userDidAcceptCloudKitShareWith metadata: CKShare.Metadata
  ) {
    // Deliberately the window-scene method: the `UIApplicationDelegate`
    // spelling of this is deprecated as of iOS 26.
    accept(metadata)
  }

  /// The cold-start half, and it is a separate delivery rather than a duplicate.
  ///
  /// `windowScene(_:userDidAcceptCloudKitShareWith:)` is only called when the
  /// scene is already connected — i.e. Cookery was running when the invitation
  /// was tapped. Tapping the link with the app *not* running launches it and
  /// hands the metadata to the scene once, here, on `ConnectionOptions`. With
  /// only the warm hook, the commonest case — someone is sent an invitation,
  /// taps it, and Cookery launches — silently drops it, and the person is left
  /// with a screen offering to start a household of their own.
  func scene(
    _ scene: UIScene, willConnectTo session: UISceneSession,
    options connectionOptions: UIScene.ConnectionOptions
  ) {
    guard let metadata = connectionOptions.cloudKitShareMetadata else { return }
    accept(metadata)
  }

  private func accept(_ metadata: CKShare.Metadata) {
    Task { @MainActor in
      await HouseholdShareStore.shared.acceptShare(metadata)
    }
  }
}

struct RootView: View {
  var model: PantryModel
  /// Recipes, not the pantry. The tab the app opens on should be the one it is
  /// opened for, and it is now the leftmost one as well — a first tab that is
  /// not the selected tab reads as the app having lost your place.
  @State private var tab: AppTab = .recipes
  @State private var showOnboarding = false
  /// Observed rather than read once. `setupCompleted` is what "Run setup
  /// again" in Settings clears, and with only the `.onAppear` read below the
  /// wizard never came back: `RootView` is already on screen when the button is
  /// tapped, so nothing re-evaluated the flag and the setting silently did
  /// nothing until the next cold launch.
  @Bindable private var profile = HouseholdProfile.shared
  @Environment(\.scenePhase) private var scenePhase
  /// A recipe link another app handed us, waiting for the import sheet.
  @State private var pendingSharedLink: SharedRecipeLink?

  /// Four tabs, Recipes first. Cook and Plan were separate and are now one —
  /// see `RecipesView` — because choosing a dish and reading it are the same
  /// task. `cook` and `plan` are kept as spellings so the existing
  /// `-initialTab` launch arguments still land somewhere sensible.
  ///
  /// The case order is the tab-bar order, and Recipes leads it because that is
  /// what the app is opened for. The pantry is what feeds the recipes, not the
  /// other way round, and a cook who opens the app to find something to make
  /// should not have to move off the first tab to do it.
  enum AppTab: String, Hashable {
    case recipes, pantry, list, settings

    init?(rawValue: String) {
      switch rawValue {
      case "pantry": self = .pantry
      case "recipes", "cook", "plan": self = .recipes
      case "list": self = .list
      case "settings": self = .settings
      default: return nil
      }
    }
  }

  var body: some View {
    TabView(selection: $tab) {
      Tab("Recipes", systemImage: "fork.knife", value: AppTab.recipes) {
        RecipesView(model: model)
      }
      Tab("Pantry", systemImage: "cabinet.fill", value: AppTab.pantry) {
        PantryHomeView(model: model, showAddOnAppear: DebugLaunch.showAdd)
      }
      Tab("List", systemImage: "basket.fill", value: AppTab.list) {
        GroceryListView(model: model)
      }
      Tab("Settings", systemImage: "gearshape.fill", value: AppTab.settings) {
        SettingsView()
      }
    }
    .tint(Theme.terracotta)
    .onAppear {
      if DebugLaunch.resetProfile { HouseholdProfile.shared.reset() }
      if let initial = DebugLaunch.initialTab { tab = initial }
      if DebugLaunch.seedPantry { DebugLaunch.seed(into: model) }
    }
    // The account behind whatever session token is in the keychain. Best
    // effort and never blocking: signed out is a working state, and every
    // screen that needs an account asks for one at the point of use.
    // Then the household profile: restore it from the account on a fresh
    // install, or back the local one up — see `ProfileSync` for the rules.
    .task {
      await AccountStore.shared.restore()
      await ProfileSync.shared.start()
    }
    // A recipe link shared into Cookery from another app. `onOpenURL` fires
    // for both the custom scheme and a Universal Link, which is why the
    // parsing is one function rather than two entry points that drift.
    .onOpenURL { url in
      if let link = SharedRecipeLink.from(url) {
        pendingSharedLink = link
      }
    }
    // `autoStart` is the whole point of arriving this way. The tap on
    // Instagram's share sheet already said "put this in Cookery"; asking for a
    // second tap on a screen that has the link filled in asks a question that
    // has been answered. The sheet still shows who-can-see-it, so the choice
    // is not taken away — it is just no longer in front of the import.
    .sheet(item: $pendingSharedLink) { link in
      ShareRecipeView(initialLink: link.url, autoStart: true) { recipeId in
        tab = .recipes
        RecipesView.pendingRecipeID = recipeId
      }
    }
    // A screen outside the Recipes tab asking to open a recipe — the taste
    // profile in Settings does this. Same landing path as a shared link.
    .onReceive(NotificationCenter.default.publisher(for: .cookeryOpenRecipe)) { note in
      guard let id = note.userInfo?["id"] as? String else { return }
      RecipesView.pendingRecipeID = id
      tab = .recipes
    }
    // First launch asks who is eating, what they cannot eat, and how they
    // want to plan. Everything it collects stays editable in Settings.
    .fullScreenCover(isPresented: $showOnboarding) {
      OnboardingView()
    }
    .onAppear {
      showOnboarding = !profile.setupCompleted
    }
    .onChange(of: profile.setupCompleted) { _, done in
      showOnboarding = !done
    }
    // Coming back to the app is the moment a shared list is most likely to be
    // stale — someone else shopped while this phone was in a pocket. The
    // household transport polls, but only while a sharing-aware tab is open,
    // so foregrounding is the one hook that catches every route back in.
    // A no-op when sharing is off, which is the default.
    .onChange(of: scenePhase) { _, phase in
      switch phase {
      case .active:
        Task { await HouseholdShareStore.shared.sync() }
      case .background, .inactive:
        // The recipe cache coalesces its writes, so there can be a couple of
        // seconds of unwritten work in hand when the app leaves. Losing it
        // costs a re-fetch of everything the session just gathered, which is
        // exactly the cost the cache exists to avoid.
        RecipeCache.shared.flush()
      @unknown default:
        break
      }
    }
    // Pulls the week's planned dishes onto the device while there is a
    // connection to pull them with. A recipe is read in a kitchen, which is
    // reliably the worst signal in the house.
    .task {
      await RecipeService.shared.warmSavedRecipes()
    }
  }
}

extension Notification.Name {
  /// Posted by screens outside the Recipes tab (the taste profile) to open
  /// a recipe by id. `userInfo["id"]` is the recipe id.
  static let cookeryOpenRecipe = Notification.Name("cookeryOpenRecipe")
}

/// Launch-argument switches for driving the simulator during design review.
/// `xcrun simctl launch booted com.aptoswasthy.cookery -initialTab recipes -seedPantry 1 -showAdd 1`
/// Debug builds only; every switch is a no-op in Release.
enum DebugLaunch {
  static var initialTab: RootView.AppTab? {
    #if DEBUG
    UserDefaults.standard.string(forKey: "initialTab").flatMap(RootView.AppTab.init(rawValue:))
    #else
    nil
    #endif
  }

  static var showAdd: Bool {
    #if DEBUG
    UserDefaults.standard.bool(forKey: "showAdd")
    #else
    false
    #endif
  }

  static var seedPantry: Bool {
    #if DEBUG
    UserDefaults.standard.bool(forKey: "seedPantry")
    #else
    false
    #endif
  }

  /// Wipes the dietary profile so the setup wizard runs again.
  /// `xcrun simctl launch booted com.aptoswasthy.cookery -resetProfile 1`
  static var resetProfile: Bool {
    #if DEBUG
    UserDefaults.standard.bool(forKey: "resetProfile")
    #else
    false
    #endif
  }

  @MainActor
  static func seed(into model: PantryModel) {
    #if DEBUG
    // The disk, not `model.items`: this runs from `.onAppear` before the home
    // view's `.task` has loaded the model, so the in-memory check always saw
    // empty and a second seeded launch topped up every staple already saved.
    guard PantryStore.shared.loadAll().isEmpty else { return }
    let staples: [(String, Double, String)] = [
      ("Whole milk", 1, "carton"), ("Eggs", 12, "items"), ("Butter", 1, "block"),
      ("Chicken thighs", 6, "items"), ("Onions", 3, "items"), ("Garlic", 1, "head"),
      ("Basmati rice", 1, "bag"), ("Olive oil", 1, "bottle"), ("Canned tomatoes", 2, "cans"),
      ("Spinach", 1, "bag"), ("Parmesan", 1, "wedge"), ("Spaghetti", 1, "box"),
    ]
    model.addAll(staples.map { PantryItem.stocked(name: $0.0, quantity: $0.1, unit: $0.2) })
    #endif
  }
}

#Preview {
  RootView(model: PantryModel())
}
