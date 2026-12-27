//
//  NavigationManager.swift
//  云鑫全能扫描
//
//  Created by Slaven Radic on 2024-09-01.
//

import Foundation

class NavigationManager: ObservableObject {
	static let shared = NavigationManager()

	@Published var requestedLiveScan: Bool = false
	@Published var requestedClassicScan: Bool = false
	@Published var scanRequestID: Int = 0

	@MainActor
	@discardableResult
	func openApp() -> Bool {
		// Open to Scans view
		guard SettingsStore.shared.privacyAccepted else { return false }
		requestedClassicScan = false
		AppState.shared.openScan = nil
		AppState.shared.viewState = .Home
		return true
	}
	@MainActor
	@discardableResult
	func openClassic() -> Bool {
		guard SettingsStore.shared.privacyAccepted else { return false }
		#if !WIDGET
		AppState.shared.openScan = nil
		AppState.shared.pendingCategory = .office
		AppState.shared.viewState = .Page
		#endif
		requestedClassicScan = true
		scanRequestID += 1
		return true
	}
}
