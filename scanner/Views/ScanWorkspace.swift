//
//  ScanWorkspace.swift
//  云鑫全能扫描
//

import CoreData
import SwiftUI
import UniformTypeIdentifiers
import VisionKit

struct ScanDetailView: View {
	@Environment(\.managedObjectContext) private var viewContext
	@Environment(\.presentationMode) private var presentationMode
	@ObservedObject var scan: Scan
	@ObservedObject private var ocr = OcrQueue.shared
	
	@State private var titleValue = ""
	@State private var showExport = false
	@State private var showDeleteConfirm = false
	@State private var showReceipt = false
	@State private var revealed = false
	@State private var watermarkDraft = ""
	
	var body: some View {
		Group {
			if scan.locked && !revealed {
				VStack(spacing: 14) {
					ProgressView()
					Text(L10n.t("正在验证…", "Authenticating…"))
						.font(.system(size: 15))
						.foregroundColor(ScanTheme.muted)
				}
				.frame(maxWidth: .infinity, maxHeight: .infinity)
				.background(ScanTheme.canvas.ignoresSafeArea())
			} else {
				detailScroll
			}
		}
		.navigationBarTitleDisplayMode(.inline)
		.navigationTitle(L10n.t("扫描件", "Scan"))
		.toolbar {
			ToolbarItem(placement: .navigationBarLeading) {
				if isPresentedAsRoot {
					Button {
						close()
					} label: {
						HStack(spacing: 4) {
							Image(systemName: "chevron.left")
							Text(L10n.t("扫描件", "Scans"))
						}
						.frame(minHeight: 44)
					}
					.accessibilityLabel(L10n.t("返回扫描件列表", "Back to scans"))
				}
			}
			ToolbarItemGroup(placement: .navigationBarTrailing) {
				if !scan.locked || revealed {
					detailToolbar
				}
			}
		}
		.sheet(isPresented: $showExport) {
			ScanExportSheet(scan: scan)
		}
		.alert(L10n.t("移到最近删除？", "Move to Recently Deleted?"), isPresented: $showDeleteConfirm) {
			Button(L10n.t("取消", "Cancel"), role: .cancel) {}
			Button(L10n.t("删除", "Delete"), role: .destructive) {
				scan.moveToTrash()
				ScanSave.context(viewContext)
				close()
			}
		} message: {
			Text(L10n.t("30 天内可在设置里找回。", "You can restore it from Settings within 30 days."))
		}
		.sheet(isPresented: $showReceipt) {
			ReceiptConfirmSheet(scan: scan)
		}
		.onAppear {
			titleValue = scan.title ?? ""
			watermarkDraft = scan.watermarkText ?? L10n.t("仅用于办理业务", "For official use only")
			revealIfAllowed()
		}
		.onDisappear {
			saveTitle()
		}
		.onReceive(NotificationCenter.default.publisher(for: .scanOcrDidFinish)) { note in
			guard let id = note.object as? NSManagedObjectID, id == scan.objectID else { return }
			if scan.scanCategory == .receipt, scan.merchant != nil || scan.amountText != nil {
				showReceipt = true
			}
			if titleValue.isEmpty || titleValue == scan.title {
				titleValue = scan.title ?? titleValue
			}
		}
	}
	
	var detailScroll: some View {
		ScrollView {
			VStack(alignment: .leading, spacing: 18) {
				titleBlock
				if ocr.isRunning(scan) {
					ocrBanner
				}
				categoryRow
				pagesRow
				textBlock
				if scan.scanCategory == .receipt {
					receiptCard
				}
				if scan.scanCategory == .identity {
					identityCard
				}
				hintCard
			}
			.padding(20)
			.padding(.bottom, 40)
		}
		.background(ScanTheme.canvas.ignoresSafeArea())
	}
	
	@ViewBuilder
	var detailToolbar: some View {
		Button {
			toggleLock()
		} label: {
			Image(systemName: scan.locked ? "lock.fill" : "lock.open")
				.frame(minWidth: 44, minHeight: 44)
		}
		.accessibilityLabel(scan.locked ? L10n.t("已锁定", "Locked") : L10n.t("未锁定", "Unlocked"))
		
		Button { showExport = true } label: {
			Image(systemName: "square.and.arrow.down")
				.frame(minWidth: 44, minHeight: 44)
		}
		.accessibilityLabel(L10n.t("保存", "Save"))
		
		Button(role: .destructive) { showDeleteConfirm = true } label: {
			Image(systemName: "trash")
				.frame(minWidth: 44, minHeight: 44)
		}
		.accessibilityLabel(L10n.t("删除", "Delete"))
	}
	
	func revealIfAllowed() {
		guard scan.locked else {
			revealed = true
			return
		}
		ScanAuth.unlock(reason: L10n.t("解锁这份扫描件", "Unlock this scan")) { ok in
			if ok {
				revealed = true
			} else {
				AppState.shared.presentError(.unlockFailed)
				close()
			}
		}
	}
	
	var titleBlock: some View {
		VStack(alignment: .leading, spacing: 8) {
			TextField(L10n.t("标题", "Title"), text: $titleValue)
				.font(.system(size: 26, weight: .semibold, design: .rounded))
				.foregroundColor(ScanTheme.ink)
				.onSubmit { saveTitle() }
				.onChange(of: titleValue) { _ in
					saveTitle()
				}
			HStack(spacing: 8) {
				if scan.fave {
					Image(systemName: "star.fill").foregroundColor(ScanTheme.gold)
				}
				Text(L10n.t("\(scan.capturesArray.count) 页", "\(scan.capturesArray.count) pages"))
				if let timestamp = scan.timestamp {
					Text(timestamp, style: .date)
				}
			}
			.font(.system(size: 14))
			.foregroundColor(ScanTheme.muted)
		}
	}
	
	var ocrBanner: some View {
		VStack(alignment: .leading, spacing: 8) {
			Text(L10n.t("正在识别文字…", "Recognizing text…"))
				.font(.system(size: 15, weight: .semibold))
				.foregroundColor(ScanTheme.ink)
			ProgressView(value: ocr.fraction(for: scan))
				.tint(ScanTheme.gold)
		}
		.padding(14)
		.frame(maxWidth: .infinity, alignment: .leading)
		.background(ScanTheme.well, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
	}
	
	var categoryRow: some View {
		ScrollView(.horizontal, showsIndicators: false) {
			HStack(spacing: 8) {
				ForEach(ScanCategory.allCases) { category in
					Button {
						scan.scanCategory = category
						ScanSave.context(viewContext)
					} label: {
						Text(category.title)
							.font(.system(size: 14, weight: .semibold))
							.foregroundColor(scan.scanCategory == category ? ScanTheme.onCta : ScanTheme.ink)
							.padding(.horizontal, 12)
							.frame(minHeight: 36)
							.background(scan.scanCategory == category ? ScanTheme.cta : ScanTheme.well, in: Capsule())
					}
					.buttonStyle(SettingsPressStyle())
				}
			}
		}
	}
	
	var pagesRow: some View {
		VStack(alignment: .leading, spacing: 10) {
			Text(L10n.t("页面", "Pages"))
				.font(.system(size: 13, weight: .semibold))
				.foregroundColor(ScanTheme.muted)
			ScrollView(.horizontal, showsIndicators: false) {
				HStack(spacing: 12) {
					ForEach(scan.capturesArray, id: \.objectID) { capture in
						pageCard(capture)
					}
					Button {
						CameraScanViewModel.shared.present(.append(scan))
					} label: {
						VStack(spacing: 8) {
							Image(systemName: "plus")
								.font(.system(size: 20, weight: .semibold))
							Text(L10n.t("加页", "Add page"))
								.font(.system(size: 13, weight: .semibold))
						}
						.foregroundColor(ScanTheme.ink)
						.frame(width: 108, height: 148)
						.background(ScanTheme.well, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
					}
					.buttonStyle(SettingsPressStyle())
					.accessibilityLabel(L10n.t("给这份扫描件加页", "Add a page to this scan"))
				}
			}
		}
	}
	
	func pageCard(_ capture: ScanCapture) -> some View {
		VStack(spacing: 8) {
			NavigationLink(destination: QuickLookView(scanCapture: capture)) {
				ScanCardThumb(image: capture.thumbnail)
					.frame(width: 108, height: 140)
			}
			.accessibilityLabel(L10n.t("打开第 \(Int(capture.order) + 1) 页，可签名和涂改", "Open page \(Int(capture.order) + 1) to sign or mark up"))
			
			Menu {
				Button {
					CameraScanViewModel.shared.present(.replace(capture))
				} label: {
					Label(L10n.t("重扫这一页", "Rescan page"), systemImage: "camera.rotate")
				}
				Button {
					move(capture, by: -1)
				} label: {
					Label(L10n.t("前移", "Move earlier"), systemImage: "arrow.left")
				}
				Button {
					move(capture, by: 1)
				} label: {
					Label(L10n.t("后移", "Move later"), systemImage: "arrow.right")
				}
				Button(role: .destructive) {
					viewContext.delete(capture)
					reindex()
					ScanSave.context(viewContext)
				} label: {
					Label(L10n.t("删除此页", "Delete page"), systemImage: "trash")
				}
			} label: {
				HStack(spacing: 4) {
					Text(L10n.t("第 \(Int(capture.order) + 1) 页", "Page \(Int(capture.order) + 1)"))
					Image(systemName: "ellipsis")
				}
				.font(.system(size: 13, weight: .medium))
				.foregroundColor(ScanTheme.muted)
				.frame(minHeight: 44)
			}
			.accessibilityLabel(L10n.t("第 \(Int(capture.order) + 1) 页的更多操作", "More actions for page \(Int(capture.order) + 1)"))
		}
	}
	
	var textBlock: some View {
		VStack(alignment: .leading, spacing: 10) {
			HStack {
				Text(L10n.t("识别文字", "Recognized text"))
					.font(.system(size: 13, weight: .semibold))
					.foregroundColor(ScanTheme.muted)
				Spacer()
				if scan.totalRecognizedItems == 0, !ocr.isRunning(scan) {
					Button(L10n.t("开始识别", "Recognize")) {
						OcrQueue.shared.enqueue(scan)
					}
					.font(.system(size: 14, weight: .semibold))
					.foregroundColor(ScanTheme.ink)
					.padding(.horizontal, 12)
					.frame(minHeight: 36)
					.background(ScanTheme.well, in: Capsule())
				}
			}
			if scan.totalRecognizedItems == 0 {
				Text(L10n.t("还没有文字。识别完成后可以搜索和复制。", "No text yet. After recognition you can search and copy."))
					.font(.system(size: 15))
					.foregroundColor(ScanTheme.muted)
			} else {
				ForEach(scan.capturesArray, id: \.objectID) { capture in
					if !capture.recognizedItemsArray.isEmpty {
						Text(L10n.t("第 \(Int(capture.order) + 1) 页", "Page \(Int(capture.order) + 1)"))
							.font(.system(size: 13, weight: .semibold))
							.foregroundColor(ScanTheme.gold)
						Text(capture.recognizedItemsArray.compactMap(\.transcript).joined(separator: "\n"))
							.font(.system(size: 16))
							.foregroundColor(ScanTheme.ink)
							.lineSpacing(4)
							.textSelection(.enabled)
					}
				}
			}
		}
		.padding(16)
		.frame(maxWidth: .infinity, alignment: .leading)
		.background(ScanTheme.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
		.overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(ScanTheme.line, lineWidth: 1))
	}
	
	var receiptCard: some View {
		VStack(alignment: .leading, spacing: 10) {
			Text(L10n.t("收据信息", "Receipt"))
				.font(.system(size: 13, weight: .semibold))
				.foregroundColor(ScanTheme.muted)
			if let merchant = scan.merchant, !merchant.isEmpty {
				Text(merchant).font(.system(size: 17, weight: .semibold)).foregroundColor(ScanTheme.ink)
			}
			HStack {
				if let amount = scan.amountText { Text(amount) }
				if let date = scan.receiptDate { Text(date, style: .date) }
			}
			.foregroundColor(ScanTheme.muted)
			Button(L10n.t("用这些信息命名", "Use this as the title")) {
				scan.title = ReceiptParser.suggestedTitle(for: scan)
				titleValue = scan.title ?? titleValue
				ScanSave.context(viewContext)
			}
			.font(.system(size: 15, weight: .semibold))
			.foregroundColor(ScanTheme.ink)
		}
		.padding(16)
		.frame(maxWidth: .infinity, alignment: .leading)
		.background(ScanTheme.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
		.overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(ScanTheme.line, lineWidth: 1))
	}
	
	var identityCard: some View {
		VStack(alignment: .leading, spacing: 12) {
			Text(L10n.t("证件", "ID document"))
				.font(.system(size: 13, weight: .semibold))
				.foregroundColor(ScanTheme.muted)
			TextField(L10n.t("水印，例如：仅用于办理××", "Watermark, e.g. For visa only"), text: $watermarkDraft)
				.padding(12)
				.background(ScanTheme.well, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
				.onChange(of: watermarkDraft) { value in
					scan.watermarkText = value
					ScanSave.context(viewContext)
				}
			if scan.capturesArray.count >= 2 {
				Button {
					composeIdentity()
				} label: {
					Text(L10n.t("正反面合成一页", "Combine front and back"))
						.font(.system(size: 16, weight: .semibold))
						.foregroundColor(ScanTheme.onCta)
						.frame(maxWidth: .infinity)
						.frame(minHeight: 48)
						.background(ScanTheme.cta, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
				}
				.buttonStyle(SettingsPressStyle())
			} else {
				Text(L10n.t("先加第二页（反面），再合成。导出时会涂黑长数字。", "Add the back page first. Long numbers are redacted on export."))
					.font(.system(size: 15))
					.foregroundColor(ScanTheme.muted)
			}
		}
		.padding(16)
		.background(ScanTheme.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
		.overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(ScanTheme.line, lineWidth: 1))
	}
	
	var hintCard: some View {
		Text(L10n.t("点开某一页，就能用系统标注签名、划线和涂黑。", "Open a page to sign, underline, or redact with system Markup."))
			.font(.system(size: 14))
			.foregroundColor(ScanTheme.muted)
	}
	
	func saveTitle() {
		scan.title = titleValue
		ScanSave.context(viewContext)
	}
	
	func toggleLock() {
		if scan.locked {
			ScanAuth.unlock(reason: L10n.t("解锁这份扫描件", "Unlock this scan")) { ok in
				if ok {
					scan.locked = false
					ScanSave.context(viewContext)
				}
			}
		} else {
			scan.locked = true
			ScanSave.context(viewContext)
		}
	}
	
	func move(_ capture: ScanCapture, by delta: Int) {
		var pages = scan.capturesArray
		guard let index = pages.firstIndex(of: capture) else { return }
		let next = index + delta
		guard pages.indices.contains(next) else { return }
		pages.swapAt(index, next)
		for (order, page) in pages.enumerated() {
			page.order = Int32(order)
		}
		scan.lastUpdate = Date()
		ScanSave.context(viewContext)
	}
	
	func reindex() {
		for (order, page) in scan.capturesArray.enumerated() {
			page.order = Int32(order)
		}
		scan.lastUpdate = Date()
	}
	
	func composeIdentity() {
		let pages = scan.capturesArray
		guard pages.count >= 2, let front = pages[0].image, let back = pages[1].image else { return }
		scan.watermarkText = watermarkDraft
		let composed = ScanImageFX.composeIdentity(front: front, back: back, watermark: watermarkDraft)
		ScanImport.replace(pages[0], with: composed)
		for extra in pages.dropFirst() {
			viewContext.delete(extra)
		}
		reindex()
		ScanSave.context(viewContext)
	}
	
	var isPresentedAsRoot: Bool {
		AppState.shared.openScan?.objectID == scan.objectID
	}
	
	func close() {
		if AppState.shared.openScan?.objectID == scan.objectID {
			AppState.shared.openScan = nil
		}
		presentationMode.wrappedValue.dismiss()
	}
}

struct ScanExportSheet: View {
	@Environment(\.dismiss) private var dismiss
	@ObservedObject var scan: Scan
	@ObservedObject private var settings = SettingsStore.shared
	@State private var quality: ScanExportQuality = .standard
	@State private var filter: ScanExportFilter = .color
	@State private var paper: ScanExportPaper = .original
	@State private var kind = "pdf"
	@State private var folderMessage: String?
	
	var options: ScanExportOptions {
		ScanExportOptions(quality: quality, filter: filter, paper: paper, searchable: true, watermark: scan.watermarkText, redactDigits: scan.scanCategory == .identity)
	}
	
	var folderButtonTitle: String {
		if let name = ScanFolderStore.resolvedURL()?.lastPathComponent, !name.isEmpty {
			return L10n.t("保存到「\(name)」", "Save to “\(name)”")
		}
		return L10n.t("先去设置选择文件夹", "Choose a folder in Settings first")
	}
	
	var body: some View {
		NavigationView {
			ScrollView {
				VStack(alignment: .leading, spacing: 18) {
					picker(title: L10n.t("格式", "Format"), options: [("pdf", "PDF"), ("jpg", L10n.t("图片", "Images")), ("text", L10n.t("文本", "Text"))], selected: $kind)
					if kind != "text" {
						section(title: L10n.t("清晰度", "Quality")) {
							ForEach(ScanExportQuality.allCases) { item in
								chip(item.title, active: quality == item) { quality = item }
							}
						}
						section(title: L10n.t("颜色", "Color")) {
							ForEach(ScanExportFilter.allCases) { item in
								chip(item.title, active: filter == item) { filter = item }
							}
						}
					}
					if kind == "pdf" {
						section(title: L10n.t("纸张", "Paper")) {
							ForEach(ScanExportPaper.allCases) { item in
								chip(item.title, active: paper == item) { paper = item }
							}
						}
					}
					if kind == "text", scan.totalRecognizedItems == 0 {
						Text(L10n.t("还没有识别文字。先回到详情点「开始识别」。", "No text yet. Recognize text on the scan first."))
							.font(.system(size: 14))
							.foregroundColor(ScanTheme.muted)
					}
					VStack(spacing: 10) {
						exportButton(L10n.t("分享", "Share"), prominent: true) { share() }
						if kind == "jpg" {
							exportButton(L10n.t("保存到相册", "Save to Photos"), prominent: false) {
								saveToPhotos()
							}
						}
						if kind != "text" {
							exportButton(L10n.t("打印", "Print"), prominent: false) {
								ScanPrinter.print(images: scan.exportImages(options: options))
							}
						}
						exportButton(folderButtonTitle, prominent: false) {
							saveToFolder()
						}
					}
					if let folderMessage {
						Text(folderMessage)
							.font(.system(size: 14))
							.foregroundColor(ScanTheme.muted)
							.frame(maxWidth: .infinity, alignment: .leading)
					}
				}
				.padding(20)
			}
			.background(ScanTheme.canvas.ignoresSafeArea())
			.navigationTitle(L10n.t("导出", "Export"))
			.navigationBarTitleDisplayMode(.inline)
			.toolbar {
				ToolbarItem(placement: .cancellationAction) {
					Button(L10n.t("关闭", "Close")) { dismiss() }
				}
			}
			.onAppear {
				quality = ScanExportQuality(rawValue: settings.lastExportQuality) ?? .standard
				filter = ScanExportFilter(rawValue: settings.lastExportFilter) ?? .color
				kind = settings.lastExportKind
			}
		}
	}
	
	func section(title: String, @ViewBuilder chips: () -> some View) -> some View {
		VStack(alignment: .leading, spacing: 8) {
			Text(title).font(.system(size: 13, weight: .semibold)).foregroundColor(ScanTheme.muted)
			HStack(spacing: 8) { chips() }
		}
	}
	
	func picker(title: String, options: [(String, String)], selected: Binding<String>) -> some View {
		section(title: title) {
			ForEach(options, id: \.0) { item in
				chip(item.1, active: selected.wrappedValue == item.0) { selected.wrappedValue = item.0 }
			}
		}
	}
	
	func chip(_ title: String, active: Bool, action: @escaping () -> Void) -> some View {
		Button(action: action) {
			Text(title)
				.font(.system(size: 14, weight: .semibold))
				.foregroundColor(active ? ScanTheme.onCta : ScanTheme.ink)
				.padding(.horizontal, 12)
				.frame(minHeight: 36)
				.background(active ? ScanTheme.cta : ScanTheme.well, in: Capsule())
		}
		.buttonStyle(SettingsPressStyle())
	}
	
	func exportButton(_ title: String, prominent: Bool, action: @escaping () -> Void) -> some View {
		Button(action: action) {
			Text(title)
				.font(.system(size: 16, weight: .semibold))
				.foregroundColor(prominent ? ScanTheme.onCta : ScanTheme.ink)
				.frame(maxWidth: .infinity)
				.frame(minHeight: 48)
				.background(prominent ? ScanTheme.cta : ScanTheme.well, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
		}
		.buttonStyle(SettingsPressStyle())
	}
	
	func remember() {
		settings.lastExportQuality = quality.rawValue
		settings.lastExportFilter = filter.rawValue
		settings.lastExportKind = kind
	}
	
	func share() {
		remember()
		guard canExportText() else { return }
		let items: [Any]
		switch kind {
		case "jpg":
			items = scan.jpegFiles(options: options)
		case "text":
			items = [scan.textDocument].compactMap { $0 }
		default:
			items = [scan.pdfDocumentFile(options: options)].compactMap { $0 }
		}
		guard !items.isEmpty else { return }
		SharePresenter.present(UIActivityViewController(activityItems: items, applicationActivities: nil))
	}
	
	func saveToPhotos() {
		remember()
		let images = scan.exportImages(options: options)
		guard !images.isEmpty else { return }
		ScanPhotoLibrary.save(images) { ok in
			folderMessage = ok
				? L10n.t("已保存到相册。", "Saved to Photos.")
				: L10n.t("没能保存到相册。", "Couldn’t save to Photos.")
		}
	}
	
	func canExportText() -> Bool {
		guard kind == "text" else { return true }
		guard scan.totalRecognizedItems > 0 else {
			folderMessage = L10n.t("还没有识别文字。先回到详情点「开始识别」。", "No text yet. Recognize text on the scan first.")
			return false
		}
		return true
	}
	
	func saveToFolder() {
		remember()
		guard canExportText() else { return }
		let urls: [URL]
		switch kind {
		case "jpg":
			urls = scan.jpegFiles(options: options)
		case "text":
			urls = [scan.textDocument].compactMap { $0 }
		default:
			urls = [scan.pdfDocumentFile(options: options)].compactMap { $0 }
		}
		guard !urls.isEmpty else { return }
		if ScanFolderStore.resolvedURL() == nil {
			folderMessage = L10n.t("还没选定文件夹。去设置里选一个。", "Choose a folder in Settings first.")
		} else if urls.allSatisfy({ ScanFolderStore.save($0) }) {
			folderMessage = L10n.t("已保存到常用文件夹。", "Saved to your folder.")
		} else {
			folderMessage = L10n.t("没能写进这个文件夹，请在设置里重新选一次。", "Couldn’t write to that folder. Pick it again in Settings.")
		}
	}
}

struct ReceiptConfirmSheet: View {
	@Environment(\.dismiss) private var dismiss
	@ObservedObject var scan: Scan
	@State private var merchant = ""
	@State private var amount = ""
	
	var body: some View {
		NavigationView {
			VStack(alignment: .leading, spacing: 16) {
				Text(L10n.t("核对后用作文件名。不对就改一下。", "Confirm these details to name the file."))
					.foregroundColor(ScanTheme.muted)
				field(L10n.t("商家", "Merchant"), text: $merchant)
				field(L10n.t("金额", "Amount"), text: $amount)
				Button {
					scan.merchant = merchant
					scan.amountText = amount
					scan.title = ReceiptParser.suggestedTitle(for: scan)
					ScanSave.context(scan.managedObjectContext ?? PersistenceController.shared.container.viewContext)
					dismiss()
				} label: {
					Text(L10n.t("用这个名字", "Use this name"))
						.font(.system(size: 16, weight: .semibold))
						.foregroundColor(ScanTheme.onCta)
						.frame(maxWidth: .infinity)
						.frame(minHeight: 48)
						.background(ScanTheme.cta, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
				}
				.buttonStyle(SettingsPressStyle())
				Spacer()
			}
			.padding(20)
			.background(ScanTheme.canvas.ignoresSafeArea())
			.navigationTitle(L10n.t("收据", "Receipt"))
			.navigationBarTitleDisplayMode(.inline)
			.toolbar {
				ToolbarItem(placement: .cancellationAction) {
					Button(L10n.t("跳过", "Skip")) { dismiss() }
				}
			}
			.onAppear {
				merchant = scan.merchant ?? ""
				amount = scan.amountText ?? ""
			}
		}
	}
	
	func field(_ title: String, text: Binding<String>) -> some View {
		VStack(alignment: .leading, spacing: 6) {
			Text(title).font(.system(size: 13, weight: .semibold)).foregroundColor(ScanTheme.muted)
			TextField(title, text: text)
				.padding(12)
				.background(ScanTheme.card, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
		}
	}
}

struct LiveTextScanView: View {
	@Environment(\.dismiss) private var dismiss
	@State private var copied = false
	
	var body: some View {
		NavigationView {
			ZStack {
				if DataScannerViewController.isSupported, DataScannerViewController.isAvailable {
					LiveTextScannerRepresentable { text in
						UIPasteboard.general.string = text
						copied = true
					}
					.ignoresSafeArea()
				} else {
					Text(L10n.t("这台设备不能实时识字。", "Live text isn’t available on this device."))
						.foregroundColor(ScanTheme.muted)
						.padding()
				}
				VStack {
					Spacer()
					Text(copied ? L10n.t("已复制", "Copied") : L10n.t("对准文字或二维码，点一下即可复制。", "Point at text or a QR code, then tap to copy."))
						.font(.system(size: 15, weight: .medium))
						.foregroundColor(ScanTheme.ink)
						.padding(14)
						.background(ScanTheme.card, in: Capsule())
						.padding(.bottom, 24)
				}
			}
			.navigationTitle(L10n.t("识字 / 扫码", "Live text"))
			.navigationBarTitleDisplayMode(.inline)
			.toolbar {
				ToolbarItem(placement: .cancellationAction) {
					Button(L10n.t("完成", "Done")) { dismiss() }
				}
			}
		}
	}
}

struct LiveTextScannerRepresentable: UIViewControllerRepresentable {
	var onText: (String) -> Void
	
	func makeCoordinator() -> Coordinator { Coordinator(onText: onText) }
	
	func makeUIViewController(context: Context) -> DataScannerViewController {
		let controller = DataScannerViewController(
			recognizedDataTypes: [.text(), .barcode()],
			qualityLevel: .accurate,
			recognizesMultipleItems: true,
			isHighFrameRateTrackingEnabled: false,
			isHighlightingEnabled: true
		)
		controller.delegate = context.coordinator
		try? controller.startScanning()
		return controller
	}
	
	func updateUIViewController(_ uiViewController: DataScannerViewController, context: Context) {}
	
	final class Coordinator: NSObject, DataScannerViewControllerDelegate {
		let onText: (String) -> Void
		init(onText: @escaping (String) -> Void) { self.onText = onText }
		
		func dataScanner(_ dataScanner: DataScannerViewController, didTapOn item: RecognizedItem) {
			switch item {
			case .text(let text):
				onText(text.transcript)
			case .barcode(let code):
				if let value = code.payloadStringValue {
					if let url = URL(string: value), UIApplication.shared.canOpenURL(url) {
						UIApplication.shared.open(url)
					} else {
						onText(value)
					}
				}
			default:
				break
			}
		}
	}
}

struct RecentlyDeletedView: View {
	@Environment(\.managedObjectContext) private var viewContext
	@FetchRequest(
		sortDescriptors: [NSSortDescriptor(keyPath: \Scan.deletedAt, ascending: false)],
		predicate: NSPredicate(format: "deletedAt != nil"),
		animation: .default
	) private var scans: FetchedResults<Scan>
	
	var body: some View {
		List {
			if scans.isEmpty {
				Text(L10n.t("回收站是空的。", "Nothing in Recently Deleted."))
					.foregroundColor(ScanTheme.muted)
			}
			ForEach(scans, id: \.objectID) { scan in
				VStack(alignment: .leading, spacing: 4) {
					Text(scan.title ?? L10n.t("未命名", "Untitled"))
						.font(.system(size: 17, weight: .semibold))
					if let deletedAt = scan.deletedAt {
						Text(L10n.t("删除于 ", "Deleted ") + deletedAt.formatted(date: .abbreviated, time: .shortened))
							.font(.system(size: 13))
							.foregroundColor(ScanTheme.muted)
					}
				}
				.swipeActions {
					Button(L10n.t("恢复", "Restore")) {
						scan.restoreFromTrash()
						ScanSave.context(viewContext)
					}.tint(.green)
					Button(role: .destructive) {
						scan.destroyPermanently()
						ScanSave.context(viewContext)
					} label: {
						Text(L10n.t("彻底删除", "Delete Now"))
					}
				}
			}
		}
		.navigationTitle(L10n.t("最近删除", "Recently Deleted"))
	}
}

struct ScanErrorAlert: ViewModifier {
	@ObservedObject var appState = AppState.shared
	
	func body(content: Content) -> some View {
		content.alert(item: $appState.userError) { error in
			if error.showsSettings {
				return Alert(
					title: Text(error.title),
					message: Text(error.message),
					primaryButton: .default(Text(L10n.t("去设置", "Settings"))) { ScanAuth.openSettings() },
					secondaryButton: .cancel(Text(L10n.t("取消", "Cancel")))
				)
			}
			return Alert(
				title: Text(error.title),
				message: Text(error.message),
				dismissButton: .default(Text(L10n.t("好的", "OK")))
			)
		}
	}
}
