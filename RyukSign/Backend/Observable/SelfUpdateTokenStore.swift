import Foundation
import Security

enum SelfUpdateTokenStore {
	private static func query(server: URL) -> [String: Any] {
		[
			kSecClass as String: kSecClassGenericPassword,
			kSecAttrService as String: "RyukSign.selfUpdate",
			kSecAttrAccount as String: server.absoluteString,
			kSecAttrSynchronizable as String: false
		]
	}

	static func read(server: URL) -> String? {
		var query = query(server: server)
		query[kSecReturnData as String] = true
		query[kSecMatchLimit as String] = kSecMatchLimitOne
		var item: CFTypeRef?
		guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
			let data = item as? Data else { return nil }
		return String(data: data, encoding: .utf8)
	}

	static func write(_ value: String, server: URL) throws {
		let query = query(server: server)
		if value.isEmpty {
			let status = SecItemDelete(query as CFDictionary)
			guard status == errSecSuccess || status == errSecItemNotFound else { throw error(status) }
			return
		}
		let attributes: [String: Any] = [
			kSecValueData as String: Data(value.utf8),
			kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
		]
		var status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
		if status == errSecItemNotFound {
			status = SecItemAdd(query.merging(attributes) { _, value in value } as CFDictionary, nil)
		}
		guard status == errSecSuccess else { throw error(status) }
	}

	private static func error(_ status: OSStatus) -> NSError {
		NSError(domain: NSOSStatusErrorDomain, code: Int(status), userInfo: [
			NSLocalizedDescriptionKey: String.localized("Couldn't save the updater token in Keychain.")
		])
	}
}
