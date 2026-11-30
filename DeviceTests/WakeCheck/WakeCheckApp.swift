import CryptoKit
import SwiftUI
import UIKit
// Only for `Sahha.debugLogging`, which is internal. Everything else here is public API,
// used the way a customer's app uses it.
@testable import Sahha

/// A minimal host app for the background checks in MANUAL_CHECKLIST.md: does iOS wake the
/// app for new health data, and does the SDK upload it before anyone opens the app?
///
/// It starts the SDK at every launch, foreground or background, and writes a timestamped
/// timeline of its own events and the SDK's debug log to `Documents/wake-check.log`.
/// `DeviceTests/wake-check.sh` installs it, signs it in, and reads the timeline back.
///
/// `DeviceTests/upgrade-check.sh` also builds these sources against older SDK releases,
/// to install this checkout's build over them. So this app uses only API that those
/// releases have too (back to 1.3.7), and what it needs done with nobody at the phone is
/// switched on by a launch's environment variables: see `WakeCheckSession`.
@main
struct WakeCheckApp: App {
    @UIApplicationDelegateAdaptor(WakeCheckAppDelegate.self) private var appDelegate

    var body: some Scene {
        WindowGroup {
            WakeCheckView()
        }
    }
}

final class WakeCheckAppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        let log = WakeLog.shared
        log.startCapturingStdout()
        let options = launchOptions?.keys.map(\.rawValue).sorted() ?? []
        // Whether the user or iOS launched the app shows in the timeline: a user launch is
        // followed within a second by "opened". `applicationState` can't tell them apart
        // here, because a SwiftUI app reports background until its scene connects.
        log.record("launch (pid \(getpid())\(options.isEmpty ? "" : ", options: \(options)"))")
        // Builds of different SDK versions are installed over one another for the upgrade
        // check. This line says which one each launch was.
        log.record("build: \(WakeCheckSession.buildName)")
        if WakeCheckSession.wipesStorage || WakeCheckSession.enablesSensors {
            log.record("launch switches: wipe \(WakeCheckSession.wipesStorage), auto-enable \(WakeCheckSession.enablesSensors)")
        }
        // Before the first Sahha call, so the SDK starts as it would after a fresh install.
        if WakeCheckSession.wipesStorage {
            WakeCheckWipe.run()
        }
        observeLifecycle()

        Sahha.debugLogging = true
        WakeCheckSession.start()
        return true
    }

    func application(
        _ application: UIApplication,
        handleEventsForBackgroundURLSession identifier: String,
        completionHandler: @escaping () -> Void
    ) {
        WakeLog.shared.record("background upload session events: \(identifier)")
        // UIKit's handler isn't marked Sendable; it may be called from any thread.
        let completion = UncheckedCompletion(run: completionHandler)
        Sahha.handleBackgroundSessionEvents(identifier: identifier) { completion.run() }
    }

    func applicationWillTerminate(_ application: UIApplication) {
        WakeLog.shared.record("will terminate")
        WakeLog.shared.flushBeforeExit()
    }

    private func observeLifecycle() {
        let events: [(Notification.Name, String)] = [
            (UIApplication.didBecomeActiveNotification, "opened"),
            (UIApplication.didEnterBackgroundNotification, "left the foreground"),
            (UIApplication.protectedDataWillBecomeUnavailableNotification, "phone locked"),
            (UIApplication.protectedDataDidBecomeAvailableNotification, "phone unlocked"),
        ]
        for (name, label) in events {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { _ in
                WakeLog.shared.record(label)
            }
        }
    }
}

/// The SDK set-up a host app runs at launch, plus a one-off sign-in.
///
/// A launch's environment variables carry what a script wants from it (devicectl passes
/// `DEVICECTL_CHILD_X` to the app as `X`):
/// - `SAHHA_ENVIRONMENT`, `SAHHA_APP_ID`, `SAHHA_APP_SECRET`: sign in, on an install's launch.
/// - `SAHHA_WAKECHECK_WIPE=1`: first put the app's storage in a fresh-install state
///   (`WakeCheckWipe`). The environment's name goes too, so the launch has to give it again.
/// - `SAHHA_WAKECHECK_AUTO_ENABLE=1`: once signed in, enable the sensors without the
///   button. No tap is needed when Health access to them is already allowed; otherwise
///   the Health sheet appears as it does for the button.
enum WakeCheckSession {
    static let externalId = "sahha-ios-wake-check"
    static let sensors: Set<SahhaSensor> = [.steps, .heart_rate]

    static let wipesStorage = ProcessInfo.processInfo.environment["SAHHA_WAKECHECK_WIPE"] == "1"
    static let enablesSensors = ProcessInfo.processInfo.environment["SAHHA_WAKECHECK_AUTO_ENABLE"] == "1"

    /// The SDK this build links, as the script that built it named it: "sdk checkout
    /// 3965a67 on development", or "sdk tag 1.4.0". The SDK's own version number can't
    /// tell builds apart: it only changes at a release.
    static var buildName: String {
        Bundle.main.object(forInfoDictionaryKey: "SahhaWakeCheckBuild") as? String ?? "not recorded"
    }

    private static let environmentKey = "wakecheck.environment"
    /// The environment and app (a hash of its ID) the current session was signed in with.
    private static let signedInWithKey = "wakecheck.signedInWith"

    static var refreshTaskIdentifier: String {
        Bundle.main.object(forInfoDictionaryKey: "SahhaWakeCheckRefreshTask") as? String
            ?? "ai.sahha.sdk.wakecheck.refresh"
    }

    static var environmentName: String {
        UserDefaults.standard.string(forKey: environmentKey) ?? "not set"
    }

    /// Runs at every launch. Credentials arrive only on the launch `wake-check.sh install`
    /// makes, as environment variables; the SDK keeps the session in the keychain after
    /// that, and the environment's name is kept in user defaults.
    static func start() {
        let launch = ProcessInfo.processInfo.environment
        let appId = launch["SAHHA_APP_ID"] ?? ""
        let appSecret = launch["SAHHA_APP_SECRET"] ?? ""
        WakeLog.shared.redact([appId, appSecret])

        if let name = launch["SAHHA_ENVIRONMENT"], !name.isEmpty {
            UserDefaults.standard.set(name, forKey: environmentKey)
        }
        guard let name = UserDefaults.standard.string(forKey: environmentKey) else {
            WakeLog.shared.record("no environment set: install with DeviceTests/wake-check.sh install")
            recordSession(sdkStarted: false)
            return
        }
        guard let environment = SahhaEnvironment(rawValue: name), environment != .production else {
            WakeLog.shared.record("refusing environment \"\(name)\": use development or sandbox")
            recordSession(sdkStarted: false)
            return
        }

        // Registered before launch finishes, as BGTaskScheduler requires.
        Sahha.enableBackgroundRefresh(identifier: refreshTaskIdentifier)

        guard !appId.isEmpty, !appSecret.isEmpty else {
            // Any launch but an install's: start the SDK with the session it has.
            configure(environment, name: name, signIn: nil)
            return
        }

        // An install's launch. A session signed in with other settings (another
        // environment or app), or with unknown ones, is signed out first, before the SDK
        // starts, so nothing is collected or sent with it. Signing out needs no configure.
        // (It did in 1.3.7. A build of that SDK doesn't get here from upgrade-check.sh: its
        // one launch with credentials wipes the session first.)
        let settings = "\(name)|\(fingerprint(of: appId))"
        let signIn = SignIn(appId: appId, appSecret: appSecret, settings: settings)
        guard Sahha.isAuthenticated,
              UserDefaults.standard.string(forKey: signedInWithKey) != settings else {
            configure(environment, name: name, signIn: signIn)
            return
        }
        WakeLog.shared.record("install settings differ from the current session's: signing out first")
        Sahha.deauthenticate { error, success in
            guard success, !Sahha.isAuthenticated else {
                WakeLog.shared.record("sign-out failed, so the SDK isn't started: \(error ?? "no error given")")
                recordSession(sdkStarted: false)
                return
            }
            signedOut()
            WakeLog.shared.record("signed out of the previous session")
            configure(environment, name: name, signIn: signIn)
        }
    }

    /// Forgets which settings the session was signed in with, after a sign-out.
    static func signedOut() {
        UserDefaults.standard.removeObject(forKey: signedInWithKey)
    }

    private struct SignIn {
        let appId: String
        let appSecret: String
        let settings: String
    }

    private static func configure(_ environment: SahhaEnvironment, name: String, signIn: SignIn?) {
        Sahha.configure(SahhaSettings(environment: environment)) {
            WakeLog.shared.record("configured for \(name), signed in: \(Sahha.isAuthenticated)")
            guard let signIn, !Sahha.isAuthenticated else {
                recordSession()
                return
            }
            Sahha.authenticate(appId: signIn.appId, appSecret: signIn.appSecret, externalId: externalId) { error, success in
                if success {
                    UserDefaults.standard.set(signIn.settings, forKey: signedInWithKey)
                }
                WakeLog.shared.record(success
                    ? "signed in as \(externalId)"
                    : "sign-in failed: \(error ?? "no error given")")
                recordSession()
            }
        }
    }

    /// The end of every launch's set-up: whether it left the app signed in, and what the
    /// SDK says of its sensors. `upgrade-check.sh` judges an upgrade by these lines: a
    /// launch with no credentials that is signed in, with its sensors still enabled, kept
    /// both from the build before it.
    private static func recordSession(sdkStarted: Bool = true) {
        let signedIn = Sahha.isAuthenticated
        WakeLog.shared.record("session: signed in \(signedIn)")
        guard sdkStarted else {
            WakeLog.shared.record("sensor status (launch): not read, the SDK isn't started")
            return
        }
        guard enablesSensors else {
            recordSensorStatus("launch")
            return
        }
        guard signedIn else {
            WakeLog.shared.record("auto-enable: skipped, not signed in")
            recordSensorStatus("launch")
            return
        }
        WakeLog.shared.record("auto-enable: enabling steps and heart rate")
        Sahha.enableSensors(sensors) { error, status in
            WakeLog.shared.record("auto-enable: enable sensors: \(status)\(error.map { ", error: \($0)" } ?? "")")
            recordSensorStatus("after auto-enable")
        }
    }

    private static func recordSensorStatus(_ when: String) {
        Sahha.getSensorStatus(sensors) { error, status in
            WakeLog.shared.record("sensor status (\(when)): \(status)\(error.map { ", error: \($0)" } ?? "")")
        }
    }

    /// Enough of the app ID to tell two apart, without keeping the ID itself.
    private static func fingerprint(of appId: String) -> String {
        SHA256.hash(data: Data(appId.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    }
}

private struct UncheckedCompletion: @unchecked Sendable {
    let run: () -> Void
}
