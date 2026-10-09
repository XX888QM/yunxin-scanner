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
	@ObservedObject private var cameraScanner = CameraScanViewModel.shared
	
	var body: some View {
		Group {
			if PersistenceController.shared.loadError != nil {
				StoreLoadErrorView()
			} else if !settings.privacyAccepted {
				PrivacyConsentView()
			} else if settings.faceIDLockApp && !loading.libraryUnlocked {
				LockedGateView(onUnlock: { requestUnlock(automatic: false) })
			} else {
				libraryScene
			}
		}
		.modifier(ScanErrorAlert())
		.onChange(of: scenePhase) { phase in
			cameraScanner.sceneDidChange(phase)
			if phase == .active {
				requestUnlock(automatic: true)
			}
		}
		.onAppear {
			requestUnlock(automatic: true)
		}
	}
	
	var libraryScene: some View {
		NavigationView {
			ZStack(alignment: .center) {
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
			.navigationTitle(loading.openScan == nil ? L10n.t("扫描件", "Scans") : "")
			.navigationBarTitleDisplayMode(.inline)
			.background(ScanTheme.canvas, ignoresSafeAreaEdges: [.all])
		}
		.navigationViewStyle(.stack)
		.accentColor(ScanTheme.ink)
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
		guard settings.privacyAccepted, settings.faceIDLockApp, !loading.libraryUnlocked else { return }
		let accessSession = ScanAccessSession.shared
		if scenePhase == .active { accessSession.sceneDidChange(.active) }
		Task {
			try? await accessSession.authorizeLibrary(
				reason: L10n.t("解锁云鑫全能扫描", "Unlock Yunxin Scanner"),
				automatic: automatic
			)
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
					"你的扫描件已加密保护，验证身份后即可查看。",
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
					.accessibilityValue(PersistenceController.shared.uiTestIsolationDiagnostics ?? "")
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
