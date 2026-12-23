import Foundation

enum DirectAddresses {
    static func load(for peer: String) -> [String] {
        let saved = UserDefaults.standard.stringArray(forKey: "direct.\(peer)") ?? []
        return saved.compactMap { directEndpoint(address: $0) }
    }

    static func save(_ addresses: [String], for peer: String) {
        let key = "direct.\(peer)"
        if addresses.isEmpty {
            UserDefaults.standard.removeObject(forKey: key)
        } else {
            UserDefaults.standard.set(addresses, forKey: key)
        }
    }
}
