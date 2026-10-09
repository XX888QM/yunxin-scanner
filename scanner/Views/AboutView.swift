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
					Toggle(isOn: $settings.faceIDLockApp) {
						settingsRow(title: L10n.t("打开 App 时验证", "Unlock the app"), systemImage: ScanAuth.unlockSystemImage)
					}
					.tint(ScanTheme.gold)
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
					Text(L10n.t("选定后，「保存到常用文件夹」会直接放进这里。", "After you pick a folder, Save to folder uses it every time."))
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
		let url = AppBrand.supportMailURL
		if UIApplication.shared.canOpenURL(url) {
			UIApplication.shared.open(url)
		} else {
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
				(nil, "云鑫全能扫描（以下简称「本应用」）由云鑫提供，云鑫为本应用的个人信息处理者。我们重视你的隐私，只会为实现扫描功能使用必要权限。"),
				("我们不收集什么", "本应用不设账号，不要求注册或登录，不收集你的姓名、手机号、身份证号、通讯录或设备标识用于识别你本人。我们也没有接入任何广告或数据统计的第三方组件。"),
				("相机", "用于拍摄和扫描纸质文件、收据与笔记，以及实时识字、扫码。画面只在你的设备上处理。"),
				("相册", "仅在你点击「保存到相册」时写入图片。从相册导入照片使用系统选择器，我们不会访问你的整个相册。"),
				("面容 ID / 密码", "可选。用于锁定资料库和单份扫描件。验证由系统完成，本应用不会读取或保存你的生物特征。"),
				("文字识别", "文字识别在你的设备本机完成。识别结果不会上传到云鑫服务器；如果你开启 iCloud，会由 Apple 的 CloudKit 同步。"),
				("数据如何保存", "扫描件、识别文字保存在本机数据库中。如果你在系统里开启了 iCloud，数据会通过你自己的 Apple 账户在你的设备间同步。这一过程由 Apple 的 iCloud（CloudKit）提供，数据存放在你自己的 iCloud 空间，我们无法访问。我们不会把扫描内容上传到自己的服务器，也不会用于广告或出售。"),
				("你如何删除数据", "在扫描件上左滑或长按可删除，删除后进入「最近删除」，30 天内可恢复，之后自动清除；也可在「最近删除」里立即彻底删除。卸载本应用会清除本机数据；如需清除 iCloud 中的副本，请在系统「设置 — Apple 账户 — iCloud」中管理。"),
				("撤回同意", "你可以随时在系统「设置」中关闭已授予本应用的相机、相册等权限。关闭后相关功能将不可用，其余功能不受影响。"),
				("未成年人", "本应用不面向 14 周岁以下儿童。若你是未成年人，请在监护人陪同下阅读本政策并使用本应用。"),
				("联系我们", "如需了解或行使查阅、复制、更正、删除等与个人信息相关的权利，或对本政策有疑问，请联系 \(AppBrand.supportEmail)，我们会在 15 个工作日内答复。本政策如有更新，将在本页面公示。")
			] : [
				(nil, "Effective: \(AppBrand.legalEffectiveDate)　Last updated: \(AppBrand.legalEffectiveDate)"),
				(nil, "Yunxin Scanner (“the App”) is provided by Yunxin, the controller of any personal information processed. We only use permissions required for scanning."),
				("What we do not collect", "The App has no accounts and requires no sign-up. We do not collect your name, phone number, ID number, contacts, or device identifiers to identify you, and we include no advertising or analytics SDKs."),
				("Camera", "Used to capture paper documents, receipts, and notes, and for live text or QR codes. Frames are processed only on your device."),
				("Photos", "Only used to write images when you tap Save to Photos. Importing uses the system picker and does not access your whole library."),
				("Face ID / Passcode", "Optional. Used to lock the library or an individual scan. Authentication is handled by the system; the App never reads or stores biometric data."),
				("Text recognition", "Text recognition runs entirely on your device. Results are never uploaded to Yunxin servers; if iCloud is enabled, Apple CloudKit syncs them."),
				("How data is stored", "Scans and recognized text are stored in a local database. If iCloud is enabled on your device, data syncs between your own devices through your Apple Account using Apple’s iCloud (CloudKit). It resides in your own iCloud storage and we cannot access it. We never upload scan contents to our servers, use them for advertising, or sell them."),
				("How to delete your data", "Swipe or long-press a scan to delete it. Deleted scans move to Recently Deleted, can be restored within 30 days, and are then removed automatically; you can also delete them permanently right away. Deleting the App removes local data. To remove iCloud copies, manage them in Settings › Apple Account › iCloud."),
				("Withdrawing consent", "You can revoke camera, photo, or other permissions at any time in the system Settings. The related features stop working; everything else is unaffected."),
				("Minors", "The App is not directed to children under 14. If you are a minor, please read this policy together with your guardian."),
				("Contact", "To exercise your rights of access, copy, correction, or deletion, or to ask about this policy, contact \(AppBrand.supportEmail). We respond within 15 working days. Updates to this policy are published on this page.")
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
