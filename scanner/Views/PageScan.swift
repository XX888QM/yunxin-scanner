//
//  PageScan.swift
//  云鑫全能扫描
//

import SwiftUI

struct PageScan: View {
	@ObservedObject private var navigationManager = NavigationManager.shared
	@State private var didRequestCamera = false
	
	var body: some View {
		ZStack {
			ScanTheme.canvas.ignoresSafeArea()
			VStack(spacing: 16) {
				Text(L10n.t("正在打开相机…", "Opening the camera…"))
					.font(.system(size: 16))
					.foregroundColor(ScanTheme.muted)
				Button {
					CameraScanViewModel.shared.cancelClassicPresentation()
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
			guard !didRequestCamera else { return }
			requestCamera()
		}
		.onChange(of: navigationManager.scanRequestID) { _ in
			requestCamera()
		}
	}

	private func requestCamera() {
		guard AppState.shared.viewState == .Page else { return }
		didRequestCamera = true
		if !CameraScanViewModel.shared.present(.create(AppState.shared.pendingCategory, packageOperation: nil, onSaved: nil, onCancelled: nil)) {
			AppState.shared.finishScanning(open: nil)
		}
	}
}
