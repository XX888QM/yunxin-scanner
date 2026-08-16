//
//  scannerApp.swift
//  云鑫全能扫描
//
//  Created by Slaven Radic on 2024-09-01.
//

import SwiftUI
import CoreSpotlight

@main
struct scannerApp: App {
	@Environment(\.scenePhase) var scenePhase
	let persistenceController = PersistenceController.shared
	
	init() {
		AppState.shared.viewState = .Home
	}
	
	var body: some Scene {
		WindowGroup {
			ContentView()
				.environment(\.managedObjectContext, persistenceController.container.viewContext)
				.onContinueUserActivity(CSSearchableItemActionType, perform: handleSpotlight)
				.onOpenURL { url in
					guard url.scheme == AppBrand.urlScheme else { return }
					if url.host == "scan" {
						AppState.shared.openScan = nil
						AppState.shared.pendingCategory = .office
						NavigationManager.shared.openClassic()
					}
				}
		}
		.onChange(of: scenePhase) { newPhase in
			// iOS 在 .inactive 就截取 App 切换器快照，所以离开前台时要上锁。
			// 但系统面容/密码框也会把 App 打成 inactive，那段时间不能上锁，否则会循环弹验证。
			guard newPhase != .active,
				  SettingsStore.shared.faceIDLockApp,
				  !ScanAuth.shouldIgnoreSceneLock else { return }
			SharePresenter.dismissModals()
			AppState.shared.libraryUnlocked = false
			ScanAuth.markLocked()
		}
	}
	
	func handleSpotlight(_ userActivity: NSUserActivity) {
		guard let id = userActivity.userInfo?[CSSearchableItemActivityIdentifier] as? String,
			  let uri = URL(string: id) else { return }
		let scan = persistenceController.scanFromUri(uri)
			?? persistenceController.recognizedItemFromUri(uri)?.parent?.parent
		guard let scan else { return }
		AppState.shared.viewState = .Home
		AppState.shared.openScan = scan
	}
	
	func saveAppState() {
	}
}

