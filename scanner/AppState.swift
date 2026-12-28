//
//  AppState.swift
//  云鑫全能扫描
//
//  Created by Slaven Radic on 2024-09-01.
//

import Foundation
import AppIntents
import CoreData
import StoreKit
import SwiftUI
import UIKit

enum AppBrand {
	static var displayName: String { L10n.t("云鑫全能扫描", "Yunxin Scanner") }
	static let supportEmail = "yunxin@yunxinzc.com"
	static let urlScheme = "yunxinscanner"
	static let scanDeepLink = URL(string: "yunxinscanner://scan/classic")!

	static var supportMailURL: URL {
		var components = URLComponents()
		components.scheme = "mailto"
		components.path = supportEmail
		components.queryItems = [
			URLQueryItem(name: "subject", value: L10n.t("\(displayName) 使用帮助", "\(displayName) Help")),
			URLQueryItem(name: "body", value: L10n.t("\n\n\n----------\n请在此分割线上方写下你的问题。", "\n\n\n----------\nPlease write your question above this line."))
		]
		return components.url ?? URL(string: "mailto:\(supportEmail)")!
	}
	
	static var legalEffectiveDate: String { L10n.t("2026年8月16日", "August 16, 2026") }
	
	static var versionText: String {
		let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
		return L10n.t("版本 \(version)", "Version \(version)")
	}
}

enum AppLanguage: String, CaseIterable, Identifiable {
	case system
	case zhHans
	case en
	
	var id: String { rawValue }
	
	var title: String {
		switch self {
		case .system: return L10n.t("跟随系统", "System")
		case .zhHans: return "简体中文"
		case .en: return "English"
		}
	}
}

#if DEBUG && targetEnvironment(simulator) && !WIDGET
enum ScannerUITestFixture: String {
	case empty, export, exportVariants, exportCancellation, pages, identity, search, packages, packagePhotos, receipts, taskRecovery, corruptTaskRecovery, cameraBusy, ocrRecovery, ocrRevisionRace, ocrCancellation, quality, libraryTools, bulkArchive, appLock
}

final class ScannerOCRRevisionRaceGate: ObservableObject {
	static let shared = ScannerOCRRevisionRaceGate()
	@Published private(set) var isWaiting = false
	private let condition = NSCondition()
	private var released = false

	private init() {}

	var isEnabled: Bool {
		if case .test(let run) = ScannerUITestLaunch.configuration { return run.fixture == .ocrRevisionRace }
		return false
	}

	func waitForRelease() -> Bool {
		guard isEnabled else { return true }
		condition.lock()
		released = false
		condition.unlock()
		DispatchQueue.main.async { self.isWaiting = true }
		condition.lock()
		let deadline = Date().addingTimeInterval(300)
		while !released && condition.wait(until: deadline) { }
		let didRelease = released
		condition.unlock()
		DispatchQueue.main.async { self.isWaiting = false }
		return didRelease
	}

	func release() {
		condition.lock()
		released = true
		condition.signal()
		condition.unlock()
	}
}

enum ScannerUITestHold {
	static func isActive(_ fixture: ScannerUITestFixture, in configuration: ScannerUITestLaunch.Configuration = ScannerUITestLaunch.configuration) -> Bool {
		if case .test(let run) = configuration { return run.fixture == fixture }
		return false
	}

	static func untilCancelled(_ fixture: ScannerUITestFixture, in configuration: ScannerUITestLaunch.Configuration = ScannerUITestLaunch.configuration, timeout: TimeInterval = 300) async throws {
		guard isActive(fixture, in: configuration) else { return }
		let deadline = Date().addingTimeInterval(timeout)
		while Date() < deadline { try await Task.sleep(nanoseconds: 50_000_000) }
	}

	static func whileCurrent(_ fixture: ScannerUITestFixture, in configuration: ScannerUITestLaunch.Configuration = ScannerUITestLaunch.configuration, timeout: TimeInterval = 300, _ isCurrent: () -> Bool) {
		guard isActive(fixture, in: configuration) else { return }
		let deadline = Date().addingTimeInterval(timeout)
		while isCurrent(), Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
	}
}

struct ScannerUITestRun: Equatable {
	let id: UUID
	let fixture: ScannerUITestFixture

	var rootURL: URL {
		FileManager.default.temporaryDirectory
			.appendingPathComponent("com.yunxin.scanner.ui-test-runs", isDirectory: true)
			.appendingPathComponent(id.uuidString, isDirectory: true)
	}

	var storeURL: URL { rootURL.appendingPathComponent("Scanner.sqlite") }
	var taskRootURL: URL { rootURL.appendingPathComponent("ImportTasks", isDirectory: true) }
	var defaultsSuiteName: String { "com.yunxin.scanner.uitest.\(id.uuidString)" }
}

enum ScannerUITestLaunch {
	enum Configuration: Equatable {
		case standard
		case test(ScannerUITestRun)
		case invalid
	}

	static let configuration = parse(
		ProcessInfo.processInfo.arguments,
		xcodeSessionIdentifier: ProcessInfo.processInfo.environment["XCTestSessionIdentifier"]
	)

	static func parse(_ arguments: [String], xcodeSessionIdentifier: String? = nil) -> Configuration {
		guard arguments.contains(where: { $0.hasPrefix("--scanner-ui-test") }) else { return .standard }
		var runValue: String?
		var usesXcodeSession = false
		var fixtureValue: String?
		var index = 0
		while index < arguments.count {
			switch arguments[index] {
			case "--scanner-ui-test-run":
				guard runValue == nil, !usesXcodeSession, arguments.indices.contains(index + 1),
					!arguments[index + 1].hasPrefix("--scanner-ui-test") else { return .invalid }
				runValue = arguments[index + 1]
				index += 2
			case "--scanner-ui-test-session":
				guard !usesXcodeSession, runValue == nil else { return .invalid }
				usesXcodeSession = true
				index += 1
			case "--scanner-ui-test-fixture":
				guard fixtureValue == nil, arguments.indices.contains(index + 1),
					!arguments[index + 1].hasPrefix("--scanner-ui-test") else { return .invalid }
				fixtureValue = arguments[index + 1]
				index += 2
			default:
				guard !arguments[index].hasPrefix("--scanner-ui-test") else { return .invalid }
				index += 1
			}
		}
		guard let fixtureValue, let fixture = ScannerUITestFixture(rawValue: fixtureValue) else { return .invalid }
		let id: UUID
		if usesXcodeSession {
			guard let xcodeSessionIdentifier, let sessionID = UUID(uuidString: xcodeSessionIdentifier) else { return .invalid }
			id = sessionID
		} else {
			guard let runValue, let runID = UUID(uuidString: runValue) else { return .invalid }
			id = runID
		}
		return .test(ScannerUITestRun(id: id, fixture: fixture))
	}
}
#endif

enum ScannerSettingsDefaults {
	static var store: UserDefaults {
		#if DEBUG && targetEnvironment(simulator) && !WIDGET
		store(for: ScannerUITestLaunch.configuration)
		#else
		.standard
		#endif
	}

	#if DEBUG && targetEnvironment(simulator) && !WIDGET
	static func store(for configuration: ScannerUITestLaunch.Configuration) -> UserDefaults {
		switch configuration {
		case .standard:
			return .standard
		case .test(let run):
			return suite(named: run.defaultsSuiteName)
		case .invalid:
			return suite(named: "com.yunxin.scanner.invalid-uitest-arguments")
		}
	}

	private static func suite(named name: String) -> UserDefaults {
		guard let defaults = UserDefaults(suiteName: name) else {
			preconditionFailure("Could not create isolated scanner settings suite")
		}
		return defaults
	}
	#endif
}

final class SettingsStore: ObservableObject {
	static let shared = SettingsStore()
	
	@AppStorage("appLanguage", store: ScannerSettingsDefaults.store) var languageRaw: String = AppLanguage.system.rawValue
	@AppStorage("privacyAccepted", store: ScannerSettingsDefaults.store) var privacyAccepted: Bool = false
	@AppStorage("faceIDLockApp", store: ScannerSettingsDefaults.store) var faceIDLockApp: Bool = false
	@AppStorage("lastExportQuality", store: ScannerSettingsDefaults.store) var lastExportQuality: String = ScanExportQuality.standard.rawValue
	@AppStorage("lastExportFilter", store: ScannerSettingsDefaults.store) var lastExportFilter: String = ScanExportFilter.color.rawValue
	@AppStorage("lastExportKind", store: ScannerSettingsDefaults.store) var lastExportKind: String = "pdf"
	@AppStorage("lastExportPaper", store: ScannerSettingsDefaults.store) var lastExportPaper: String = ScanExportPaper.original.rawValue
	@AppStorage("lastExportTargetBytes", store: ScannerSettingsDefaults.store) var lastExportTargetBytes = 0
	@AppStorage("scanExportPresetsJSON", store: ScannerSettingsDefaults.store) var scanExportPresetsJSON = "[]"
	
	var language: AppLanguage {
		get { AppLanguage(rawValue: languageRaw) ?? .system }
		set {
			languageRaw = newValue.rawValue
			objectWillChange.send()
		}
	}
	
	var usesChinese: Bool {
		switch language {
		case .zhHans:
			return true
		case .en:
			return false
		case .system:
			return Locale.preferredLanguages.first?.hasPrefix("zh") ?? true
		}
	}
	
	var locale: Locale {
		switch language {
		case .system:
			return .current
		case .zhHans:
			return Locale(identifier: "zh_Hans_CN")
		case .en:
			return Locale(identifier: "en_US")
		}
	}
}

enum L10n {
	static func t(_ zh: String, _ en: String) -> String {
		SettingsStore.shared.usesChinese ? zh : en
	}

	static func count(_ value: Int, _ noun: String) -> String {
		value == 1 ? "1 \(noun)" : "\(value) \(noun)s"
	}
}

enum ViewState: String {
	case Home, Page, About
}

extension ViewState: AppEnum {
	static var typeDisplayRepresentation: TypeDisplayRepresentation = "扫描模式"

	static var caseDisplayRepresentations: [ViewState: DisplayRepresentation] = [
		.Home: "扫描列表",
		.Page: "立即扫描",
		.About: "关于云鑫全能扫描",
	]
}

class AppState: ObservableObject {
	
	public static let shared = AppState()
	
	@Published var viewState = ViewState.Home
	
	@AppStorage("lastReviewPrompt", store: ScannerSettingsDefaults.store) private var lastReviewPromptStamp: Double = Date().addingTimeInterval(-365 * 24 * 60 * 60).timeIntervalSince1970
	
	private var lastReviewPrompt: Date {
		get { Date(timeIntervalSince1970: lastReviewPromptStamp) }
		set { lastReviewPromptStamp = newValue.timeIntervalSince1970 }
	}

	private struct OpenScanRoute {
		let scan: Scan
		#if !WIDGET
		var ocrRecovery: ScanOCRRecoveryIntent? = nil
		#endif
	}

	@Published private var openScanRoute: OpenScanRoute?
	var openScan: Scan? {
		get { openScanRoute?.scan }
		set { openScanRoute = newValue.map { OpenScanRoute(scan: $0) } }
	}

	#if !WIDGET
	@Published var pendingExportTask: ScanTaskCheckpoint?

	func openOCRRecovery(_ intent: ScanOCRRecoveryIntent, scan: Scan) {
		guard intent.matches(scan) else { return }
		openScanRoute = OpenScanRoute(scan: scan, ocrRecovery: intent)
	}

	func pendingOCRRecovery(for scan: Scan) -> ScanOCRRecoveryIntent? {
		guard let intent = openScanRoute?.ocrRecovery, intent.matches(scan) else { return nil }
		return intent
	}

	func discardOCRRecovery(_ intent: ScanOCRRecoveryIntent) {
		guard openScanRoute?.ocrRecovery?.id == intent.id else { return }
		openScanRoute?.ocrRecovery = nil
	}
	#endif
	@Published var userError: ScanUserError?
	@Published var interruptedSaveMessage: String?
	@Published var pendingCategory: ScanCategory = .office
	@Published var libraryUnlocked: Bool = !ScannerSettingsDefaults.store.bool(forKey: "faceIDLockApp")

	@MainActor func lockLibrary() {
		libraryUnlocked = false
	}
	
	
	@AppStorage("completedScanCount", store: ScannerSettingsDefaults.store) private var completedScanCount: Int = 0
	
	/// 攒够一定使用量、且距上次询问超过 120 天才提示评分，避免连扫几份就被反复打断。
	func requestReviewIfNecessary() {
		completedScanCount += 1
		let daysBetweenReviews = 120.0
		guard completedScanCount >= 5,
			  lastReviewPrompt.addingTimeInterval(daysBetweenReviews * 24 * 60 * 60) < Date() else { return }
		DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
			self.lastReviewPrompt = Date()
			self.requestReview()
		}
	}
	
	func presentError(_ error: ScanUserError) {
		DispatchQueue.main.async {
			self.userError = error
		}
	}
	
	func finishScanning(open scan: Scan?) {
		DispatchQueue.main.async {
			#if !WIDGET
			NavigationManager.shared.requestedClassicScan = false
			#endif
			self.viewState = .Home
			self.openScan = scan
		}
	}
	
	func requestReview() {
		#if !os(xrOS) && !WIDGET
		guard let scene = UIApplication.shared.connectedScenes
			.first(where: { $0.activationState == .foregroundActive }) as? UIWindowScene else {
			return
		}
		SKStoreReviewController.requestReview(in: scene)
		#endif
	}
}
