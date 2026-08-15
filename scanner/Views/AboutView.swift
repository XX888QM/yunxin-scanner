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
					Toggle(isOn: $settings.faceIDLockApp) {
						settingsRow(title: L10n.t("打开 App 时验证", "Unlock the app"), systemImage: ScanAuth.unlockSystemImage)
					}
					.tint(ScanTheme.gold)
					.accessibilityHint(L10n.t("用面容或密码保护资料库", "Protect the library with Face ID or passcode"))
					.onChange(of: settings.faceIDLockApp) { enabled in
						AppState.shared.libraryUnlocked = !enabled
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
						"点首页的「开始扫描」或底部「扫描」，对准纸张后按快门。",
						"Tap Start Scan on the home screen or Scan at the bottom, then capture the page."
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
						"有问题可以发邮件到 \(AppBrand.supportEmail)。模拟器没有邮箱 App，真机上可直接打开邮件。",
						"Email \(AppBrand.supportEmail) if you need help. The simulator has no Mail app; on a device you can compose a message directly."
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
	enum Kind {
		case privacy
		case terms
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
					Text(AppBrand.versionText)
						.font(.system(size: 13, weight: .medium))
						.foregroundColor(ScanTheme.muted)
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
				(nil, "云鑫全能扫描（以下简称「本应用」）由云鑫提供。我们重视你的隐私，只会为扫描功能使用必要权限。"),
				("相机", "用于拍摄和扫描纸质文件、收据与笔记，以及实时识字、扫码。"),
				("相册", "用于从相册导入已有照片，以及把扫描图片保存到你的相册。PDF 和文本不会写入相册。"),
				("面容 ID", "可选。用于锁定资料库和单份扫描件。不开启也能正常使用。"),
				("定位", "可选。开启后会把拍摄地点记在扫描件上，仅供你自己查阅；不授权也能正常使用。"),
				("数据如何保存", "扫描件保存在本机，并可通过你自己的 iCloud 在设备间同步。我们不会把扫描内容上传到自己的服务器，也不会用于广告或出售。"),
				("联系我们", "如需了解或行使与个人信息相关的权利，请联系 \(AppBrand.supportEmail)。本政策随产品更新可能调整。继续使用本应用，即表示你了解上述说明。")
			] : [
				(nil, "Yunxin Scanner (“the App”) is provided by Yunxin. We only use permissions required for scanning."),
				("Camera", "Used to capture paper documents, receipts, and notes, and for live text or QR codes."),
				("Photos", "Used to import existing photos and to save scan images to your album. PDFs and text files are not saved to Photos."),
				("Face ID", "Optional. Used to lock the library or an individual scan. The App works without it."),
				("Location", "Optional. If enabled, the capture location is stored on the scan for your reference. The App works without this permission."),
				("How data is stored", "Scans stay on your device and may sync through your own iCloud. We do not upload scan contents to our servers, use them for advertising, or sell them."),
				("Contact", "To ask about personal information, contact \(AppBrand.supportEmail). This policy may be updated with the product. Continued use means you understand these terms.")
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
