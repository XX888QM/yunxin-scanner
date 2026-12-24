//
//  WidgetView.swift
//  ScannerWidgetExtension
//
//  Created by Slaven Radic on 2024-09-01.
//

import SwiftUI
import WidgetKit

struct ScannerWidgetEntryView: View {
	
	@Environment(\.widgetFamily) var widgetFamily

	var entry: Provider.Entry
	var viewState: ViewState
	
	var body: some View {
		switch widgetFamily {
		case .systemSmall:
			// Small home screen widget
			ZStack {
				buttonText(scaleBy: 2.5)
			}
			.widgetContainerBackground(DefaultBackgroundGradient)
		case .accessoryCircular:
			// Small circular lock screen widget
			ZStack {
				buttonText()
			}
			.widgetContainerBackground(Color.clear)
		default:
			ZStack {
			}
			.widgetContainerBackground(Color.clear)
		}
	}
	
	func buttonText(scaleBy: Double = 1) -> some View {
		ZStack {
			Text(caption)
				.font(.system(size: caption.count > 4 ? 10 * scaleBy : 15 * scaleBy))
				.bold()
			Image(systemName: "viewfinder")
				.font(.system(size: 42 * scaleBy))
		}
	}
	
	var caption: String {
		String(localized: "扫描")
	}
	
}

extension View {
	/// iOS 17 起小组件必须声明容器背景，否则在桌面和待机上会退回系统默认底色。
	@ViewBuilder
	func widgetContainerBackground(_ background: some ShapeStyle) -> some View {
		if #available(iOSApplicationExtension 17.0, *) {
			containerBackground(background, for: .widget)
		} else {
			self.background(background)
		}
	}
}

