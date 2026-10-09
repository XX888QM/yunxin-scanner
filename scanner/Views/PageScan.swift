//
//  PageScan.swift
//  云鑫全能扫描
//

import SwiftUI

struct PageScan: View {
	@ObservedObject private var navigationManager = NavigationManager.shared
	
	var body: some View {
		ZStack {
			ScanTheme.canvas.ignoresSafeArea()
			VStack(spacing: 16) {
				Text(L10n.t("正在打开相机…", "Opening the camera…"))
					.font(.system(size: 16))
					.foregroundColor(ScanTheme.muted)
				Button {
					CameraScanViewModel.shared.cancelPresentation()
				} label: {
					Text(L10n.t("返回", "Back"))
						.font(.system(size: 16, weight: .semibold))
						.foregroundColor(ScanTheme.ink)
						.frame(minHeight: 48)
						.padding(.horizontal, 24)
						.background(ScanTheme.well, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
				}
				.buttonStyle(SettingsPressStyle())
			}
		}
		.onAppear {
			CameraScanViewModel.shared.present(.create(AppState.shared.pendingCategory, packageOperation: nil, onSaved: nil, onCancelled: nil))
		}
		.onChange(of: navigationManager.scanRequestID) { _ in
			CameraScanViewModel.shared.present(.create(AppState.shared.pendingCategory, packageOperation: nil, onSaved: nil, onCancelled: nil))
		}
	}
}
