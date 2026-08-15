//
//  ScannerWidget.swift
//  ScannerWidget
//
//  Created by Slaven Radic on 2024-09-01.
//


import WidgetKit
import SwiftUI
import Intents
import CoreData

@main
struct ScannerWidgetBundle: WidgetBundle {

	// MARK: - View
	@WidgetBundleBuilder
	var body: some Widget {
		ClassicScanWidget()
	}
}

struct ClassicScanWidget: Widget {
	let persistenceController = PersistenceController.shared
	let kind: String = "ClassicScannerWidget"
	
	var body: some WidgetConfiguration {
		IntentConfiguration(kind: kind, intent: ConfigurationIntent.self, provider: Provider(context: PersistenceController.shared.container.viewContext)) { entry in
			ScannerWidgetEntryView(entry: entry, viewState: .Page)
				.environment(\.managedObjectContext, persistenceController.container.viewContext)
				.widgetURL(AppBrand.scanDeepLink)
		}
		.configurationDisplayName("文档扫描")
		.description("云鑫全能扫描小组件，一键开始扫描")
		.supportedFamilies([.systemSmall, .accessoryCircular])
	}
}
