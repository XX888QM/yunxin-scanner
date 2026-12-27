//
//  QuickLookController.swift
//  云鑫全能扫描
//
//  Created by Slaven Radic on 2024-09-01.
//

import SwiftUI
import UIKit
import QuickLook
import CoreData

struct QuickLookView: View {
	@Environment(\.presentationMode) var presentationMode: Binding<PresentationMode>
	@Environment(\.scenePhase) private var scenePhase
	@ObservedObject private var accessSession = ScanAccessSession.shared
	@State var scanCapture: ScanCapture
	let grant: ScanAccessGrant
	let isReadOnly: Bool

	init(scanCapture: ScanCapture, grant: ScanAccessGrant, isReadOnly: Bool = false) {
		_scanCapture = State(initialValue: scanCapture)
		self.grant = grant
		self.isReadOnly = isReadOnly
	}

	var hasCurrentAccess: Bool {
		guard let scan = scanCapture.parent else { return false }
		do {
			try accessSession.validate(grant, scans: [scan])
			return true
		} catch {
			return false
		}
	}

	var body: some View {
		Group {
			if hasCurrentAccess {
				ZStack(alignment: .top) {
					if isReadOnly, let image = scanCapture.image {
						GeometryReader { geometry in
							ScrollView(.vertical) {
								Image(uiImage: image).resizable().scaledToFit()
									.frame(width: geometry.size.width)
									.padding(.top, 48)
									.accessibilityLabel(L10n.t("扫描原图", "Original scan image"))
									.accessibilityIdentifier("scan.preview.original.image")
							}
							.accessibilityIdentifier("scan.preview.original.scroll")
						}
						.background(ScanTheme.canvas.ignoresSafeArea())
					} else {
						QuickLookController(scanCapture: scanCapture, grant: grant, isReadOnly: isReadOnly)
							.navigationBarHidden(true)
							.ignoresSafeArea(edges: .all)
					}
					HStack {
						buttonBack
						Spacer()
					}
					.padding(.horizontal)
					.padding(.top, 6)
				}
			} else {
				VStack(spacing: 12) {
					Text(L10n.t("资料库已锁定", "Library locked"))
					buttonBack
				}
			}
		}
		.onChange(of: accessSession.generation) { _ in
			if !hasCurrentAccess { presentationMode.wrappedValue.dismiss() }
		}
		.onChange(of: scenePhase) { phase in
			if phase == .background { presentationMode.wrappedValue.dismiss() }
		}
	}
	
	var buttonBack: some View {
		Button {
			presentationMode.wrappedValue.dismiss()
		} label: {
			HStack {
				Image(systemName: "chevron.left")
					.font(.title2)
				Text(L10n.t("返回", "Back"))
			}
		}
		.accessibilityIdentifier("scan.preview.back")
	}
	
}

@MainActor
struct QuickLookController: UIViewControllerRepresentable {
	
	var scanCapture: ScanCapture
	var grant: ScanAccessGrant
	var isReadOnly = false
	var accessSession: ScanAccessSession = .shared
	var ocrQueue: OcrQueue = .shared

	init(scanCapture: ScanCapture, grant: ScanAccessGrant, isReadOnly: Bool = false) {
		self.scanCapture = scanCapture
		self.grant = grant
		self.isReadOnly = isReadOnly
		self.accessSession = .shared
		self.ocrQueue = .shared
	}

	init(scanCapture: ScanCapture, grant: ScanAccessGrant, isReadOnly: Bool = false, accessSession: ScanAccessSession, ocrQueue: OcrQueue) {
		self.scanCapture = scanCapture
		self.grant = grant
		self.isReadOnly = isReadOnly
		self.accessSession = accessSession
		self.ocrQueue = ocrQueue
	}
	
	func makeUIViewController(context: Context) -> UINavigationController {
		let controller = QLPreviewController()
		controller.dataSource = context.coordinator
		controller.delegate = context.coordinator
		controller.setEditing(!isReadOnly, animated: true)
		let navigationController = UINavigationController(rootViewController: controller)
		return navigationController
	}

	static func dismantleUIViewController(_ uiViewController: UINavigationController, coordinator: Coordinator) {
		coordinator.cleanup()
	}
	
	func updateUIViewController(_ uiViewController: UINavigationController, context: Context) {
		if !context.coordinator.hasCurrentAccess {
			(uiViewController.topViewController as? QLPreviewController)?.reloadData()
		}
	}
	
	func makeCoordinator() -> Coordinator {
		return Coordinator(parent: self)
	}
	
	class Coordinator: NSObject, @preconcurrency QLPreviewControllerDelegate, QLPreviewControllerDataSource {
		private struct PreviewBaseline: Equatable {
			let objectID: NSManagedObjectID
			let pageID: UUID
			var contentRevision: Int32
			var imageRevision: Int32
		}
		private struct PendingEdit {
			let data: Data
			let image: UIImage
			let baseline: PreviewBaseline
		}
		
		let parent: QuickLookController
		private let accessSession: ScanAccessSession
		private let ocrQueue: OcrQueue
		private let ownedPreviewURL: URL
		private var lastAcceptedEditData: Data?
		private var previewBaseline: PreviewBaseline?
		private var previewMaterialized = false
		private var pendingEdit: PendingEdit?
		private var pendingOCRRevision: PreviewBaseline?
		private var ocrObserver: NSObjectProtocol?

		init(parent: QuickLookController) {
			self.parent = parent
			self.accessSession = parent.accessSession
			self.ocrQueue = parent.ocrQueue
			self.ownedPreviewURL = FileManager.default.temporaryDirectory.appendingPathComponent("scan-preview-\(UUID().uuidString).jpg")
			super.init()
			if let scanID = parent.scanCapture.parent?.objectID {
				self.ocrObserver = NotificationCenter.default.addObserver(forName: .scanOcrDidFinish, object: scanID, queue: .main) { [weak self] _ in
					self?.acceptCompletedOCRRevisionIfCurrent()
				}
			}
		}
		
		func numberOfPreviewItems(in controller: QLPreviewController) -> Int { hasCurrentAccess ? 1 : 0 }
		
		func previewController(_ controller: QLPreviewController, editingModeFor previewItem: QLPreviewItem) -> QLPreviewItemEditingMode {
			canEdit ? .createCopy : .disabled
		}
		
		func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem {
			let title = L10n.t("扫描件", "Scan")
			guard hasCurrentAccess else { removeOwnedPreviewFile(); return ScanPreview(url: nil, title: title) }
			if previewMaterialized {
				guard FileManager.default.fileExists(atPath: ownedPreviewURL.path) else { return ScanPreview(url: nil, title: title) }
				return ScanPreview(url: ownedPreviewURL, title: title)
			}
			let capture = parent.scanCapture
			guard let pageID = capture.id, let image = capture.image,
				let data = image.resizeToWidth(min(2400, image.size.width)).jpegData(compressionQuality: 0.85) else {
				removeOwnedPreviewFile()
				return ScanPreview(url: nil, title: title)
			}
			let baseline = PreviewBaseline(objectID: capture.objectID, pageID: pageID, contentRevision: capture.contentRevision, imageRevision: capture.imageRevision)
			do {
				try writeProtectedPreview(data)
				guard hasCurrentAccess, capture.objectID == baseline.objectID, capture.id == baseline.pageID else {
					removeOwnedPreviewFile()
					return ScanPreview(url: nil, title: title)
				}
				previewBaseline = baseline
				previewMaterialized = true
				return ScanPreview(url: ownedPreviewURL, title: title)
			} catch {
				removeOwnedPreviewFile()
				return ScanPreview(url: nil, title: title)
			}
		}
		
		func previewController(_ controller: QLPreviewController, didUpdateContentsOf previewItem: QLPreviewItem) {
			guard canEdit else { return }
			applyEditedImage(from: imageUrl, presentingFrom: controller)
		}
		
		func previewController(_ controller: QLPreviewController, didSaveEditedCopyOf previewItem: QLPreviewItem, at modifiedContentsURL: URL) {
			guard canEdit else { return }
			applyEditedImage(from: modifiedContentsURL, presentingFrom: controller)
		}

		func applyEditedImage(from url: URL, presentingFrom controller: QLPreviewController) {
			guard canEdit, let baseline = previewBaseline, currentPageMatches(baseline) else { return }
			guard let imageData = try? Data(contentsOf: url), !imageData.isEmpty else { return }
			guard imageData != lastAcceptedEditData, let image = UIImage(data: imageData) else { return }
			guard pendingEdit?.data != imageData else { return }
			if parent.scanCapture.recognizedItemsArray.contains(where: { $0.correctedText != nil || $0.isSuppressed }) {
				pendingEdit = PendingEdit(data: imageData, image: image, baseline: baseline)
				let alert = UIAlertController(
					title: L10n.t("替换页面并重新识别？", "Replace page and recognize again?"),
					message: L10n.t("此页包含手工修订或隐藏的识别结果。继续后会以新页面的识别结果替换这些修订。", "This page has corrected or hidden OCR. Continuing replaces those edits with results from the new image."),
					preferredStyle: .alert
				)
				alert.addAction(UIAlertAction(title: L10n.t("取消", "Cancel"), style: .cancel) { [weak self, weak controller] _ in
					self?.pendingEdit = nil
					controller?.refreshCurrentPreviewItem()
				})
				alert.addAction(UIAlertAction(title: L10n.t("继续", "Continue"), style: .destructive) { [weak self, weak controller] _ in
					self?.confirmPendingEdit()
					controller?.refreshCurrentPreviewItem()
				})
				controller.present(alert, animated: true)
				return
			}
			persistEditedImage(image, data: imageData, baseline: baseline)
			controller.refreshCurrentPreviewItem()
		}

		func confirmPendingEdit() {
			guard let pending = pendingEdit else { return }
			pendingEdit = nil
			persistEditedImage(pending.image, data: pending.data, baseline: pending.baseline)
		}

		private func persistEditedImage(_ image: UIImage, data imageData: Data, baseline: PreviewBaseline) {
			guard canEdit, previewBaseline == baseline, currentPageMatches(baseline), baseline.contentRevision < Int32.max, baseline.imageRevision < Int32.max else { return }
			do {
				try ScanImport.replace(parent.scanCapture, with: image, grant: parent.grant, access: accessSession, expectedContentRevision: baseline.contentRevision)
				let acceptedBaseline = PreviewBaseline(objectID: baseline.objectID, pageID: baseline.pageID, contentRevision: baseline.contentRevision + 1, imageRevision: baseline.imageRevision + 1)
				guard currentPageMatches(acceptedBaseline) else { return }
				previewBaseline = acceptedBaseline
				pendingOCRRevision = acceptedBaseline
				lastAcceptedEditData = imageData
				do { try writeProtectedPreview(imageData) }
				catch { removeOwnedPreviewFile() }
				ocrQueue.enqueue(capture: parent.scanCapture, access: accessSession, grant: parent.grant)
			} catch {
				AppState.shared.presentError(.cameraFailed(error.localizedDescription))
			}
		}
		
		var imageUrl: URL { ownedPreviewURL }

		func cleanup() {
			if let ocrObserver { NotificationCenter.default.removeObserver(ocrObserver) }
			ocrObserver = nil
			pendingOCRRevision = nil
			pendingEdit = nil
			previewBaseline = nil
			previewMaterialized = false
			lastAcceptedEditData = nil
			removeOwnedPreviewFile()
		}

		private func removeOwnedPreviewFile() {
			try? FileManager.default.removeItem(at: ownedPreviewURL)
			previewMaterialized = false
			previewBaseline = nil
		}

		private func writeProtectedPreview(_ data: Data) throws {
			try data.write(to: ownedPreviewURL, options: .atomic)
			try FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: ownedPreviewURL.path)
		}

		private func currentPageMatches(_ baseline: PreviewBaseline) -> Bool {
			let capture = parent.scanCapture
			return capture.objectID == baseline.objectID && capture.id == baseline.pageID
				&& capture.contentRevision == baseline.contentRevision && capture.imageRevision == baseline.imageRevision
		}

		private func acceptCompletedOCRRevisionIfCurrent() {
			guard let completed = pendingOCRRevision else { return }
			pendingOCRRevision = nil
			guard completed.contentRevision < Int32.max,
				parent.scanCapture.objectID == completed.objectID,
				parent.scanCapture.id == completed.pageID,
				parent.scanCapture.imageRevision == completed.imageRevision,
				parent.scanCapture.ocrRevision == completed.imageRevision,
				parent.scanCapture.contentRevision == completed.contentRevision + 1 else { return }
			previewBaseline = PreviewBaseline(objectID: completed.objectID, pageID: completed.pageID, contentRevision: completed.contentRevision + 1, imageRevision: completed.imageRevision)
		}

		var hasCurrentAccess: Bool {
			guard !parent.scanCapture.isDeleted, parent.scanCapture.deletedAt == nil,
			      let scan = parent.scanCapture.parent else { return false }
			do {
				try accessSession.validate(parent.grant, scans: [scan])
				return true
			} catch {
				return false
			}
		}

		var canEdit: Bool { !parent.isReadOnly && hasCurrentAccess }
	}
}

class ScanPreview: NSObject, QLPreviewItem {
	
	var previewItemURL: URL?
	var previewItemTitle: String?
	
	init(url: URL?, title: String?) {
		previewItemURL = url
		previewItemTitle = title
	}
}
