//
//  ContentView.swift
//  云鑫全能扫描
//

import SwiftUI
import CoreData
import UIKit

struct ContentView: View {
	@Environment(\.managedObjectContext) private var viewContext
	@Environment(\.scenePhase) private var scenePhase
	@StateObject var loading = AppState.shared
	@ObservedObject private var settings = SettingsStore.shared
	@ObservedObject private var navigationManager = NavigationManager.shared
	
	var body: some View {
		NavigationView {
			ZStack(alignment: .center) {
				if settings.faceIDLockApp && !loading.libraryUnlocked {
					lockedGate
				} else {
					switch loading.viewState {
					case .Home, .About:
						if let scan = loading.openScan {
							ScanDetailView(scan: scan)
						} else {
							HomeView()
								.transition(.opacity)
						}
					case .Page:
						PageScan()
							.transition(.opacity)
					}
				}
			}
			.navigationTitle(loading.openScan == nil ? L10n.t("扫描件", "Scans") : "")
			.navigationBarTitleDisplayMode(.inline)
			.background(ScanTheme.canvas, ignoresSafeAreaEdges: [.all])
		}
		.accentColor(ScanTheme.ink)
		.modifier(ScanErrorAlert())
		.onChange(of: navigationManager.scanRequestID) { _ in
			loading.openScan = nil
			loading.pendingCategory = .office
			loading.viewState = .Page
		}
		.onChange(of: scenePhase) { phase in
			if phase == .active {
				promptUnlockIfNeeded()
			}
		}
		.onAppear {
			ScannerShortcuts.updateAppShortcutParameters()
			if navigationManager.requestedClassicScan {
				loading.openScan = nil
				loading.pendingCategory = .office
				loading.viewState = .Page
			}
			promptUnlockIfNeeded()
		}
	}
	
	func promptUnlockIfNeeded() {
		guard settings.faceIDLockApp, !loading.libraryUnlocked else { return }
		ScanAuth.unlock(reason: L10n.t("解锁云鑫全能扫描", "Unlock Yunxin Scanner")) { ok in
			guard UIApplication.shared.applicationState == .active else { return }
			loading.libraryUnlocked = ok
		}
	}
	
	var lockedGate: some View {
		VStack(spacing: 16) {
			Image(systemName: "lock.fill")
				.font(.system(size: 36))
				.foregroundColor(ScanTheme.gold)
			Text(L10n.t("资料库已锁定", "Library locked"))
				.font(.system(size: 22, weight: .semibold, design: .rounded))
				.foregroundColor(ScanTheme.ink)
			Button {
				ScanAuth.unlock(reason: L10n.t("解锁云鑫全能扫描", "Unlock Yunxin Scanner")) { ok in
					loading.libraryUnlocked = ok
				}
			} label: {
				Text(ScanAuth.unlockButtonTitle)
					.font(.system(size: 16, weight: .semibold))
					.foregroundColor(ScanTheme.onCta)
					.frame(minHeight: 48)
					.padding(.horizontal, 24)
					.background(ScanTheme.cta, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
			}
			.buttonStyle(SettingsPressStyle())
		}
	}
}
