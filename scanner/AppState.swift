//
//  AppState.swift
//  云鑫全能扫描
//
//  Created by Slaven Radic on 2024-09-01.
//

import Foundation
import AppIntents
import CoreData
import AVFoundation
import CoreLocation
#if canImport(CoreLocationUI)
import CoreLocationUI
#endif
import StoreKit
import SwiftUI
import UIKit

enum AppBrand {
	static let displayName = "云鑫全能扫描"
	static let supportEmail = "yunxin@yunxinzc.com"
	static let urlScheme = "yunxinscanner"
	static let scanDeepLink = URL(string: "yunxinscanner://scan/classic")!

	static var supportMailURL: URL {
		var components = URLComponents()
		components.scheme = "mailto"
		components.path = supportEmail
		components.queryItems = [
			URLQueryItem(name: "subject", value: "\(displayName) 使用帮助"),
			URLQueryItem(name: "body", value: "\n\n\n----------\n请在此分割线上方写下你的问题。")
		]
		return components.url ?? URL(string: "mailto:\(supportEmail)")!
	}
	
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

final class SettingsStore: ObservableObject {
	static let shared = SettingsStore()
	
	@AppStorage("appLanguage") var languageRaw: String = AppLanguage.system.rawValue
	@AppStorage("faceIDLockApp") var faceIDLockApp: Bool = false
	@AppStorage("lastExportQuality") var lastExportQuality: String = ScanExportQuality.standard.rawValue
	@AppStorage("lastExportFilter") var lastExportFilter: String = ScanExportFilter.color.rawValue
	@AppStorage("lastExportKind") var lastExportKind: String = "pdf"
	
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
}

enum L10n {
	static func t(_ zh: String, _ en: String) -> String {
		SettingsStore.shared.usesChinese ? zh : en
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
	var locationManager = LocationManager()
	
	@Published var viewState = ViewState.Home {
		didSet {
			stopSpeaking()
		}
	}
	
	@AppStorage("lastReviewPrompt") private var lastReviewPromptStamp: Double = Date().addingTimeInterval(-365 * 24 * 60 * 60).timeIntervalSince1970
	
	private var lastReviewPrompt: Date {
		get { Date(timeIntervalSince1970: lastReviewPromptStamp) }
		set { lastReviewPromptStamp = newValue.timeIntervalSince1970 }
	}

	@Published var openScan: Scan?
	@Published var openRecognizedItem: ScanRecognizedItem?
	@Published var userError: ScanUserError?
	@Published var pendingCategory: ScanCategory = .office
	@Published var libraryUnlocked: Bool = !UserDefaults.standard.bool(forKey: "faceIDLockApp")
	
	private let speechSynthesizer = AVSpeechSynthesizer()
	
	var lastScanIndex: Int {
		
		let request = Scan.fetchRequest()
		request.predicate = NSPredicate(format: "deletedAt == nil")
		do {
			let scans = try PersistenceController.shared.container.viewContext.fetch(request)
			return scans.count - 1
		} catch {
			print("Fetch failed")
		}
		
		return 0
	}
	
	func speak(text: String?) {
		guard let text = text else { return }
		
		if speechSynthesizer.isSpeaking {
			speechSynthesizer.stopSpeaking(at: .immediate)
		}
		let utterance = AVSpeechUtterance(string: text)
		utterance.voice = AVSpeechSynthesisVoice(language: SettingsStore.shared.usesChinese ? "zh-CN" : "en-US")

		speechSynthesizer.speak(utterance)
	}
	
	var isSpeaking: Bool {
		return speechSynthesizer.isSpeaking
	}
	
	func stopSpeaking() {
		if speechSynthesizer.isSpeaking {
			speechSynthesizer.stopSpeaking(at: .word)
		}
	}
	
	func requestReviewIfNecessary() {
		let minutesBetweenReviews = 10.0
		if lastReviewPrompt.addingTimeInterval(TimeInterval(minutesBetweenReviews*60)) < Date() {
			DispatchQueue.main.asyncAfter(deadline: .now() + 9) {
				self.lastReviewPrompt = Date()
				self.requestReview()
			}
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


class LocationManager: NSObject, ObservableObject, CLLocationManagerDelegate {
	let manager = CLLocationManager()

	@Published var location: CLLocationCoordinate2D?
	private var locations: [CLLocation] = [CLLocation]()

	override init() {
		super.init()
		manager.delegate = self
	}

	func requestLocation() {
		manager.requestWhenInUseAuthorization()
		locationManager(manager, didUpdateLocations: locations)
	}
	
	func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
		location = locations.first?.coordinate
	}
	
	var myLocation: CLLocation? {
		return manager.location
	}
}
