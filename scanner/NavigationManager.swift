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

	func openApp() {
		// Open to Scans view
	}
	func openClassic() {
		DispatchQueue.main.async {
			#if !WIDGET
			AppState.shared.openScan = nil
			AppState.shared.pendingCategory = .office
			AppState.shared.viewState = .Page
			#endif
			self.requestedClassicScan = true
			self.scanRequestID += 1
		}
	}
}
