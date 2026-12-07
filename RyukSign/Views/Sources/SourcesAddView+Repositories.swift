//
//  SourcesAddView+Repositories.swift
//  RyukSign
//

import SwiftUI
import NimbleViews
import AltSourceKit
import OSLog
import UIKit.UIImpactFeedbackGenerator

extension SourcesAddView {
	// MARK: - Fetch Ryuk Repos List
	func _fetchRyukReposList() async {
		await MainActor.run {
			ryukReposFetchError = nil
		}

		do {
			let (data, response) = try await URLSession.shared.data(from: RyukSignAPI.reposListURL)

			guard let httpResponse = response as? HTTPURLResponse,
				httpResponse.statusCode == 200 else {
				await MainActor.run {
					ryukReposFetchError = .localized("Failed to fetch repository list. Server returned an error.")
					Logger.misc.error("Failed to fetch Ryuk repos: Invalid response")
				}
				return
			}

			let raw = try JSONSerialization.jsonObject(with: data, options: [])

			guard let strings = raw as? [String] else {
				await MainActor.run {
					ryukReposFetchError = .localized("Unexpected JSON format in repos.json")
				}
				return
			}

			let urls = strings.compactMap { URL(string: $0) }

			await MainActor.run {
				ryukRepos = urls
				ryukReposCount = urls.count
				ryukReposFetchError = nil
				Logger.misc.info("Successfully fetched \(urls.count) Ryuk repos")
			}

		} catch {
			await MainActor.run {
				if (error as NSError).code == NSURLErrorNotConnectedToInternet ||
					(error as NSError).code == NSURLErrorTimedOut ||
					(error as NSError).code == NSURLErrorNetworkConnectionLost {
					ryukReposFetchError = .localized("No internet connection. Please check your network and try again.")
				} else {
					ryukReposFetchError = .localized("Failed to load repositories: %@", arguments: error.localizedDescription)
				}
				ryukReposCount = 0
				Logger.misc.error("Failed to fetch Ryuk repos: \(error.localizedDescription)")
			}
		}
	}

	// MARK: - Ryuk Repos Handler
	func _addRyukRepos() {
		guard _isUserAgentValid else {
			_isAddingRyukRepos = false
			return
		}
		guard !ryukRepos.isEmpty else {
			_isAddingRyukRepos = false
			Toast.error(.localized("No Ryuk repositories available"), duration: .sticky)
			return
		}

		let userAgent = _userAgent
		Task {
			let fetched = await FR.fetchRepositories(from: ryukRepos, userAgent: .init(value: userAgent))
			let dict = Dictionary(fetched, uniquingKeysWith: { first, _ in first })

			await MainActor.run {
				if dict.isEmpty {
					_isAddingRyukRepos = false
					Toast.error(.localized("Failed to fetch repository data. Please check your connection and try again."), duration: .sticky)
				} else {
					Storage.shared.addSources(repos: dict, userAgent: .init(value: userAgent)) { error in
						if let error {
							_isAddingRyukRepos = false
							Toast.error(error.localizedDescription, duration: .sticky)
							return
						}
						Toast.success(.localized("Successfully added %lld Ryuk repositories", arguments: dict.count))
						_isAddingRyukRepos = false
						_refreshFilteredRecommendedSourcesData()
						dismiss()
					}
				}
			}
		}
	}

	func _addFeaturedSource(_ url: URL) {
		guard _isUserAgentValid, !_isSavingSource else { return }
		_isSavingSource = true
		let userAgent = _userAgent
		Task {
			let fetched = await FR.fetchRepositories(from: [url], userAgent: .init(value: userAgent))
			await MainActor.run {
				_isSavingSource = false
				guard let repository = fetched.first?.data else {
					Toast.error(.localized("Failed to fetch repository data. Please check your connection and try again."), duration: .sticky)
					return
				}
				Storage.shared.addSource(url, repository: repository, userAgent: .init(value: userAgent)) { error in
					_refreshFilteredRecommendedSourcesData()
					if let error {
						Toast.error(error.localizedDescription, duration: .sticky)
					} else {
						Toast.success(.localized("Successfully added %@", arguments: repository.name ?? .localized("Repository")))
					}
				}
			}
		}
	}

	func _fetchRecommendedRepositories() async {
		let userAgent = _userAgent
		let fetched = _isUserAgentValid ? await FR.fetchRepositories(from: recommendedSources, userAgent: .init(value: userAgent)) : []
		await MainActor.run {
			guard !Task.isCancelled, userAgent == _userAgent else { return }
			recommendedSourcesData = fetched
			_refreshFilteredRecommendedSourcesData()
		}
	}

	func _fetchImportedRepositories(
		_ code: String?,
		competion: @escaping (Bool, Int) -> Void
	) {
		guard let code, _isUserAgentValid else {
			competion(false, 0)
			return
		}

		let handler = ASDeobfuscator(with: code)
		let repoUrls = handler.decode().compactMap { URL(string: $0) }
		guard !repoUrls.isEmpty else {
			competion(false, 0)
			return
		}

		let userAgent = _userAgent
		Task {
			let fetched = await FR.fetchRepositories(from: repoUrls, userAgent: .init(value: userAgent))

			let dict = Dictionary(fetched, uniquingKeysWith: { first, _ in first })

			await MainActor.run {
				if dict.isEmpty {
					competion(false, 0)
				} else {
					Storage.shared.addSources(repos: dict, userAgent: .init(value: userAgent)) { error in
						competion(error == nil, error == nil ? dict.count : 0)
					}
				}
			}
		}
	}

}
