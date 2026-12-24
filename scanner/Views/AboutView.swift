//
//  AboutView.swift
//  云鑫全能扫描
//
//  Created by Slaven Radic on 2024-09-01.
//

import SwiftUI
import UniformTypeIdentifiers

struct SettingsView: View {
	@Environment(\.dismiss) private var dismiss
	@ObservedObject private var settings = SettingsStore.shared
	@ObservedObject private var syncStatus = ScanSyncStatus.shared
	@State private var showFolderPicker = false
	@State private var confirmingAppLockOff = false
	
	var body: some View {
		NavigationView {
			List {
				Section {
					settingsHero
				}
				.listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
				.listRowBackground(Color.clear)
				.listRowSeparator(.hidden)
				
				Section {
					NavigationLink {
						LanguageSettingsView()
					} label: {
						settingsRow(
							title: L10n.t("语言", "Language"),
							systemImage: "globe",
							value: settings.language.title
						)
					}
					.accessibilityHint(L10n.t("更改应用显示语言", "Change the app display language"))
					.accessibilityIdentifier("settings.language.open")
					Toggle(isOn: Binding(get: { settings.faceIDLockApp }, set: { enabled in
						if enabled { settings.faceIDLockApp = true } else { confirmAppLockOff() }
					})) {
						settingsRow(title: L10n.t("打开 App 时验证", "Unlock the app"), systemImage: ScanAuth.unlockSystemImage)
					}
					.tint(ScanTheme.gold)
					.disabled(confirmingAppLockOff)
					.accessibilityHint(L10n.t("用面容或密码保护资料库", "Protect the library with Face ID or passcode"))
					.onChange(of: settings.faceIDLockApp) { enabled in
						guard enabled else {
							AppState.shared.libraryUnlocked = true
							return
						}
						guard ScanAuth.isAvailable else {
							settings.faceIDLockApp = false
							AppState.shared.presentError(.biometryUnavailable)
							return
						}
						// 人已经在 App 里，本次保持解锁；下次离开后再验证，避免立刻被踢到锁屏。
						AppState.shared.libraryUnlocked = true
					}
					NavigationLink {
						RecentlyDeletedView()
					} label: {
						settingsRow(title: L10n.t("最近删除", "Recently Deleted"), systemImage: "trash")
					}
					Button {
						pickExportFolder()
					} label: {
						settingsRow(
							title: L10n.t("导出文件夹", "Export folder"),
							systemImage: "folder",
							value: ScanFolderStore.resolvedURL()?.lastPathComponent
						)
					}
				} header: {
					sectionTitle(L10n.t("通用", "General"))
				} footer: {
					Text(L10n.t("选定后，导出页的“保存到「文件夹名」”按钮会直接放进这里。", "After you pick a folder, the Save to “folder name” button on the export screen saves here every time."))
				}

				Section {
					settingsRow(title: L10n.t("本机资料库", "Local library"), systemImage: "internaldrive", value: syncStatus.localStoreText)
					Text(syncStatus.lastLocalSaveText)
						.font(.system(size: 13))
						.foregroundColor(syncStatus.lastLocalSaveFailed ? ScanTheme.gold : ScanTheme.muted)
						.fixedSize(horizontal: false, vertical: true)
					Text(syncStatus.statusText)
						.font(.system(size: 13))
						.foregroundColor(ScanTheme.muted)
						.fixedSize(horizontal: false, vertical: true)
					Text(syncStatus.latestSetupText)
						.font(.system(size: 13))
						.foregroundColor(ScanTheme.muted)
						.fixedSize(horizontal: false, vertical: true)
					Text(syncStatus.latestImportText)
						.font(.system(size: 13))
						.foregroundColor(ScanTheme.muted)
						.fixedSize(horizontal: false, vertical: true)
					Text(syncStatus.latestExportText)
						.font(.system(size: 13))
						.foregroundColor(ScanTheme.muted)
						.fixedSize(horizontal: false, vertical: true)
					if let accountError = syncStatus.accountError {
						Text(accountError)
							.font(.system(size: 13))
							.foregroundColor(ScanTheme.gold)
							.fixedSize(horizontal: false, vertical: true)
					}
					Button {
						Task { await syncStatus.refreshAccountStatus() }
					} label: {
						Label(L10n.t("重新检查状态", "Check again"), systemImage: "arrow.clockwise")
							.font(.system(size: 15, weight: .medium))
					}
					.foregroundColor(ScanTheme.ink)
				} header: {
					sectionTitle(L10n.t("保存与同步", "Storage & Sync"))
				} footer: {
					Text(L10n.t("同步结果仅显示本次观察期间收到的 CloudKit 事件；一次导出完成不代表所有设备已同步。", "Sync results cover CloudKit events observed during this session. One completed export does not mean every device is synced."))
				}
				
				Section {
					NavigationLink {
						AboutUsView()
					} label: {
						settingsRow(title: L10n.t("关于我们", "About Us"), systemImage: "info.circle")
					}
					NavigationLink {
						HelpView()
					} label: {
						settingsRow(title: L10n.t("帮助", "Help"), systemImage: "questionmark.circle")
					}
					NavigationLink {
						LegalDocumentView(kind: .privacy)
					} label: {
						settingsRow(title: L10n.t("隐私政策", "Privacy Policy"), systemImage: "hand.raised")
					}
					NavigationLink {
						LegalDocumentView(kind: .terms)
					} label: {
						settingsRow(title: L10n.t("用户协议", "User Agreement"), systemImage: "doc.text")
					}
				} header: {
					sectionTitle(L10n.t("支持与条款", "Support & Legal"))
				}
				
				Section {
					Text(AppBrand.versionText)
						.font(.system(size: 13, weight: .medium))
						.foregroundColor(ScanTheme.muted)
						.frame(maxWidth: .infinity)
						.multilineTextAlignment(.center)
						.padding(.vertical, 4)
						.accessibilityLabel(AppBrand.versionText)
				}
				.listRowBackground(Color.clear)
				.listRowSeparator(.hidden)
			}
			.listStyle(.insetGrouped)
			.ios16scrollContentBackground()
			.background(ScanTheme.canvas.ignoresSafeArea())
			.navigationTitle(L10n.t("设置", "Settings"))
			.navigationBarTitleDisplayMode(.inline)
			.toolbar {
				ToolbarItem(placement: .confirmationAction) {
					Button(L10n.t("完成", "Done")) { dismiss() }
						.foregroundColor(ScanTheme.ink)
						.accessibilityIdentifier("settings.close")
				}
			}
			.fileImporter(isPresented: $showFolderPicker, allowedContentTypes: [.folder], allowsMultipleSelection: false) { result in
				if case .success(let urls) = result, let url = urls.first {
					ScanFolderStore.saveBookmark(from: url)
				}
			}
		}
	}
	
	var settingsHero: some View {
		HStack(spacing: 16) {
			SettingsMark()
			
			VStack(alignment: .leading, spacing: 6) {
				Text(AppBrand.displayName)
					.font(.system(size: 22, weight: .semibold, design: .rounded))
					.foregroundColor(ScanTheme.ink)
					.fixedSize(horizontal: false, vertical: true)
				Text(L10n.t("扫描、保存、同步", "Scan, save, and sync"))
					.font(.system(size: 15))
					.foregroundColor(ScanTheme.muted)
			}
			Spacer(minLength: 0)
		}
		.padding(16)
		.frame(maxWidth: .infinity, alignment: .leading)
		.background(ScanTheme.card, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
		.overlay(
			RoundedRectangle(cornerRadius: 20, style: .continuous)
				.stroke(ScanTheme.line, lineWidth: 1)
		)
	}
	
	func sectionTitle(_ title: String) -> some View {
		Text(title)
			.font(.system(size: 13, weight: .semibold))
			.foregroundColor(ScanTheme.muted)
			.textCase(nil)
	}
	
	func pickExportFolder() {
		showFolderPicker = true
	}
	
	private func confirmAppLockOff() {
		guard !confirmingAppLockOff else { return }
		confirmingAppLockOff = true
		let accessSession = ScanAccessSession.shared
		Task {
			defer { confirmingAppLockOff = false }
			do {
				try await accessSession.reauthenticate(reason: L10n.t("验证后关闭打开 App 时的验证", "Authenticate to turn off app unlock"))
				settings.faceIDLockApp = false
			} catch {
				if !ScanAuth.isAvailable { AppState.shared.presentError(.biometryUnavailable) }
			}
		}
	}
	
	func settingsRow(title: String, systemImage: String, value: String? = nil) -> some View {
		HStack(spacing: 12) {
			SettingsIconWell(systemImage: systemImage)
			Text(title)
				.font(.system(size: 17, weight: .medium))
				.foregroundColor(ScanTheme.ink)
			Spacer(minLength: 8)
			if let value {
				Text(value)
					.font(.system(size: 15))
					.foregroundColor(ScanTheme.muted)
					.lineLimit(1)
			}
		}
		.frame(minHeight: 44)
		.padding(.vertical, 4)
	}
}

typealias AboutView = SettingsView

struct LanguageSettingsView: View {
	@ObservedObject private var settings = SettingsStore.shared
	
	var body: some View {
		ScrollView {
			VStack(alignment: .leading, spacing: 12) {
				Text(L10n.t("选择界面语言。扫描件里的文字不会被翻译。", "Choose the interface language. Text inside your scans is not translated."))
					.font(.system(size: 15))
					.foregroundColor(ScanTheme.muted)
					.fixedSize(horizontal: false, vertical: true)
					.padding(.bottom, 4)
				
				ForEach(AppLanguage.allCases) { language in
					Button {
						withAnimation(.easeOut(duration: 0.2)) {
							settings.language = language
						}
					} label: {
						languageCard(language)
					}
					.buttonStyle(SettingsPressStyle())
					.accessibilityAddTraits(settings.language == language ? [.isSelected] : [])
					.accessibilityIdentifier("settings.language.\(language.rawValue)")
				}
			}
			.padding(20)
			.frame(maxWidth: 720, alignment: .leading)
			.frame(maxWidth: .infinity)
		}
		.background(ScanTheme.canvas.ignoresSafeArea())
		.navigationTitle(L10n.t("语言", "Language"))
		.navigationBarTitleDisplayMode(.inline)
	}
	
	func languageCard(_ language: AppLanguage) -> some View {
		let selected = settings.language == language
		return HStack(spacing: 14) {
			SettingsIconWell(systemImage: languageIcon(language), emphasized: selected)
			
			VStack(alignment: .leading, spacing: 4) {
				Text(language.title)
					.font(.system(size: 17, weight: .semibold))
					.foregroundColor(ScanTheme.ink)
				Text(languageSubtitle(language))
					.font(.system(size: 14))
					.foregroundColor(ScanTheme.muted)
					.fixedSize(horizontal: false, vertical: true)
			}
			
			Spacer(minLength: 8)
			
			Image(systemName: selected ? "checkmark.circle.fill" : "circle")
				.font(.system(size: 22, weight: .medium))
				.foregroundColor(selected ? ScanTheme.gold : ScanTheme.line)
		}
		.padding(16)
		.frame(minHeight: 76, alignment: .center)
		.background(selected ? ScanTheme.selected : ScanTheme.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
		.overlay(
			RoundedRectangle(cornerRadius: 16, style: .continuous)
				.stroke(selected ? ScanTheme.gold.opacity(0.55) : ScanTheme.line, lineWidth: selected ? 1.5 : 1)
		)
	}
	
	func languageIcon(_ language: AppLanguage) -> String {
		switch language {
		case .system: return "iphone"
		case .zhHans: return "globe.asia.australia"
		case .en: return "textformat"
		}
	}
	
	func languageSubtitle(_ language: AppLanguage) -> String {
		switch language {
		case .system:
			return L10n.t("跟随设备当前语言", "Follow the device language")
		case .zhHans:
			return L10n.t("界面显示简体中文", "Show the interface in Simplified Chinese")
		case .en:
			return "Show the interface in English"
		}
	}
}

struct AboutUsView: View {
	@ObservedObject private var settings = SettingsStore.shared
	
	var body: some View {
		ScrollView {
			VStack(spacing: 20) {
				VStack(spacing: 14) {
					SettingsMark(size: 84)
					Text(AppBrand.displayName)
						.font(.system(size: 26, weight: .semibold, design: .rounded))
						.foregroundColor(ScanTheme.ink)
						.multilineTextAlignment(.center)
					Text(L10n.t("扫描、保存、同步", "Scan, save, and sync"))
						.font(.system(size: 16))
						.foregroundColor(ScanTheme.muted)
					
					HStack(spacing: 8) {
						featureChip(L10n.t("免费", "Free"))
						featureChip(L10n.t("无广告", "No ads"))
						featureChip("iCloud")
					}
					.padding(.top, 4)
				}
				.frame(maxWidth: .infinity)
				.padding(.vertical, 12)
				
				VStack(alignment: .leading, spacing: 14) {
					Text(L10n.t(
						"云鑫全能扫描由云鑫制作，用来快速拍摄收据、笔记、教材和其他纸质内容。扫描件保存在本机，并可通过你自己的 iCloud 同步。",
						"Yunxin Scanner is made by Yunxin for quickly capturing receipts, notes, textbooks, and other paper. Scans stay on your device and can sync through your own iCloud."
					))
					Text(L10n.t(
						"免费、无广告、无订阅。我们不会把扫描内容用于广告，也不会出售你的数据。",
						"Free, with no ads and no subscriptions. We do not use your scans for advertising or sell your data."
					))
				}
				.font(.system(size: 16))
				.foregroundColor(ScanTheme.ink)
				.lineSpacing(5)
				.padding(18)
				.frame(maxWidth: .infinity, alignment: .leading)
				.background(ScanTheme.card, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
				.overlay(
					RoundedRectangle(cornerRadius: 18, style: .continuous)
						.stroke(ScanTheme.line, lineWidth: 1)
				)
				
				Text(AppBrand.versionText)
					.font(.system(size: 13, weight: .medium))
					.foregroundColor(ScanTheme.muted)
					.padding(.horizontal, 12)
					.padding(.vertical, 6)
					.background(ScanTheme.well, in: Capsule())
			}
			.padding(20)
			.frame(maxWidth: 720)
			.frame(maxWidth: .infinity)
		}
		.background(ScanTheme.canvas.ignoresSafeArea())
		.navigationTitle(L10n.t("关于我们", "About Us"))
		.navigationBarTitleDisplayMode(.inline)
	}
	
	func featureChip(_ title: String) -> some View {
		Text(title)
			.font(.system(size: 13, weight: .semibold))
			.foregroundColor(ScanTheme.ink)
			.padding(.horizontal, 12)
			.padding(.vertical, 7)
			.background(ScanTheme.well, in: Capsule())
	}
}

struct HelpView: View {
	@ObservedObject private var settings = SettingsStore.shared
	@State private var copied = false
	
	var body: some View {
		ScrollView {
			VStack(alignment: .leading, spacing: 16) {
				Text(L10n.t("怎么用", "How to use"))
					.font(.system(size: 13, weight: .semibold))
					.foregroundColor(ScanTheme.muted)
				
				helpCard(
					index: 1,
					systemImage: "doc.viewfinder",
					title: L10n.t("开始扫描", "Start scanning"),
					detail: L10n.t(
						"点底部的「扫描」按钮，对准纸张后按快门。",
						"Tap the Scan button at the bottom, then capture the page."
					)
				)
				helpCard(
					index: 2,
					systemImage: "square.and.arrow.up",
					title: L10n.t("查看和导出", "View and export"),
					detail: L10n.t(
						"点开扫描件可以改标题、加页、看识别文字。导出可选可搜索 PDF、图片或文本。只有图片能保存到相册。点开某一页即可签名涂改。",
						"Open a scan to rename it, add pages, and review text. Export a searchable PDF, images, or text. Only images can be saved to Photos. Open a page to sign or mark up."
					)
				)
				helpCard(
					index: 3,
					systemImage: "photo.on.rectangle",
					title: L10n.t("导入和加页", "Import and add pages"),
					detail: L10n.t(
						"左下角加号可以从相册或文件导入。打开一份扫描件后，可以继续加页或重扫某一页。",
						"Use the plus button to import from Photos or Files. Open a scan to add pages or rescan one page."
					)
				)
				helpCard(
					index: 4,
					systemImage: "icloud",
					title: L10n.t("同步", "Sync"),
					detail: L10n.t(
						"登录同一 Apple ID 后，扫描件可通过 iCloud 同步到你的其他设备。",
						"Sign in with the same Apple ID to sync scans to your other devices through iCloud."
					)
				)
				
				Text(L10n.t("联系我们", "Contact us"))
					.font(.system(size: 13, weight: .semibold))
					.foregroundColor(ScanTheme.muted)
					.padding(.top, 8)
				
				VStack(alignment: .leading, spacing: 16) {
					Text(L10n.t(
						"有问题可以发邮件到 \(AppBrand.supportEmail)，我们会尽快回复。如果设备上没有邮件 App，可以先复制邮箱地址。",
						"Email \(AppBrand.supportEmail) and we’ll get back to you. If you don’t have a mail app, copy the address instead."
					))
					.font(.system(size: 16))
					.foregroundColor(ScanTheme.ink)
					.lineSpacing(5)
					
					HStack(spacing: 12) {
						Button {
							UIPasteboard.general.string = AppBrand.supportEmail
							copied = true
						} label: {
							Text(copied ? L10n.t("已复制", "Copied") : L10n.t("复制邮箱", "Copy Email"))
								.font(.system(size: 16, weight: .semibold))
								.foregroundColor(ScanTheme.onCta)
								.frame(maxWidth: .infinity)
								.frame(minHeight: 48)
								.background(ScanTheme.cta, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
						}
						.buttonStyle(SettingsPressStyle())
						.accessibilityLabel(copied ? L10n.t("已复制", "Copied") : L10n.t("复制邮箱", "Copy Email"))
						
						Button {
							openMailOrCopy()
						} label: {
							Text(L10n.t("写邮件", "Write Email"))
								.font(.system(size: 16, weight: .semibold))
								.foregroundColor(ScanTheme.ink)
								.frame(maxWidth: .infinity)
								.frame(minHeight: 48)
								.background(ScanTheme.well, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
						}
						.buttonStyle(SettingsPressStyle())
					}
				}
				.padding(18)
				.background(ScanTheme.card, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
				.overlay(
					RoundedRectangle(cornerRadius: 18, style: .continuous)
						.stroke(ScanTheme.line, lineWidth: 1)
				)
			}
			.padding(20)
			.frame(maxWidth: 720, alignment: .leading)
			.frame(maxWidth: .infinity)
		}
		.background(ScanTheme.canvas.ignoresSafeArea())
		.navigationTitle(L10n.t("帮助", "Help"))
		.navigationBarTitleDisplayMode(.inline)
	}
	
	func helpCard(index: Int, systemImage: String, title: String, detail: String) -> some View {
		HStack(alignment: .top, spacing: 14) {
			ZStack {
				Circle()
					.fill(ScanTheme.well)
					.frame(width: 36, height: 36)
				Text("\(index)")
					.font(.system(size: 15, weight: .semibold, design: .rounded))
					.foregroundColor(ScanTheme.ink)
			}
			.accessibilityHidden(true)
			
			VStack(alignment: .leading, spacing: 6) {
				HStack(spacing: 8) {
					Image(systemName: systemImage)
						.font(.system(size: 15, weight: .medium))
						.foregroundColor(ScanTheme.gold)
					Text(title)
						.font(.system(size: 17, weight: .semibold))
						.foregroundColor(ScanTheme.ink)
				}
				Text(detail)
					.font(.system(size: 15))
					.foregroundColor(ScanTheme.muted)
					.lineSpacing(4)
					.fixedSize(horizontal: false, vertical: true)
			}
		}
		.padding(16)
		.frame(maxWidth: .infinity, alignment: .leading)
		.background(ScanTheme.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
		.overlay(
			RoundedRectangle(cornerRadius: 16, style: .continuous)
				.stroke(ScanTheme.line, lineWidth: 1)
		)
		.accessibilityElement(children: .combine)
	}
	
	func openMailOrCopy() {
		UIApplication.shared.open(AppBrand.supportMailURL) { opened in
			guard !opened else { return }
			UIPasteboard.general.string = AppBrand.supportEmail
			copied = true
		}
	}
}

struct LegalDocumentView: View {
	enum Kind: String, Identifiable {
		case privacy
		case terms
		
		var id: String { rawValue }
	}
	
	let kind: Kind
	@ObservedObject private var settings = SettingsStore.shared
	
	var body: some View {
		ScrollView {
			VStack(alignment: .leading, spacing: 22) {
				VStack(alignment: .leading, spacing: 8) {
					Text(kind == .privacy ? L10n.t("隐私政策", "Privacy Policy") : L10n.t("用户协议", "User Agreement"))
						.font(.system(size: 28, weight: .semibold, design: .rounded))
						.foregroundColor(ScanTheme.ink)
				}
				
				VStack(alignment: .leading, spacing: 22) {
					ForEach(Array(sections.enumerated()), id: \.offset) { _, section in
						VStack(alignment: .leading, spacing: 8) {
							if let title = section.title {
								Text(title)
									.font(.system(size: 17, weight: .semibold))
									.foregroundColor(ScanTheme.ink)
							}
							Text(section.body)
								.font(.system(size: 16))
								.foregroundColor(ScanTheme.ink)
								.lineSpacing(6)
								.fixedSize(horizontal: false, vertical: true)
						}
					}
				}
				.padding(18)
				.frame(maxWidth: .infinity, alignment: .leading)
				.background(ScanTheme.card, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
				.overlay(
					RoundedRectangle(cornerRadius: 18, style: .continuous)
						.stroke(ScanTheme.line, lineWidth: 1)
				)
			}
			.padding(20)
			.frame(maxWidth: 720, alignment: .leading)
			.frame(maxWidth: .infinity)
		}
		.background(ScanTheme.canvas.ignoresSafeArea())
		.navigationTitle(kind == .privacy ? L10n.t("隐私政策", "Privacy Policy") : L10n.t("用户协议", "User Agreement"))
		.navigationBarTitleDisplayMode(.inline)
	}
	
	private var sections: [(title: String?, body: String)] {
		switch kind {
		case .privacy:
			return SettingsStore.shared.usesChinese ? [
				(nil, "生效日期：\(AppBrand.legalEffectiveDate)　最近更新：\(AppBrand.legalEffectiveDate)"),
				(nil, "云鑫全能扫描（以下简称「本应用」）由陕西云鑫实业有限公司（以下简称「我们」）运营。本政策适用于本应用及其配套桌面小组件，说明本应用会在什么情况下处理数据、使用哪些系统权限，以及你如何管理和删除相关数据。"),
				("我们不会做什么", "本应用不设账号，不要求注册或登录。我们不通过本应用收集或接收你的扫描图片、识别文字、证件号码、票据内容或文件内容，不会把扫描内容上传到我们自己的服务器，不出售、出租扫描内容，也不用于广告画像。本应用没有接入第三方广告、用户行为分析或跨应用追踪组件。"),
				("联系技术支持时", "你主动发邮件联系技术支持时，我们会收到你的邮件地址、邮件正文和你主动添加的附件，仅用于处理咨询、排查故障和必要的后续沟通。请不要主动发送含有身份证、银行卡、合同、票据原件等敏感信息的扫描件。"),
				("设备上处理的数据", "为了提供扫描和资料管理功能，本应用会在你的设备上处理并保存：你拍摄或导入的扫描图片、缩略图和文件；扫描件的标题、分类、收藏状态、创建时间和删除状态；本机文字识别产生的文字、位置框以及收据或证件相关识别结果；你添加的签名、标记、水印、号码遮挡和导出设置；语言、隐私确认、锁定开关、导出偏好、评分提示时间等本机设置；以及你主动选择的常用导出文件夹访问凭据。这些数据只用于实现你主动选择的功能，不用于广告或用户画像。"),
				("相机", "用于拍摄和扫描纸质文件、收据、笔记与证件，以及实时识别文字和二维码。相机画面由设备和 Apple 系统框架处理，不会发送到我们的服务器。"),
				("相册", "从相册导入时使用 Apple 系统照片选择器，只读取你主动选择的项目；仅在你点击「保存到相册」时请求添加照片权限并写入所选图片，不会浏览整个相册。"),
				("面容 ID / 设备密码", "可选功能，用于锁定资料库或单份扫描件。身份验证由 Apple 系统完成，本应用只接收验证成功或失败的结果，不读取、保存或上传你的生物特征和设备密码。该功能是应用内访问保护，不代表扫描文件经过本应用单独加密。"),
				("文件访问", "你从「文件」导入或选择常用导出文件夹时，本应用通过 Apple 系统文件选择器访问你主动选择的文件或文件夹。访问凭据保存在设备上，用于之后向该文件夹保存你主动导出的内容。"),
				("文字识别", "文字识别使用 Apple Vision / VisionKit 在设备本机完成。识别结果与扫描件一起保存在本地；如果你启用 iCloud，同步范围也可能包含识别结果。"),
				("iCloud 同步", "本应用使用 Apple 的 iCloud / CloudKit 把本地资料库同步到你同一 Apple 账户下的其他设备。同步由 Apple 系统服务完成，数据位于你 Apple 账户对应的 CloudKit 私有数据库，我们不通过自有服务器接收或使用这些扫描内容。iCloud 的处理还受 Apple 隐私政策和你的 Apple 账户设置约束。"),
				("系统搜索", "为了方便你在设备上搜索资料，本应用会把未删除且未加锁扫描件的标题、分类和识别文字加入 Apple Spotlight 的本机私有索引；已加锁或已进入「最近删除」的扫描件不会加入该索引。"),
				("桌面小组件", "桌面小组件只是「开始扫描」的快捷入口，不读取或显示你的扫描件内容。"),
				("评分提示", "满足一定使用条件后，本应用可能调用 Apple StoreKit 显示系统评分提示。我们不会通过该功能取得你的评分内容或 Apple 账户信息。"),
				("分享与导出", "当你主动通过系统分享面板发送，保存到相册、「文件」或常用导出文件夹，打印，交给其他应用打开，把文字或二维码内容复制到剪贴板，或发邮件联系技术支持时，你选择的内容会离开本应用，之后由你选择的目标应用、网站或服务按其自身隐私政策处理，我们无法控制后续使用。分享敏感文件前请确认接收方和内容。"),
				("保存与删除", "扫描件和识别结果默认保存在本机资料库；启用 iCloud 时会通过 CloudKit 同步。在资料库里长按扫描件可删除，删除后进入「最近删除」，30 天内可恢复；超过 30 天后，会在之后打开本应用并清理资料库时删除；也可在「最近删除」里立即永久删除，永久删除后无法恢复。卸载本应用会删除这台设备上的本地数据，但不一定自动删除已同步到 iCloud 或已导出到相册、「文件」和其他应用中的副本。如需删除 iCloud 中的副本，可先在本应用内永久删除并保持联网等待同步，或在系统「设置 — Apple 账户 — iCloud」中管理；已导出的文件请在对应相册、文件夹或目标应用中自行删除。"),
				("数据共享与披露", "除本政策所述的 Apple 系统服务、你主动选择的分享或导出目标，以及法律法规或有权机关依法要求的情形外，我们不会向其他方提供本应用中的扫描内容，也不出售你的个人信息。"),
				("信息安全", "我们按最小必要原则使用系统权限，并利用 iOS 沙盒、系统文件选择器、Apple 身份验证和 iCloud / CloudKit 等系统安全机制。任何存储和传输方式都无法保证绝对安全，请及时更新系统、妥善保管设备和 Apple 账户，并为重要文件保留可靠备份。"),
				("你的权利与撤回同意", "你可以在本应用内查看、更正标题、导出或删除自己的扫描件；在系统「设置」中关闭相机、相册等权限；在本应用设置中关闭锁定或调整相关功能；在系统 iCloud 设置中管理同步。关闭某项权限后，依赖该权限的功能可能无法使用，其他功能不受影响。"),
				("未成年人", "本应用不是专门面向 14 周岁以下儿童设计的服务，也不会主动收集儿童个人信息。未成年人应在监护人指导下阅读本政策并使用本应用，不应扫描、保存或分享其无权处理的个人信息。"),
				("政策更新", "我们可能因功能调整、系统要求或法律法规变化更新本政策。更新后的政策会在本页面公示；如有重大变化，会通过应用内适当方式提示。"),
				("联系我们", "运营方：陕西云鑫实业有限公司\n联系邮箱：\(AppBrand.supportEmail)\n联系地址：陕西省西安市长安区信息大道23号\n\n如对本政策或个人信息保护有疑问、建议或投诉，或需要行使查阅、复制、更正、删除、撤回同意等权利，请通过上述邮箱联系我们。我们会在收到请求后核验必要信息，并在 15 个工作日内答复。")
			] : [
				(nil, "Effective: \(AppBrand.legalEffectiveDate) · Last updated: \(AppBrand.legalEffectiveDate)"),
				(nil, "Yunxin Scanner (“the App”) is operated by Shaanxi Yunxin Industrial Co., Ltd. (陕西云鑫实业有限公司, “we”). This policy covers the App and its Home Screen widget. It explains when the App processes data, which system permissions it uses, and how you can manage and delete your data."),
				("What we do not do", "The App has no accounts and requires no sign-up. We do not collect or receive your scanned images, recognized text, ID numbers, receipt contents, or file contents through the App. We never upload scan contents to our own servers, never sell or rent them, and never use them for ad profiling. The App includes no third-party advertising, analytics, or cross-app tracking SDKs."),
				("When you contact support", "If you email support, we receive your email address, the message, and any attachments you add. We use them only to answer your request, troubleshoot, and follow up when needed. Please do not send scans containing ID cards, bank cards, contracts, original receipts, or other sensitive information."),
				("Data processed on your device", "To provide scanning and library features, the App processes and stores on your device: the images, thumbnails, and files you capture or import; each scan’s title, category, favorite status, creation time, and deletion status; text, bounding boxes, and receipt or ID results from on-device recognition; signatures, markup, watermarks, number masks, and export settings you add; local settings such as language, privacy consent, lock switches, export preferences, and the time of the last rating prompt; and the access credential for an export folder you choose. This data is used only for features you choose, never for advertising or profiling."),
				("Camera", "Used to capture paper documents, receipts, notes, and IDs, and to recognize live text and QR codes. Camera frames are processed by your device and Apple system frameworks and are never sent to our servers."),
				("Photos", "Importing uses Apple’s system photo picker and reads only the items you select. Permission to add photos is requested only when you tap Save to Photos, and only the selected images are written. The App never browses your whole library."),
				("Face ID / Device passcode", "Optional. Used to lock the library or an individual scan. Authentication is handled by Apple’s system; the App only learns whether it succeeded and never reads, stores, or uploads your biometric data or device passcode. This is in-app access protection and does not mean the App separately encrypts your scan files."),
				("File access", "When you import from Files or choose an export folder, the App uses Apple’s system file picker to access only the files or folder you select. The access credential is stored on your device so the App can later save your exports to that folder."),
				("Text recognition", "Text recognition runs on your device using Apple Vision / VisionKit. Results are stored locally with the scan; if you enable iCloud, they may be synced as well."),
				("iCloud sync", "The App uses Apple’s iCloud / CloudKit to sync the local library to your other devices signed in to the same Apple Account. Syncing is performed by Apple’s system services and the data resides in the CloudKit private database of your Apple Account. We do not receive or use this content through our own servers. iCloud processing is also subject to Apple’s privacy policy and your Apple Account settings."),
				("System search", "To help you find documents on your device, the App adds the title, category, and recognized text of scans that are neither deleted nor locked to Apple Spotlight’s private on-device index. Locked scans and scans in Recently Deleted are not indexed."),
				("Home Screen widget", "The widget is only a shortcut to start scanning. It does not read or display your scan contents."),
				("Rating prompt", "After certain usage conditions are met, the App may ask Apple StoreKit to show the system rating prompt. We do not obtain your rating or Apple Account information through it."),
				("Sharing and exporting", "When you choose to send through the system share sheet, save to Photos, Files, or your export folder, print, open in another app, copy text or QR code contents to the clipboard, or email support, the content you select leaves the App. It is then handled by the destination app, website, or service under its own privacy policy, and we cannot control its further use. Check the recipient and the content before sharing sensitive files."),
				("Storage and deletion", "Scans and recognition results are stored in the local library by default and synced through CloudKit when iCloud is enabled. Long-press a scan in the library to delete it. Deleted scans move to Recently Deleted and can be restored within 30 days; after 30 days they are removed the next time you open the App and it cleans up the library. You can also delete them permanently right away in Recently Deleted, which cannot be undone. Deleting the App removes local data on this device, but may not remove copies already synced to iCloud or exported to Photos, Files, or other apps. To remove iCloud copies, delete them permanently in the App and stay online until syncing finishes, or manage them in Settings › Apple Account › iCloud. Exported files are yours to manage and delete where you saved them."),
				("Sharing and disclosure", "Apart from the Apple system services described here, the sharing or export destinations you choose, and cases required by law or by competent authorities, we do not provide scan contents in the App to anyone else. We do not sell your personal information."),
				("Security", "We use system permissions on a minimum-necessary basis and rely on system safeguards such as the iOS sandbox, system file pickers, Apple authentication, and iCloud / CloudKit. No method of storage or transmission is completely secure. Keep your system up to date, look after your device and Apple Account, and keep reliable backups of important files."),
				("Your rights and withdrawing consent", "You can view, rename, export, or delete your scans in the App; turn off camera, photo, and other permissions in the system Settings; turn off locking or adjust related features in the App’s settings; and manage syncing in the system iCloud settings. After a permission is turned off, features that depend on it may stop working; everything else is unaffected."),
				("Minors", "The App is not designed specifically for children under 14 and does not knowingly collect children’s personal information. Minors should read this policy and use the App under a guardian’s guidance and should not scan, store, or share personal information they have no right to handle."),
				("Policy updates", "We may update this policy when features, system requirements, or laws change. The updated policy is published on this page, and we will give appropriate in-app notice of material changes."),
				("Contact", "Operator: Shaanxi Yunxin Industrial Co., Ltd. (陕西云鑫实业有限公司)\nEmail: \(AppBrand.supportEmail)\nAddress: No. 23 Xinxi Avenue, Chang’an District, Xi’an, Shaanxi, China (陕西省西安市长安区信息大道23号)\n\nFor questions, suggestions, or complaints about this policy or personal information protection, or to exercise your rights of access, copy, correction, deletion, or withdrawal of consent, contact us at the email above. We will verify the necessary information and respond within 15 working days of receiving your request.")
			]
		case .terms:
			return SettingsStore.shared.usesChinese ? [
				(nil, "欢迎使用云鑫全能扫描。使用本应用，即表示你同意本用户协议。"),
				("使用范围", "本应用用于个人扫描、保存和导出纸质内容。请确保你对所扫描材料拥有合法权利，不要扫描、传播侵权或违法内容。"),
				("文件保管", "扫描件由你自行保管。请妥善备份重要文件。因设备丢失、未开启同步或系统故障导致的数据损失，我们在法律允许范围内不承担责任。"),
				("服务说明", "本应用按现状提供，免费、无广告、无订阅。我们不对特定使用结果作保证。如违反本协议或适用法律，我们有权限制或终止你对本应用的使用。"),
				("适用法律", "本协议适用中华人民共和国法律。争议应友好协商；协商不成的，由本应用运营方所在地有管辖权的法院管辖。如有疑问，请联系 \(AppBrand.supportEmail)。")
			] : [
				(nil, "Welcome to Yunxin Scanner. Using the App means you agree to this User Agreement."),
				("Permitted use", "The App is for scanning, saving, and exporting paper content you have the right to use. Do not scan or share infringing or unlawful material."),
				("Your files", "You are responsible for your scans. Back up important files. To the extent permitted by law, we are not liable for data loss from device loss, disabled sync, or system failure."),
				("The service", "The App is provided as is, free of ads and subscriptions. We do not guarantee a particular result. We may limit or end access if you violate this agreement or applicable law."),
				("Governing law", "This agreement is governed by the laws of the People’s Republic of China. Disputes should first be resolved amicably; otherwise they may be brought in a court with jurisdiction where the operator is located. Questions: \(AppBrand.supportEmail).")
			]
		}
	}
}

struct SettingsMark: View {
	var size: CGFloat = 64
	
	var body: some View {
		Image("AppLogo")
			.resizable()
			.scaledToFill()
			.frame(width: size, height: size)
			.clipShape(RoundedRectangle(cornerRadius: size * 0.2237, style: .continuous))
			.accessibilityHidden(true)
	}
}

struct SettingsIconWell: View {
	var systemImage: String
	var emphasized: Bool = false
	
	var body: some View {
		ZStack {
			RoundedRectangle(cornerRadius: 10, style: .continuous)
				.fill(emphasized ? ScanTheme.cta : ScanTheme.well)
			Image(systemName: systemImage)
				.font(.system(size: 16, weight: .medium))
				.foregroundColor(emphasized ? ScanTheme.onCta : ScanTheme.ink)
		}
		.frame(width: 36, height: 36)
		.accessibilityHidden(true)
	}
}

struct SettingsPressStyle: ButtonStyle {
	func makeBody(configuration: Configuration) -> some View {
		configuration.label
			.opacity(configuration.isPressed ? 0.62 : 1)
			.animation(.easeOut(duration: 0.16), value: configuration.isPressed)
	}
}
