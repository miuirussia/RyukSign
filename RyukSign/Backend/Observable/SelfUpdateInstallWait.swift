import Foundation

enum SelfUpdateInstallWait {
	/// Progress ending alone can also mean iOS rejected the IPA. Confirm the installed app changed.
	@MainActor
	static func wait(pollInterval: UInt64 = 250_000_000, maxPolls: Int = 2400, startTimeoutPolls: Int = 160,
		progress: () -> Double?, isInstalled: () -> Bool, onProgress: (Double) -> Void) async throws -> Bool {
		var started = false
		for tick in 0..<maxPolls {
			try Task.checkCancellation()
			let raw = progress() ?? 0
			if raw > 0 { started = true }
			onProgress(started ? min(1, max(0, (raw - 0.6) / 0.3)) : 0)
			let installed = isInstalled()
			try Task.checkCancellation()
			if installed {
				onProgress(1)
				return true
			}
			if started && raw == 0 || !started && tick > startTimeoutPolls { return false }
			try await Task.sleep(nanoseconds: pollInterval)
		}
		return false
	}
}
