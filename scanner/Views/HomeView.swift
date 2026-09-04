//
//  HomeView.swift
//  云鑫全能扫描
//

import CoreData
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

struct HomeView: View {
	@Environment(\.managedObjectContext) private var viewContext
	@ObservedObject private var appState = AppState.shared
	
	@FetchRequest(
		sortDescriptors: [NSSortDescriptor(keyPath: \Scan.timestamp, ascending: false)],
		predicate: NSPredicate(format: "deletedAt == nil"),
		animation: .default)
	private var scans: FetchedResults<Scan>
	
	@State private var searchText = ""
	@State private var showingSettings = false
	@State private var filter: LibraryFilter = .all
	@State private var showLiveText = false
	@State private var photoItems: [PhotosPickerItem] = []
	@State private var showPhotoPicker = false
	@State private var showFileImporter = false
	@State private var pendingDelete: Scan?
	@State private var undoScan: Scan?
	@State private var isImporting = false
	
	enum LibraryFilter: String, CaseIterable, Identifiable {
		case all, fave, receipt, note, textbook, office, identity
		var id: String { rawValue }
		var title: String {
			switch self {
			case .all: return L10n.t("全部", "All")
			case .fave: return L10n.t("收藏", "Saved")
			case .receipt: return ScanCategory.receipt.title
			case .note: return ScanCategory.note.title
			case .textbook: return ScanCategory.textbook.title
			case .office: return ScanCategory.office.title
			case .identity: return ScanCategory.identity.title
			}
		}
	}
	
	private var visibleScans: [Scan] {
		scans.filter { scan in
			switch filter {
			case .all: break
			case .fave: if !scan.fave { return false }
			case .receipt: if scan.scanCategory != .receipt { return false }
			case .note: if scan.scanCategory != .note { return false }
			case .textbook: if scan.scanCategory != .textbook { return false }
			case .office: if scan.scanCategory != .office { return false }
			case .identity: if scan.scanCategory != .identity { return false }
			}
			return searchText.isEmpty || scan.containsText(searchText)
		}
	}
	
	var body: some View {
		ZStack {
			ScanTheme.canvas.ignoresSafeArea()
			
			if scans.isEmpty {
				emptyLibrary
			} else {
				scanLibrary
			}
			
			VStack {
				Spacer()
				if let undoScan {
					HStack {
						Text(L10n.t("已移到最近删除", "Moved to Recently Deleted"))
							.font(.system(size: 14, weight: .medium))
							.foregroundColor(ScanTheme.ink)
						Spacer()
						Button(L10n.t("撤销", "Undo")) {
							undoScan.restoreFromTrash()
							ScanSave.context(viewContext)
							self.undoScan = nil
						}
						.font(.system(size: 14, weight: .semibold))
						.foregroundColor(ScanTheme.ink)
					}
					.padding(.horizontal, 16)
					.frame(minHeight: 48)
					.background(ScanTheme.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
					.overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(ScanTheme.line, lineWidth: 1))
					.padding(.horizontal, 20)
					.padding(.bottom, 8)
				}
				bottomBar
					.padding(.horizontal, 20)
					.padding(.bottom, 12)
					.disabled(isImporting)
			}
			
			if isImporting {
				VStack(spacing: 12) {
					ProgressView()
					Text(L10n.t("正在导入…", "Importing…"))
						.font(.system(size: 15, weight: .medium))
						.foregroundColor(ScanTheme.ink)
				}
				.padding(24)
				.background(ScanTheme.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
				.overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(ScanTheme.line, lineWidth: 1))
				.accessibilityLabel(L10n.t("正在导入", "Importing"))
			}
		}
		.toolbar {
			ToolbarItem(placement: .navigationBarTrailing) {
				Button { showingSettings = true } label: {
					Image(systemName: "gearshape")
						.font(.system(size: 17, weight: .medium))
						.foregroundColor(ScanTheme.ink)
						.frame(minWidth: 44, minHeight: 44)
				}
				.accessibilityLabel(L10n.t("设置", "Settings"))
			}
		}
		.sheet(isPresented: $showingSettings) { SettingsView() }
		.sheet(isPresented: $showLiveText) { LiveTextScanView() }
		.photosPicker(isPresented: $showPhotoPicker, selection: $photoItems, maxSelectionCount: 20, matching: .images)
		.fileImporter(isPresented: $showFileImporter, allowedContentTypes: [.pdf, .image], allowsMultipleSelection: true) { result in
			importFiles(result)
		}
		.onChange(of: photoItems) { items in
			importPhotos(items)
		}
		.confirmationDialog(
			L10n.t("移到最近删除？", "Move to Recently Deleted?"),
			isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }),
			titleVisibility: .visible
		) {
			Button(L10n.t("删除", "Delete"), role: .destructive) {
				if let scan = pendingDelete {
					scan.moveToTrash()
					ScanSave.context(viewContext)
					undoScan = scan
				}
				pendingDelete = nil
			}
			Button(L10n.t("取消", "Cancel"), role: .cancel) {
				pendingDelete = nil
			}
		} message: {
			Text(L10n.t("30 天内可在设置里找回。", "You can restore it from Settings within 30 days."))
		}
		.ios16toolbarBackground(ScanTheme.canvas)
		.ignoresSafeArea(edges: .bottom)
		.onChange(of: undoScan?.objectID) { id in
			guard let id else { return }
			DispatchQueue.main.asyncAfter(deadline: .now() + 6) {
				if undoScan?.objectID == id {
					undoScan = nil
				}
			}
		}
	}
	
	var emptyLibrary: some View {
		VStack(spacing: 0) {
			Spacer()
			ZStack {
				RoundedRectangle(cornerRadius: 28, style: .continuous)
					.fill(ScanTheme.card)
				Image(systemName: "doc.viewfinder")
					.font(.system(size: 44, weight: .regular))
					.foregroundColor(ScanTheme.gold)
			}
			.frame(width: 108, height: 108)
			.padding(.bottom, 28)
			
			Text(L10n.t("还没有扫描件", "No scans yet"))
				.font(.system(size: 28, weight: .semibold, design: .rounded))
				.foregroundColor(ScanTheme.ink)
				.padding(.bottom, 10)
			
			Text(L10n.t(
				"点右下角「扫描」拍纸质文件，点左下角「+」从相册、文件导入，或识字扫码。文件在本机，可用你的 iCloud 同步。",
				"Tap Scan to capture paper, or + to import from Photos and Files or scan live text. Items stay on this device and can sync with your iCloud."
			))
			.font(.system(size: 16))
			.foregroundColor(ScanTheme.muted)
			.multilineTextAlignment(.center)
			.lineSpacing(4)
			.padding(.horizontal, 36)
			Spacer()
		}
	}
	
	var scanLibrary: some View {
		ScrollView {
			VStack(alignment: .leading, spacing: 16) {
				searchField.padding(.top, 8)
				filterRow
				if visibleScans.isEmpty {
					VStack(spacing: 14) {
						Text(searchText.isEmpty
							 ? L10n.t("这一类还没有扫描件", "Nothing in this filter yet")
							 : L10n.t("没有找到「\(searchText)」", "No results for “\(searchText)”"))
							.font(.system(size: 16))
							.foregroundColor(ScanTheme.muted)
						if filter != .all || !searchText.isEmpty {
							Button {
								filter = .all
								searchText = ""
							} label: {
								Text(L10n.t("查看全部", "Show all"))
									.font(.system(size: 15, weight: .semibold))
									.foregroundColor(ScanTheme.ink)
									.padding(.horizontal, 16)
									.frame(minHeight: 44)
									.background(ScanTheme.well, in: Capsule())
							}
							.buttonStyle(SettingsPressStyle())
						}
					}
					.frame(maxWidth: .infinity)
					.padding(.top, 48)
				} else {
					ForEach(visibleScans, id: \.objectID) { scan in
						NavigationLink(destination: ScanDetailView(scan: scan)) {
							ScanRowCard(scan: scan, searchText: searchText)
						}
						.buttonStyle(.plain)
						.contextMenu {
							Button {
								scan.fave.toggle()
								ScanSave.context(viewContext)
							} label: {
								Label(scan.fave ? L10n.t("取消收藏", "Unfavorite") : L10n.t("收藏", "Favorite"), systemImage: scan.fave ? "star.slash" : "star")
							}
							Button(role: .destructive) {
								pendingDelete = scan
							} label: {
								Label(L10n.t("删除", "Delete"), systemImage: "trash")
							}
						}
					}
				}
				Spacer().frame(height: 120)
			}
			.padding(.horizontal, 20)
		}
		.ios16scrollContentBackground()
		.iOSScrollDismissesKeyboard()
	}
	
	var filterRow: some View {
		ScrollView(.horizontal, showsIndicators: false) {
			HStack(spacing: 8) {
				ForEach(LibraryFilter.allCases) { item in
					Button { filter = item } label: {
						Text(item.title)
							.font(.system(size: 14, weight: .semibold))
							.foregroundColor(filter == item ? ScanTheme.onCta : ScanTheme.ink)
							.padding(.horizontal, 12)
							.frame(minHeight: 36)
							.background(filter == item ? ScanTheme.cta : ScanTheme.well, in: Capsule())
							.contentShape(Capsule())
							.frame(minHeight: 44)
					}
					.buttonStyle(SettingsPressStyle())
					.accessibilityAddTraits(filter == item ? [.isSelected] : [])
				}
			}
		}
	}
	
	var searchField: some View {
		HStack(spacing: 10) {
			Image(systemName: "magnifyingglass").foregroundColor(ScanTheme.muted)
			TextField(L10n.t("搜索标题或识别文字", "Search titles or text"), text: $searchText)
				.foregroundColor(ScanTheme.ink)
		}
		.padding(.horizontal, 14)
		.frame(height: 44)
		.background(ScanTheme.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
		.overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(ScanTheme.line, lineWidth: 1))
	}
	
	var bottomBar: some View {
		HStack(spacing: 10) {
			Menu {
				ForEach(ScanCategory.allCases) { category in
					Button { startScan(category: category) } label: {
						Label(category.scanActionTitle, systemImage: category.systemImage)
					}
				}
				Divider()
				Button { pickPhotos() } label: { Label(L10n.t("从相册导入", "Import photos"), systemImage: "photo.on.rectangle") }
				Button { showFileImporter = true } label: { Label(L10n.t("从文件导入", "Import files"), systemImage: "folder") }
				Button { showLiveText = true } label: { Label(L10n.t("识字 / 扫码", "Live text"), systemImage: "text.viewfinder") }
			} label: {
				Image(systemName: "plus")
					.font(.system(size: 18, weight: .semibold))
					.foregroundColor(ScanTheme.ink)
					.frame(width: 56, height: 56)
					.background(ScanTheme.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
					.overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(ScanTheme.line, lineWidth: 1))
			}
			.accessibilityLabel(L10n.t("更多扫描方式", "More ways to scan"))
			.accessibilityHint(L10n.t("扫描收据、证件，或从相册、文件导入，也可识字扫码", "Scan receipts or IDs, import from Photos or Files, or scan live text"))
			
			Button { startScan() } label: {
				HStack(spacing: 10) {
					Image(systemName: "doc.viewfinder").font(.system(size: 20, weight: .semibold))
					Text(L10n.t("扫描", "Scan")).font(.system(size: 18, weight: .semibold))
				}
				.foregroundColor(ScanTheme.onCta)
				.frame(maxWidth: .infinity)
				.frame(height: 56)
				.background(ScanTheme.cta, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
			}
			.accessibilityLabel(L10n.t("开始扫描", "Start Scan"))
		}
	}
	
	func startScan(category: ScanCategory = .office) {
		appState.pendingCategory = category
		withAnimation(.easeInOut) {
			appState.viewState = .Page
		}
	}
	
	func pickPhotos() {
		showPhotoPicker = true
	}
	
	func importPhotos(_ items: [PhotosPickerItem]) {
		guard !items.isEmpty else { return }
		photoItems = []
		isImporting = true
		Task {
			var payloads: [Data] = []
			for item in items {
				if let data = try? await item.loadTransferable(type: Data.self) {
					payloads.append(data)
				}
			}
			// 解码和缩放放在后台，20 张 iCloud 照片在主线程做会把界面冻住十几秒。
			let images = await Task.detached(priority: .userInitiated) {
				payloads.compactMap { UIImage(data: $0) }
			}.value
			await MainActor.run {
				finishImport(images: images, requested: items.count)
			}
		}
	}
	
	func importFiles(_ result: Result<[URL], Error>) {
		switch result {
		case .failure(let error):
			// 用户点「取消」也会走到这里，不该报错吓人。
			guard (error as NSError).code != NSUserCancelledError else { return }
			appState.presentError(.importFailed)
		case .success(let urls):
			guard !urls.isEmpty else { return }
			isImporting = true
			var copies: [URL] = []
			for url in urls {
				let accessed = url.startAccessingSecurityScopedResource()
				defer { if accessed { url.stopAccessingSecurityScopedResource() } }
				let ext = url.pathExtension.isEmpty ? "bin" : url.pathExtension
				let dest = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + "." + ext)
				if (try? FileManager.default.copyItem(at: url, to: dest)) != nil {
					copies.append(dest)
				}
			}
			let requested = urls.count
			let copyFailures = requested - copies.count
			Task {
				let imported = await Task.detached(priority: .userInitiated) {
					defer { copies.forEach { try? FileManager.default.removeItem(at: $0) } }
					let context = PersistenceController.shared.container.newBackgroundContext()
					context.mergePolicy = NSMergeByPropertyObjectTrumpMergePolicy
					return ScanImport.files(copies, in: context)
				}.value
				await MainActor.run {
					finishFileImport(imported, copyFailures: copyFailures)
				}
			}
		}
	}
	
	func finishImport(images: [UIImage], requested: Int, extraDropped: Int = 0) {
		isImporting = false
		guard !images.isEmpty else {
			appState.presentError(.importFailed)
			return
		}
		if let scan = ScanImport.images(images) {
			appState.openScan = scan
			// 部分失败时也要说一声，别让用户以为 20 张全进来了。
			let missing = extraDropped > 0 ? extraDropped : max(0, requested - images.count)
			if missing > 0 {
				appState.presentError(.partialImport(missing))
			}
		} else {
			appState.presentError(.importFailed)
		}
	}

	func finishFileImport(
		_ result: (scanID: NSManagedObjectID?, importedPages: Int, droppedItems: Int),
		copyFailures: Int
	) {
		isImporting = false
		guard let scanID = result.scanID,
			  let scan = try? viewContext.existingObject(with: scanID) as? Scan else {
			appState.presentError(.importFailed)
			return
		}
		OcrQueue.shared.enqueue(scan, setTitleFromFirstPage: true)
		appState.openScan = scan
		let missing = result.droppedItems + copyFailures
		if missing > 0 {
			appState.presentError(.partialImport(missing))
		}
	}
}

/// 列表卡片必须以 @ObservedObject 观察这份扫描件本身。
/// 之前是普通函数返回视图，改完标题回到列表时不会重画，还显示旧名字。
struct ScanRowCard: View {
	@ObservedObject var scan: Scan
	var searchText: String
	
	var body: some View {
		VStack(alignment: .leading, spacing: 12) {
			thumbnails
			HStack(alignment: .firstTextBaseline, spacing: 8) {
				if scan.locked {
					Image(systemName: "lock.fill").foregroundColor(ScanTheme.muted).font(.system(size: 13))
				}
				if scan.fave {
					Image(systemName: "star.fill").foregroundColor(ScanTheme.gold).font(.system(size: 13))
				}
				Text(scan.title?.isEmpty == false ? scan.title! : L10n.t("未命名", "Untitled"))
					.font(.system(size: 17, weight: .semibold))
					.foregroundColor(ScanTheme.ink)
					.lineLimit(1)
				Spacer(minLength: 8)
				Text(L10n.t("\(scan.capturesArray.count) 页", "\(scan.capturesArray.count) pages"))
					.font(.system(size: 13, weight: .medium))
					.foregroundColor(ScanTheme.muted)
			}
			HStack(spacing: 8) {
				Text(scan.scanCategory.title)
				if let timestamp = scan.timestamp {
					Text(ScanDateFormat.label(timestamp))
				}
			}
			.font(.system(size: 13))
			.foregroundColor(ScanTheme.muted)
			
			if let hit = scan.searchHit(for: searchText) {
				Text(hit)
					.font(.system(size: 13))
					.foregroundColor(ScanTheme.ink)
					.lineLimit(2)
			}
		}
		.padding(14)
		.background(ScanTheme.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
		.overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(ScanTheme.line, lineWidth: 1))
	}
	
	@ViewBuilder
	var thumbnails: some View {
		if scan.locked {
			HStack(spacing: 8) {
				ZStack {
					ScanCardThumb(image: nil)
					Image(systemName: "lock.fill")
						.font(.system(size: 16, weight: .semibold))
						.foregroundColor(ScanTheme.muted)
				}
				.accessibilityLabel(L10n.t("已锁定，预览已隐藏", "Locked, preview hidden"))
				Spacer(minLength: 0)
			}
		} else {
			let pages = scan.capturesArray
			let extras = max(0, pages.count - 3)
			HStack(spacing: 8) {
				ForEach(Array(pages.prefix(3)), id: \.objectID) { capture in
					ScanCardThumb(image: capture.thumbnail)
				}
				if extras > 0 {
					ZStack {
						ScanCardThumb(image: nil)
						Text("+\(extras)").font(.system(size: 15, weight: .semibold)).foregroundColor(ScanTheme.ink)
					}
				}
				Spacer(minLength: 0)
			}
		}
	}
}

struct ScanCardThumb: View {
	var image: UIImage?
	
	var body: some View {
		ZStack {
			RoundedRectangle(cornerRadius: 8, style: .continuous).fill(ScanTheme.canvas)
			if let image {
				Image(uiImage: image).resizable().scaledToFill()
			} else {
				Image(systemName: "doc").font(.system(size: 16)).foregroundColor(ScanTheme.muted)
			}
		}
		.frame(width: 64, height: 84)
		.clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
		.overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(ScanTheme.line, lineWidth: 1))
	}
}
