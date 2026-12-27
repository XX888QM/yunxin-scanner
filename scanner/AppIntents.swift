//
//  AppIntents.swift
//  云鑫全能扫描
//
//  Created by Slaven Radic on 2024-09-01.
//

import Foundation
import AppIntents
import SwiftUI

struct ClassicScanIntent: AppIntent {
	static var title: LocalizedStringResource = "扫描文档"
	static var description = IntentDescription("用云鑫全能扫描拍摄一份文档")
	static var openAppWhenRun: Bool = true

	@MainActor
	func perform() async throws -> some IntentResult & ProvidesDialog {
		guard NavigationManager.shared.openClassic() else {
			return .result(dialog: "请先在云鑫全能扫描中阅读并同意隐私政策和用户协议。")
		}
		return .result(dialog: "好的，开始扫描。")
	}
}

struct OpenAppIntent: AppIntent {
	static var title: LocalizedStringResource = "打开云鑫全能扫描"
	static var description = IntentDescription("打开云鑫全能扫描")
	static var openAppWhenRun: Bool = true

	@MainActor
	func perform() async throws -> some IntentResult & ProvidesDialog {
		guard NavigationManager.shared.openApp() else {
			return .result(dialog: "请先在云鑫全能扫描中阅读并同意隐私政策和用户协议。")
		}
		return .result(dialog: "好的，正在打开云鑫全能扫描。")
	}
}

struct ScannerShortcuts: AppShortcutsProvider {
	static var appShortcuts: [AppShortcut] {
		
		AppShortcut(intent: OpenAppIntent(), phrases: ["\(.applicationName)"], systemImageName: "viewfinder")
		AppShortcut(intent: ClassicScanIntent(), phrases: ["用\(.applicationName)拍文档", "用\(.applicationName)扫描"], systemImageName: "doc.viewfinder")
	}
}
