import Foundation

/// Unit tests use an in-memory store without creating a macOS preferences domain.
@MainActor
protocol PreferenceStore: AnyObject {
    func object(forKey key: String) -> Any?
    func integer(forKey key: String) -> Int
    func string(forKey key: String) -> String?
    func data(forKey key: String) -> Data?
    func set(_ value: Any?, forKey key: String)
}

extension UserDefaults: PreferenceStore {}
