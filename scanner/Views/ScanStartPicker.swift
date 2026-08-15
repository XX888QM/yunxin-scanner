//
//  ScanStartPicker.swift
//  云鑫全能扫描
//
//  Created by Slaven Radic on 2024-09-01.
//

import SwiftUI

struct ScanStartPicker: View {
	@ObservedObject private var settings = SettingsStore.shared
	
	var body: some View {
		Button { startScan() } label: {
			HStack(spacing: 10) {
				Image(systemName: "doc.viewfinder")
					.font(.system(size: 20, weight: .semibold))
				Text(L10n.t("扫描", "Scan"))
					.font(.system(size: 18, weight: .semibold))
			}
			.foregroundColor(ScanTheme.onCta)
			.frame(maxWidth: .infinity)
			.frame(height: 56)
			.background(ScanTheme.cta, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
			.shadow(color: ScanTheme.ink.opacity(0.18), radius: 16, x: 0, y: 8)
		}
		.accessibilityLabel(L10n.t("开始扫描", "Start Scan"))
	}
	
	func startScan() {
		withAnimation(.easeInOut) {
			AppState.shared.viewState = .Page
		}
	}
}

struct ScanStartPicker_Previews: PreviewProvider {
	static var previews: some View {
		ScanStartPicker()
			.padding()
	}
}
