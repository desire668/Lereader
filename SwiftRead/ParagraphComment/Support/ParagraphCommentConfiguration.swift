import Foundation

struct ParagraphCommentSettingsStore {
    private let defaults: UserDefaults
    private let keyPrefix: String

    init(defaults: UserDefaults = .standard,
         keyPrefix: String = "swiftread.paragraphComments.enabled.") {
        self.defaults = defaults
        self.keyPrefix = keyPrefix
    }

    func isEnabled(bookID: UUID) -> Bool {
        defaults.object(forKey: key(for: bookID)) as? Bool ?? false
    }

    func setEnabled(_ enabled: Bool, bookID: UUID) {
        defaults.set(enabled, forKey: key(for: bookID))
    }

    func remove(bookID: UUID) {
        defaults.removeObject(forKey: key(for: bookID))
    }

    private func key(for bookID: UUID) -> String {
        keyPrefix + bookID.uuidString
    }
}
