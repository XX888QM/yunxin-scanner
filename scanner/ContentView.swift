//
//  ContentView.swift
//  云鑫全能扫描
//

import SwiftUI
import Combine
import CoreData
import UIKit

struct ContentView: View {
	let storeFailed: Bool
	@StateObject var loading = AppState.shared
	@ObservedObject private var settings = SettingsStore.shared
	@ObservedObject private var navigationManager = NavigationManager.shared
	@ObservedObject private var cameraScanner = CameraScanViewModel.shared
	@StateObject private var editorPresentation = ScanEditorPresentation()

	init(storeFailed: Bool) {
		self.storeFailed = storeFailed
	}

	enum Root: Equatable {
		case storeError, consent, locked, library
	}

	static func root(storeFailed: Bool, privacyAccepted: Bool, appLock: Bool, libraryUnlocked: Bool) -> Root {
		if storeFailed { return .storeError }
		if !privacyAccepted { return .consent }
		if appLock && !libraryUnlocked { return .locked }
		return .library
	}

	private var currentRoot: Root {
		Self.root(storeFailed: storeFailed, privacyAccepted: settings.privacyAccepted,
			appLock: settings.faceIDLockApp, libraryUnlocked: loading.libraryUnlocked)
	}

	private var libraryAvailable: Bool { currentRoot == .library }

	private var editorSheet: Binding<ScanEditorPresentation.Item?> {
		let presentationID = editorPresentation.item?.id
		return Binding(
			get: { libraryAvailable ? editorPresentation.item : nil },
			set: { newItem in
				// Keep the draft when UIKit dismisses the sheet as the library locks.
				if newItem == nil, let presentationID, editorPresentation.isForegroundActive, libraryAvailable {
					editorPresentation.discard(id: presentationID)
				}
			}
		)
	}
	
	var body: some View {
		Group {
			switch currentRoot {
			case .storeError:
				StoreLoadErrorView()
			case .consent:
				PrivacyConsentView()
			case .locked:
				LockedGateView(onUnlock: { requestUnlock(automatic: false) })
			case .library:
				libraryScene.environmentObject(editorPresentation)
			}
		}
		.modifier(ScanErrorAlert())
		.sheet(item: editorSheet) { item in
			ScanEditorSheet(item: item, presentation: editorPresentation)
		}
		.environment(\.locale, settings.locale)
		.onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)
			.merge(with: NotificationCenter.default.publisher(for: UIScene.willDeactivateNotification))) { notification in
			applicationDidChange(.inactive, notification: notification)
		}
		.onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)
			.merge(with: NotificationCenter.default.publisher(for: UIScene.didActivateNotification))) { notification in
			applicationDidChange(.active, notification: notification)
		}
		.onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)
			.merge(with: NotificationCenter.default.publisher(for: UIScene.didEnterBackgroundNotification))) { notification in
			applicationDidChange(.background, notification: notification)
		}
		.onAppear {
			if editorPresentation.applicationPhase == nil {
				let hasActiveScene = UIApplication.shared.connectedScenes.contains {
					$0.session.role == .windowApplication && $0.activationState == .foregroundActive
				}
				if hasActiveScene || UIApplication.shared.applicationState == .active {
					applicationDidChange(.active)
				}
			}
		}
	}

	private func applicationDidChange(_ phase: ScenePhase, notification: Notification? = nil) {
		if let scene = notification?.object as? UIScene, scene.session.role != .windowApplication { return }
		guard editorPresentation.applicationDidChange(phase) else { return }
		if phase == .active {
			Task { await ScanSyncStatus.shared.refreshAccountStatus() }
			requestUnlock(automatic: true)
		} else if phase == .background {
			CameraScanViewModel.shared.willDismissModals(pausingImport: true)
			if !CameraScanViewModel.shared.keepsCameraOpen { SharePresenter.dismissModals() }
			loading.lockLibrary()
			ScanAuth.markLocked()
		} else if settings.faceIDLockApp && !ScanAuth.shouldIgnoreSceneLock {
			// The app switcher can take its snapshot while the application is inactive.
			CameraScanViewModel.shared.willDismissModals(pausingImport: false)
			SharePresenter.dismissModals()
			loading.lockLibrary()
			ScanAuth.markLocked()
		}
	}
	
	var libraryScene: some View {
		NavigationView {
			ZStack(alignment: .center) {
				switch loading.viewState {
				case .Home, .About:
					if let scan = loading.openScan {
						ScanDetailView(scan: scan)
							.id(scan.objectID)
					} else {
						HomeView()
							.transition(.opacity)
					}
				case .Page:
					PageScan()
						.transition(.opacity)
				}
			}
			.navigationTitle(loading.openScan == nil ? L10n.t("扫描件", "Scans") : "")
			.navigationBarTitleDisplayMode(.inline)
			.background(ScanTheme.canvas, ignoresSafeAreaEdges: [.all])
		}
		.navigationViewStyle(.stack)
		.accentColor(ScanTheme.ink)
		.alert(L10n.t("保存已停止", "Saving stopped"), isPresented: Binding(
			get: { editorPresentation.isForegroundActive && loading.interruptedSaveMessage != nil },
			set: { if !$0 { loading.interruptedSaveMessage = nil } }
		)) {
			Button(L10n.t("知道了", "OK"), role: .cancel) {}
		} message: {
			Text(loading.interruptedSaveMessage ?? "")
		}
		.overlay {
			if let progress = cameraScanner.taskProgress {
				VStack(spacing: 12) {
					if progress.total > 0 {
						ProgressView(value: Double(progress.handled), total: Double(progress.total))
					} else { ProgressView() }
					Text(progress.label).font(.system(size: 15, weight: .semibold))
					Text(L10n.t("第 \(min(progress.handled + 1, progress.total))/\(progress.total) 页 · 已保留 \(progress.saved) 页", "Page \(min(progress.handled + 1, progress.total)) of \(progress.total) · \(progress.saved) saved"))
						.font(.system(size: 13)).foregroundColor(ScanTheme.muted)
					Button(L10n.t("取消并保留已保存页面", "Cancel and keep saved pages"), role: .cancel) { cameraScanner.cancelImportTask() }
						.font(.system(size: 14, weight: .semibold))
				}
				.padding(24)
				.frame(maxWidth: 320)
				.background(ScanTheme.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
				.overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(ScanTheme.line, lineWidth: 1))
				.shadow(color: .black.opacity(0.12), radius: 18, y: 8)
			}
		}
		.onChange(of: navigationManager.scanRequestID) { _ in
			loading.openScan = nil
			loading.pendingCategory = .office
			loading.viewState = .Page
		}
		.onAppear {
			ScannerShortcuts.updateAppShortcutParameters()
			if navigationManager.requestedClassicScan {
				loading.openScan = nil
				loading.pendingCategory = .office
				loading.viewState = .Page
			}
		}
	}
	
	func requestUnlock(automatic: Bool) {
		guard editorPresentation.isForegroundActive, settings.privacyAccepted,
			  settings.faceIDLockApp, !loading.libraryUnlocked else { return }
		guard automatic || ScanAuth.isAvailable else {
			loading.presentError(.biometryUnavailable)
			return
		}
		let accessSession = ScanAccessSession.shared
		Task {
			try? await accessSession.authorizeLibrary(
				reason: L10n.t("解锁云鑫全能扫描", "Unlock Yunxin Scanner"),
				automatic: automatic
			)
		}
	}
	
}

@MainActor
final class ScanEditorPresentation: ObservableObject {
	struct Item: Identifiable {
		enum Target {
			case ocr(ScanCapture, ScanOCRPageDraft)
			case receipt(ScanReceiptEditorDraft, () -> Void)
		}

		let id = UUID()
		let scan: Scan
		let openingGrant: ScanAccessGrant
		let target: Target
	}

	// The library lock can replace the navigation view. An interrupted editor lives above it.
	@Published private(set) var item: Item?
	@Published private(set) var applicationPhase: ScenePhase?
	var isForegroundActive: Bool { applicationPhase == .active }
	private let access: ScanAccessSession

	init() { access = .shared }
	init(access: ScanAccessSession) { self.access = access }

	@discardableResult
	func applicationDidChange(_ phase: ScenePhase) -> Bool {
		// UIKit can report the same transition for both the window scene and the application.
		guard phase != applicationPhase else { return false }
		access.sceneDidChange(phase)
		applicationPhase = phase
		if phase == .background { discard() }
		return true
	}

	func openOCR(_ page: ScanCapture, of scan: Scan, grant: ScanAccessGrant) {
		guard isForegroundActive, item == nil, (try? access.validate(grant, scans: [scan])) != nil,
			  let draft = ScanOCRPageDraft(page: page, scan: scan) else { return }
		item = Item(scan: scan, openingGrant: grant, target: .ocr(page, draft))
	}

	func openReceipt(_ scan: Scan, grant: ScanAccessGrant, onConfirm: @escaping () -> Void = {}) {
		guard isForegroundActive, item == nil, (try? access.validate(grant, scans: [scan])) != nil,
			  let draft = ScanReceiptEditorDraft(scan: scan) else { return }
		item = Item(scan: scan, openingGrant: grant, target: .receipt(draft, onConfirm))
	}

	func canDisplay(_ item: Item, grant: ScanAccessGrant) -> Bool {
		isForegroundActive && self.item?.id == item.id && (try? access.validate(grant, scans: [item.scan])) != nil
	}

	func renewGrant(for item: Item) async throws -> ScanAccessGrant {
		guard isForegroundActive, self.item?.id == item.id else { throw ScanAccessError.denied }
		let renewed = try await access.authorize(scans: [item.scan], reason: L10n.t("继续编辑扫描件", "Continue editing the scan"))
		try Task.checkCancellation()
		guard self.item?.id == item.id else { throw ScanAccessError.denied }
		try access.validate(renewed, scans: [item.scan])
		return renewed
	}

	func discard(id: UUID? = nil) {
		guard id == nil || item?.id == id else { return }
		item = nil
	}
}

@MainActor
private struct ScanEditorSheet: View {
	@ObservedObject private var access = ScanAccessSession.shared
	let item: ScanEditorPresentation.Item
	@ObservedObject var presentation: ScanEditorPresentation
	@State private var grant: ScanAccessGrant
	@State private var isAuthorizing = false
	@State private var authorizationFailed = false
	@State private var isStale = false

	init(item: ScanEditorPresentation.Item, presentation: ScanEditorPresentation) {
		self.item = item
		self.presentation = presentation
		_grant = State(initialValue: item.openingGrant)
	}

	private var hasAccess: Bool {
		presentation.canDisplay(item, grant: grant)
	}

	private func close() { presentation.discard(id: item.id) }

	var body: some View {
		Group {
			if hasAccess && !isStale {
				switch item.target {
				case let .ocr(page, draft):
					OCRPageEditorSheet(page: page, scan: item.scan, draft: draft, grant: grant, presentation: presentation, onClose: close)
				case let .receipt(draft, onConfirm):
					ScanReceiptEditorView(scan: item.scan, draft: draft, grant: grant, presentation: presentation, onConfirm: onConfirm, onClose: close)
				}
			} else {
				VStack(spacing: 14) {
					if isStale {
						Text(L10n.t("收据或原图已变化，请重新打开。", "The receipt or original image changed. Reopen it to edit."))
					} else if authorizationFailed {
						Text(L10n.t("验证未完成，请重试。", "Authentication did not complete. Try again."))
						Button(L10n.t("重试验证", "Retry authentication")) { Task { await authorize() } }
					} else {
						ProgressView()
						Text(L10n.t("正在验证…", "Authenticating…"))
					}
					Button(L10n.t("关闭", "Close"), action: close)
				}
				.multilineTextAlignment(.center)
				.padding(20)
				.frame(maxWidth: .infinity, maxHeight: .infinity)
				.background(ScanTheme.canvas.ignoresSafeArea())
				.accessibilityIdentifier("scan.editor.unavailable")
			}
		}
		.task { await authorize() }
		.onChange(of: presentation.isForegroundActive) { isActive in
			if isActive { Task { await authorize() } }
		}
		.onChange(of: access.generation) { _ in Task { await authorize() } }
	}

	private func authorize() async {
		guard presentation.isForegroundActive,
			  !isAuthorizing, !isStale, !hasAccess else { return }
		isAuthorizing = true
		authorizationFailed = false
		let requestGeneration = access.generation
		defer {
			isAuthorizing = false
			if requestGeneration != access.generation && presentation.isForegroundActive && presentation.item?.id == item.id {
				Task { await authorize() }
			}
		}
		do {
			let renewed = try await presentation.renewGrant(for: item)
			switch item.target {
			case let .ocr(page, draft):
				guard draft.matches(page, of: item.scan) else { close(); return }
			case let .receipt(draft, _):
				guard draft.matchesOriginalReceipt(item.scan) || draft.rebase(onto: item.scan) else { isStale = true; return }
			}
			grant = renewed
		} catch {
			authorizationFailed = true
		}
	}
}

struct StoreLoadErrorView: View {
	@State private var copied = false
	
	var body: some View {
		VStack(spacing: 16) {
			Image(systemName: "externaldrive.badge.exclamationmark")
				.font(.system(size: 40, weight: .medium))
				.foregroundColor(ScanTheme.gold)
			Text(L10n.t("资料库打不开", "Library unavailable"))
				.font(.system(size: 24, weight: .semibold, design: .rounded))
				.foregroundColor(ScanTheme.ink)
			Text(L10n.t(
				"扫描件还在这台设备上，但这次没能读取。请先完全退出 App 再打开。如果还是不行，请联系 \(AppBrand.supportEmail)。不要继续扫描，新文件会在退出后丢失。",
				"Your scans are still on this device, but they couldn’t be opened. Force-quit the app and try again. If it keeps failing, contact \(AppBrand.supportEmail). Don’t scan new pages — they would be lost."
			))
			.font(.system(size: 16))
			.foregroundColor(ScanTheme.muted)
			.multilineTextAlignment(.center)
			.lineSpacing(4)
			Button {
				UIPasteboard.general.string = AppBrand.supportEmail
				copied = true
			} label: {
				Text(copied ? L10n.t("已复制邮箱", "Email copied") : L10n.t("复制邮箱", "Copy Email"))
					.font(.system(size: 16, weight: .semibold))
					.foregroundColor(ScanTheme.onCta)
					.frame(maxWidth: .infinity)
					.frame(minHeight: 48)
					.background(ScanTheme.cta, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
			}
			.buttonStyle(SettingsPressStyle())
		}
		.padding(28)
		.frame(maxWidth: 480)
		.frame(maxWidth: .infinity, maxHeight: .infinity)
		.background(ScanTheme.canvas.ignoresSafeArea())
	}
}

struct LockedGateView: View {
	var onUnlock: () -> Void
	@State private var breathing = false
	
	var body: some View {
		ZStack {
			ScanTheme.canvas.ignoresSafeArea()
			
			VStack(spacing: 0) {
				Spacer()
				
				ZStack {
					Circle()
						.fill(ScanTheme.gold.opacity(0.10))
						.frame(width: 168, height: 168)
						.scaleEffect(breathing ? 1.06 : 0.94)
					Circle()
						.fill(ScanTheme.gold.opacity(0.08))
						.frame(width: 128, height: 128)
					SettingsMark(size: 96)
						.shadow(color: ScanTheme.ink.opacity(0.12), radius: 16, x: 0, y: 8)
				}
				.accessibilityHidden(true)
				.padding(.bottom, 32)
				
				Text(L10n.t("资料库已锁定", "Library locked"))
					.font(.system(size: 26, weight: .semibold, design: .rounded))
					.foregroundColor(ScanTheme.ink)
					.padding(.bottom, 10)
				
				Text(L10n.t(
					"你的扫描件已受保护，验证身份后即可查看。",
					"Your scans are protected. Verify your identity to continue."
				))
				.font(.system(size: 16))
				.foregroundColor(ScanTheme.muted)
				.multilineTextAlignment(.center)
				.lineSpacing(4)
				.padding(.horizontal, 44)
				
				Spacer()
				
				Button(action: onUnlock) {
					HStack(spacing: 10) {
						Image(systemName: ScanAuth.unlockSystemImage)
							.font(.system(size: 18, weight: .medium))
						Text(ScanAuth.unlockButtonTitle)
							.font(.system(size: 17, weight: .semibold))
					}
					.foregroundColor(ScanTheme.onCta)
					.frame(maxWidth: .infinity)
					.frame(height: 54)
					.background(ScanTheme.cta, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
				}
				.buttonStyle(SettingsPressStyle())
				.padding(.horizontal, 28)
				
				Text(AppBrand.displayName)
					.font(.system(size: 13, weight: .medium))
					.foregroundColor(ScanTheme.muted.opacity(0.7))
					.padding(.top, 20)
					.padding(.bottom, 24)
			}
			.frame(maxWidth: 480)
		}
		.onAppear {
			withAnimation(.easeInOut(duration: 2.4).repeatForever(autoreverses: true)) {
				breathing = true
			}
		}
	}
}

struct PrivacyConsentView: View {
	@ObservedObject private var settings = SettingsStore.shared
	@State private var showDeclined = false
	@State private var reading: LegalDocumentView.Kind?

	#if DEBUG && targetEnvironment(simulator) && !WIDGET
	private var isolationDiagnostics: String {
		guard case .test = ScannerUITestLaunch.configuration else { return "" }
		return PersistenceController.shared.uiTestIsolationDiagnostics ?? ""
	}
	#endif
	
	var body: some View {
		NavigationView {
			VStack(spacing: 0) {
				ScrollView {
					VStack(spacing: 18) {
						SettingsMark(size: 76)
							.padding(.top, 24)
						
						Text(L10n.t("欢迎使用云鑫全能扫描", "Welcome to Yunxin Scanner"))
							.font(.system(size: 24, weight: .semibold, design: .rounded))
							.foregroundColor(ScanTheme.ink)
							.multilineTextAlignment(.center)
						
						VStack(alignment: .leading, spacing: 12) {
							point(L10n.t("扫描件只存在这台设备，以及你自己的 iCloud。", "Scans stay on this device and in your own iCloud."))
							point(L10n.t("我们不会把扫描内容上传到我们的服务器，也不用于广告。", "We never upload your scans to our servers or use them for ads."))
							point(L10n.t("只在你使用对应功能时，才申请相机、相册、面容等权限。", "Camera, Photos, and Face ID are requested only when you use those features."))
							point(L10n.t("免费、无广告、无订阅。", "Free, with no ads and no subscriptions."))
						}
						.padding(18)
						.frame(maxWidth: .infinity, alignment: .leading)
						.background(ScanTheme.card, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
						.overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).stroke(ScanTheme.line, lineWidth: 1))
						
						VStack(spacing: 10) {
							Text(L10n.t("使用前请阅读并同意：", "Please read and agree before continuing:"))
								.font(.system(size: 14))
								.foregroundColor(ScanTheme.muted)
							HStack(spacing: 16) {
								Button(L10n.t("《隐私政策》", "Privacy Policy")) { reading = .privacy }
								Button(L10n.t("《用户协议》", "User Agreement")) { reading = .terms }
							}
							.font(.system(size: 15, weight: .semibold))
							.foregroundColor(ScanTheme.gold)
						}
					}
					.padding(.horizontal, 24)
					.padding(.bottom, 24)
					.frame(maxWidth: 560)
					.frame(maxWidth: .infinity)
				}
				
				VStack(spacing: 10) {
					Button {
						settings.privacyAccepted = true
					} label: {
						Text(L10n.t("同意并开始使用", "Agree and Continue"))
							.font(.system(size: 17, weight: .semibold))
							.foregroundColor(ScanTheme.onCta)
							.frame(maxWidth: .infinity)
							.frame(minHeight: 52)
							.background(ScanTheme.cta, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
					}
					.buttonStyle(SettingsPressStyle())
					.accessibilityIdentifier("library.consent.agree")
					#if DEBUG && targetEnvironment(simulator) && !WIDGET
					.accessibilityValue(isolationDiagnostics)
					#endif
					
					Button(L10n.t("暂不同意", "Not Now")) { showDeclined = true }
						.font(.system(size: 15))
						.foregroundColor(ScanTheme.muted)
						.frame(minHeight: 44)
				}
				.padding(.horizontal, 24)
				.padding(.bottom, 16)
				.frame(maxWidth: 560)
			}
			.background(ScanTheme.canvas.ignoresSafeArea())
			.navigationBarHidden(true)
			.sheet(item: $reading) { kind in
				NavigationView {
					LegalDocumentView(kind: kind)
						.toolbar {
							ToolbarItem(placement: .confirmationAction) {
								Button(L10n.t("完成", "Done")) { reading = nil }
							}
						}
				}
			}
			.alert(L10n.t("需要同意才能使用", "Agreement required"), isPresented: $showDeclined) {
				Button(L10n.t("再看看", "Review again"), role: .cancel) {}
			} message: {
				Text(L10n.t(
					"扫描功能需要用到相机等权限，同意后才能继续。你的扫描件仍然只保存在本机和你自己的 iCloud。",
					"Scanning needs permissions such as the camera, so we need your agreement to continue. Your scans still stay on this device and in your own iCloud."
				))
			}
		}
		.navigationViewStyle(.stack)
	}
	
	func point(_ text: String) -> some View {
		HStack(alignment: .top, spacing: 10) {
			Image(systemName: "checkmark.circle.fill")
				.font(.system(size: 15))
				.foregroundColor(ScanTheme.gold)
				.padding(.top, 2)
			Text(text)
				.font(.system(size: 15))
				.foregroundColor(ScanTheme.ink)
				.lineSpacing(4)
				.fixedSize(horizontal: false, vertical: true)
		}
		.accessibilityElement(children: .combine)
	}
}
