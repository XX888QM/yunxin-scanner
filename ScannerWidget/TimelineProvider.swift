//
//  TimelineProvider.swift
//  ScannerWidgetExtension
//

import WidgetKit
import Intents
import SwiftUI

/// 小组件只是一个「开始扫描」的入口，不读取扫描件数据。
/// 之前它在没有 App Group 的情况下拉起 NSPersistentCloudKitContainer，
/// 打开的其实是 extension 沙盒里的一个空库，既没用又有崩溃风险。
struct Provider: IntentTimelineProvider {
	
	func placeholder(in context: Context) -> ScanArrayEntry {
		createEntry()
	}
	
	func getSnapshot(for configuration: ConfigurationIntent, in context: Context, completion: @escaping (ScanArrayEntry) -> ()) {
		completion(createEntry(configuration: configuration))
	}
	
	func getTimeline(for configuration: ConfigurationIntent, in context: Context, completion: @escaping (Timeline<ScanArrayEntry>) -> ()) {
		// 内容是静态的，用 .never 以免反复请求刷新耗尽预算被系统限流。
		completion(Timeline(entries: [createEntry(configuration: configuration)], policy: .never))
	}
	
	func createEntry(configuration: ConfigurationIntent? = nil) -> ScanArrayEntry {
		ScanArrayEntry(
			date: Date(),
			configuration: configuration ?? ConfigurationIntent(),
			entries: [ScanEntry(title: "")]
		)
	}
}
