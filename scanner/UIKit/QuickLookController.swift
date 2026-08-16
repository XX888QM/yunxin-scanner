//
//  QuickLookController.swift
//  云鑫全能扫描
//
//  Created by Slaven Radic on 2024-09-01.
//

import SwiftUI
import UIKit
import QuickLook

struct QuickLookView: View {
	@Environment(\.presentationMode) var presentationMode: Binding<PresentationMode>
	@State var scanCapture: ScanCapture
	
	var body: some View {
		ZStack(alignment: .top) {
			QuickLookController(scanCapture: scanCapture)
				.navigationBarHidden(true)
				.ignoresSafeArea(edges: .all)
			
			HStack {

				buttonBack
				Spacer()
			}
			.padding(.horizontal)
			.padding(.top, 6)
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
	}
	
}

struct QuickLookController: UIViewControllerRepresentable {
	
	var scanCapture: ScanCapture
	
	func makeUIViewController(context: Context) -> UINavigationController {
		let controller = QLPreviewController()
		controller.dataSource = context.coordinator
		controller.delegate = context.coordinator
		controller.setEditing(true, animated: true)
		let navigationController = UINavigationController(rootViewController: controller)
		return navigationController
	}
	
	func updateUIViewController(_ uiViewController: UINavigationController, context: Context) {}
	
	func makeCoordinator() -> Coordinator {
		return Coordinator(parent: self)
	}
	
	class Coordinator: NSObject, QLPreviewControllerDelegate, QLPreviewControllerDataSource {
		
		let parent: QuickLookController
		
		init(parent: QuickLookController) {
			self.parent = parent
		}
		
		func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }
		
		func previewController(_ controller: QLPreviewController, editingModeFor previewItem: QLPreviewItem) -> QLPreviewItemEditingMode { .updateContents }
		
		func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem {
			let url = imageUrl
			if let data = parent.scanCapture.imageData {
				try? data.write(to: url, options: .atomic)
			}
			return ScanPreview(url: url, title: L10n.t("扫描件", "Scan"))
		}
		
		func previewController(_ controller: QLPreviewController, didUpdateContentsOf previewItem: QLPreviewItem) {
			applyEditedImage(from: imageUrl)
		}
		
		func previewController(_ controller: QLPreviewController, didSaveEditedCopyOf previewItem: QLPreviewItem, at modifiedContentsURL: URL) {
			applyEditedImage(from: modifiedContentsURL)
		}
		
		func applyEditedImage(from url: URL) {
			guard let imageData = try? Data(contentsOf: url), !imageData.isEmpty else { return }
			parent.scanCapture.imageData = imageData
			parent.scanCapture.parent?.lastUpdate = Date()
			parent.scanCapture.createThumbnail()
			if let context = parent.scanCapture.managedObjectContext {
				for item in parent.scanCapture.recognizedItemsArray {
					context.delete(item)
				}
			}
			ScanSave.context(PersistenceController.shared.container.viewContext)
			OcrQueue.shared.enqueue(capture: parent.scanCapture)
		}
		
		var imageUrl: URL {
			FileManager.default.temporaryDirectory.appendingPathComponent((parent.scanCapture.id?.uuidString ?? UUID().uuidString) + ".jpg")
		}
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
