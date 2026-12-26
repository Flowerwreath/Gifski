import Foundation

/**
App-wide constants that need to be shared with extensions.

The values come from `Config.xcconfig` through the Info.plist of the app and the extension.
*/
enum Shared {
	static let appGroupIdentifier = infoValue("GifskiAppGroupIdentifier")
	static let urlScheme = infoValue("GifskiURLScheme")

	private static func infoValue(_ key: String) -> String {
		guard let value = Bundle.main.object(forInfoDictionaryKey: key) as? String else {
			fatalError("Missing “\(key)” in Info.plist.")
		}

		return value
	}
}
