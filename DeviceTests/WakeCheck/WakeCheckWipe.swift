import Foundation
import Security

/// Puts the app's storage in the state of a fresh install, for a launch made with
/// `SAHHA_WAKECHECK_WIPE=1`.
///
/// `upgrade-check.sh` installs a build of an older SDK over the Wake Check on the phone,
/// and that SDK must start from nothing, not from a container a newer SDK last wrote.
/// Deleting the app would do it, but would also drop its Health permission, which only a
/// tap on the Health sheet gives back.
///
/// It runs before the first Sahha call and uses none itself, so it does the same thing
/// whichever SDK the build links, and the SDK never sees the state it removes. This file
/// must not import Sahha.
///
/// What the SDK keeps, in 1.3.7, 1.4.0 and this checkout: values in `UserDefaults.standard`
/// (device ID, enabled sensors, HealthKit anchors, IDs already sent), its tokens in the
/// keychain, and its upload queues under `Library/Application Support/sahha`. The wipe
/// doesn't rely on that list; it removes everything in those places.
///
/// It can't reach what iOS holds for the app: its Health permission, HealthKit's
/// background-delivery registrations, background refresh requests already scheduled, and
/// uploads an earlier build already handed to a background URLSession.
enum WakeCheckWipe {
    /// The timeline, which has to outlive the wipe to show it.
    private static let keptDocuments: Set<String> = ["wake-check.log", "wake-check.previous.log"]

    static func run() {
        let log = WakeLog.shared
        log.record("wipe: starting")

        if let domain = Bundle.main.bundleIdentifier {
            let defaults = UserDefaults.standard
            let count = defaults.persistentDomain(forName: domain)?.count ?? 0
            defaults.removePersistentDomain(forName: domain)
            defaults.synchronize()
            log.record("wipe: user defaults: removed \(count) keys")
        }

        // Every item the app can see, in every class. A delete with only the class in its
        // query matches them all.
        let classes: [(CFString, String)] = [
            (kSecClassGenericPassword, "generic password"),
            (kSecClassInternetPassword, "internet password"),
            (kSecClassCertificate, "certificate"),
            (kSecClassKey, "key"),
            (kSecClassIdentity, "identity"),
        ]
        let keychain = classes.map { secClass, label -> String in
            let count = keychainItemCount(secClass)
            let status = SecItemDelete([kSecClass as String: secClass] as CFDictionary)
            let failed = status != errSecSuccess && status != errSecItemNotFound
            return "\(label) \(count)" + (failed ? " (delete failed, status \(status))" : "")
        }
        log.record("wipe: keychain: removed \(keychain.joined(separator: ", "))")

        let files = FileManager.default
        let library = files.urls(for: .libraryDirectory, in: .userDomainMask)[0]
        let folders: [(URL, String, Set<String>)] = [
            (library.appendingPathComponent("Application Support", isDirectory: true), "Library/Application Support", []),
            (library.appendingPathComponent("Caches", isDirectory: true), "Library/Caches", []),
            (files.temporaryDirectory, "tmp", []),
            (files.urls(for: .documentDirectory, in: .userDomainMask)[0], "Documents", keptDocuments),
        ]
        for (folder, label, kept) in folders {
            let entries = (try? files.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
            var removed = 0, failed = 0, fileCount = 0
            for entry in entries where !kept.contains(entry.lastPathComponent) {
                let count = self.fileCount(at: entry)
                do {
                    try files.removeItem(at: entry)
                    removed += 1
                    fileCount += count
                } catch {
                    failed += 1
                }
            }
            log.record("wipe: \(label): removed \(removed) entries (\(fileCount) files)"
                + (failed > 0 ? ", \(failed) could not be removed" : "")
                + (kept.isEmpty ? "" : ", kept \(kept.sorted().joined(separator: " and "))"))
        }
        log.record("wipe: done")
    }

    private static func keychainItemCount(_ secClass: CFString) -> Int {
        let query: [String: Any] = [
            kSecClass as String: secClass,
            kSecMatchLimit as String: kSecMatchLimitAll,
            kSecReturnAttributes as String: true,
        ]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess else { return 0 }
        return (result as? [Any])?.count ?? 0
    }

    /// The regular files at or under `url`.
    private static func fileCount(at url: URL) -> Int {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else { return 0 }
        guard isDirectory.boolValue else { return 1 }
        let contents = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.isRegularFileKey])
        var count = 0
        while let item = contents?.nextObject() as? URL {
            if (try? item.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true { count += 1 }
        }
        return count
    }
}
