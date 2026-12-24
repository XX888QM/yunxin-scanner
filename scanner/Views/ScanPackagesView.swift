import CoreData
import PhotosUI
import SwiftUI

enum ScanPackageOutputFormat: Equatable { case pdf, zip }

enum ScanIdentityExportMode {
	case ordinary, package

	func initialKind(seed: ScanExportRequest?) -> ScanExportKind {
		if case .package = self { return .pdf }
		return seed?.kind ?? .pdf
	}

	var allowsFormatSelection: Bool { if case .ordinary = self { return true }; return false }
}

enum ScanPackageDefaults {
	static func templates(chinese: Bool) -> [ScanPackageTemplate] {
		func text(_ zh: String, _ en: String) -> String { chinese ? zh : en }
		return [
			.init(name: text("入职", "Onboarding"), entries: [
				.init(title: text("身份证", "Identity document"), required: true), .init(title: text("学历证明", "Education certificate"), required: true), .init(title: text("银行卡", "Bank card"), required: false)
			]),
			.init(name: text("入学", "Enrollment"), entries: [
				.init(title: text("身份证", "Identity document"), required: true), .init(title: text("录取通知书", "Admission letter"), required: true), .init(title: text("户口簿", "Household register"), required: false)
			]),
			.init(name: text("租车交接", "Vehicle handover"), entries: [
				.init(title: text("驾驶证", "Driver license"), required: true), .init(title: text("交车照片", "Pickup photos"), required: true), .init(title: text("还车照片", "Return photos"), required: false)
			]),
			.init(name: text("报销", "Reimbursement"), entries: [
				.init(title: text("发票", "Invoice"), required: true), .init(title: text("付款凭证", "Payment proof"), required: false), .init(title: text("审批单", "Approval form"), required: false)
			])
		]
	}

	static func incompleteSuffix(chinese: Bool) -> String { chinese ? "-未齐全" : "-Incomplete" }
}

struct ScanPackageExportRequestState {
	private(set) var pendingFormat: ScanPackageOutputFormat?
	private(set) var allowsIncomplete = false

	mutating func stage(_ format: ScanPackageOutputFormat, hasMissingItems: Bool) -> Bool {
		pendingFormat = format
		guard hasMissingItems, !allowsIncomplete else { return true }
		return false
	}

	mutating func continueIncomplete(_ resume: (ScanPackageOutputFormat) -> Void) {
		guard let pendingFormat else { return }
		allowsIncomplete = true
		resume(pendingFormat)
	}

	mutating func cancelOrInvalidate() {
		pendingFormat = nil
		allowsIncomplete = false
	}
}

enum ScanPackageImportKind: Equatable { case photos, files, camera }

struct ScanPackageImportOperation: Equatable {
	let id: UUID
	let targetItemID: NSManagedObjectID
	let category: ScanCategory
	let kind: ScanPackageImportKind
}

struct ScanPackageImportState {
	private(set) var active: ScanPackageImportOperation?

	mutating func begin(targetItemID: NSManagedObjectID, category: ScanCategory, kind: ScanPackageImportKind) -> ScanPackageImportOperation? {
		guard active == nil else { return nil }
		let operation = ScanPackageImportOperation(id: UUID(), targetItemID: targetItemID, category: category, kind: kind)
		active = operation
		return operation
	}

	func accepts(_ operationID: UUID) -> Bool { active?.id == operationID }

	@discardableResult
	mutating func finish(_ operationID: UUID) -> ScanPackageImportOperation? {
		guard let active, active.id == operationID else { return nil }
		self.active = nil
		return active
	}
}

struct ScanPackageTaskIdentityState {
	private(set) var currentID: UUID?

	mutating func begin() -> UUID {
		let id = UUID()
		currentID = id
		return id
	}

	mutating func finish(_ id: UUID) -> Bool {
		guard currentID == id else { return false }
		currentID = nil
		return true
	}

	mutating func cancel() -> UUID? {
		let previous = currentID
		currentID = nil
		return previous
	}
}

enum ScanPackageImportTarget {
	static func associateSavedScan(_ scan: Scan, itemID: NSManagedObjectID, in context: NSManagedObjectContext) throws {
		guard let item = try context.existingObject(with: itemID) as? ScanPackageItem,
			!item.isDeleted, item.package != nil else { throw ScanPackageError.invalidRelationship }
		try ScanPackages.addSource(scan, to: item, in: context)
	}
}

@MainActor
enum ScanPackageSourceAccess {
	static func mayDisplayTitles(scans: [Scan], grant: ScanAccessGrant?, access: ScanAccessSession, foreground: Bool) -> Bool {
		guard foreground, let grant, !scans.isEmpty else { return false }
		return (try? access.validate(grant, scans: scans)) != nil
	}
}

@MainActor
struct ScanPackagesView: View {
	@Environment(\.managedObjectContext) private var context
	@FetchRequest(sortDescriptors: [NSSortDescriptor(keyPath: \ScanPackage.updatedAt, ascending: false)]) private var packages: FetchedResults<ScanPackage>
	@State private var packageName = ""
	@State private var message: String?
	@State private var activePackageID: NSManagedObjectID?
	@Binding var importMessage: String?
	@Binding var packagePhotoPickerPresented: Bool
	let isImportBusy: Bool
	let onPickPhotos: (ScanPackageItem, ScanCategory) -> Void
	let onPackagePhotosSelected: ([PhotosPickerItem]) -> Void
	let onPackagePhotosCancelled: () -> Void
	let onPickFiles: (ScanPackageItem, ScanCategory) -> Void
	let onStartCamera: (ScanPackageItem, ScanCategory) -> Void

	private var examples: [ScanPackageTemplate] { ScanPackageDefaults.templates(chinese: SettingsStore.shared.usesChinese) }
	private var savedTemplates: [ScanPackageTemplate] { ScanPackageTemplateStore.load(from: ScannerSettingsDefaults.store) }

	var body: some View {
		ScrollView {
			VStack(alignment: .leading, spacing: 16) {
				VStack(alignment: .leading, spacing: 12) {
					TextField(L10n.t("材料包名称", "Package name"), text: $packageName)
						.textFieldStyle(.roundedBorder).accessibilityIdentifier("packages.name")
					Menu {
						ForEach(examples) { template in
							Button(L10n.t("示例清单 · \(template.name)", "Example checklist · \(template.name)")) { create(template) }
						}
						ForEach(savedTemplates) { template in
							Button(L10n.t("我的清单 · \(template.name)", "My checklist · \(template.name)")) { create(template) }
								.accessibilityIdentifier("packages.template.saved.\(template.name)")
						}
						Button(L10n.t("自定义空清单", "Custom blank checklist")) { create(nil) }
							.accessibilityIdentifier("packages.create.blank")
					} label: {
						Label(L10n.t("新建材料包", "New package"), systemImage: "plus.circle.fill")
							.font(.system(size: 16, weight: .semibold)).foregroundColor(ScanTheme.ink)
							.frame(maxWidth: .infinity, minHeight: 48)
							.background(ScanTheme.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
					}
					.accessibilityIdentifier("packages.create")
				}
				.padding(16).background(ScanTheme.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))

				if let message { Text(message).font(.system(size: 14)).foregroundColor(ScanTheme.muted) }
				if let importMessage { Text(importMessage).font(.system(size: 14, weight: .medium)).foregroundColor(ScanTheme.ink) }
				if packages.isEmpty {
					Text(L10n.t("材料包只保存清单与扫描件关联，不会复制或删除原件。", "Packages save checklists and links; they do not copy or delete source scans."))
						.font(.system(size: 14)).foregroundColor(ScanTheme.muted).padding(16)
				} else {
					ForEach(packages, id: \.objectID) { package in
						NavigationLink(isActive: Binding(
							get: { activePackageID == package.objectID },
							set: { if $0 { activePackageID = package.objectID } else if activePackageID == package.objectID { activePackageID = nil } }
						)) {
							ScanPackageDetailView(package: package, isPresented: Binding(
								get: { activePackageID == package.objectID },
								set: { if !$0 && activePackageID == package.objectID { activePackageID = nil } }
			), importMessage: $importMessage, packagePhotoPickerPresented: $packagePhotoPickerPresented, isImportBusy: isImportBusy, onPickPhotos: onPickPhotos, onPackagePhotosSelected: onPackagePhotosSelected, onPackagePhotosCancelled: onPackagePhotosCancelled, onPickFiles: onPickFiles, onStartCamera: onStartCamera)
						} label: {
							HStack(spacing: 12) {
								Image(systemName: "doc.text.magnifyingglass").foregroundColor(ScanTheme.gold)
								VStack(alignment: .leading, spacing: 4) {
									Text(package.name ?? L10n.t("材料包", "Package")).font(.system(size: 16, weight: .semibold)).foregroundColor(ScanTheme.ink)
									Text(L10n.t("\(package.itemsArray.count) 个清单条目", L10n.count(package.itemsArray.count, "checklist item"))).font(.system(size: 13)).foregroundColor(ScanTheme.muted)
								}
								Spacer()
								Image(systemName: "chevron.right").font(.system(size: 12, weight: .semibold)).foregroundColor(ScanTheme.muted)
							}
							.padding(16).background(ScanTheme.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
						}
						.buttonStyle(.plain)
						.accessibilityIdentifier("packages.open.\(package.id?.uuidString.lowercased() ?? "missing")")
					}
				}
			}
			.padding(20)
		}
		.background(ScanTheme.canvas.ignoresSafeArea())
		.navigationTitle(L10n.t("办事材料包", "Document packages"))
		.navigationBarTitleDisplayMode(.inline)
	}

	private func create(_ template: ScanPackageTemplate?) {
		do {
			let name = packageName.trimmingCharacters(in: .whitespacesAndNewlines)
			_ = try ScanPackages.create(name: name, template: template, in: context)
			packageName = ""
			message = nil
		} catch {
			message = L10n.t("请输入材料包名称后再创建。", "Enter a package name before creating it.")
		}
	}
}

@MainActor
private struct ScanPackageDetailView: View {
	@Environment(\.managedObjectContext) private var context
	@Environment(\.dismiss) private var dismiss
	@Environment(\.scenePhase) private var scenePhase
	@ObservedObject var package: ScanPackage
	@Binding var isPresented: Bool
	@ObservedObject private var access = ScanAccessSession.shared
	@Binding var importMessage: String?
	@Binding var packagePhotoPickerPresented: Bool
	let isImportBusy: Bool
	let onPickPhotos: (ScanPackageItem, ScanCategory) -> Void
	let onPackagePhotosSelected: ([PhotosPickerItem]) -> Void
	let onPackagePhotosCancelled: () -> Void
	let onPickFiles: (ScanPackageItem, ScanCategory) -> Void
	let onStartCamera: (ScanPackageItem, ScanCategory) -> Void

	@State private var exportService = ScanExportService()
	@State private var exportState = ScanExportBatchState()
	@State private var exportTask: Task<Void, Never>?
	@State private var exportTaskIdentity = ScanPackageTaskIdentityState()
	@State private var grant: ScanAccessGrant?
	@State private var packageNameDraft = ""
	@State private var templateNameDraft = ""
	@State private var titleDrafts: [NSManagedObjectID: String] = [:]
	@State private var packagePhotoItems: [PhotosPickerItem] = []
	@State private var newItemTitle = ""
	@State private var purpose = L10n.t("仅用于办理业务", "For this application only")
	@State private var purposeConfirmed = false
	@State private var isAuthorizing = false
	@State private var isPreparing = false
	@State private var errorMessage: String?
	@State private var preparedMessage: String?
	@State private var missingConfirmation = false
	@State private var exportRequestState = ScanPackageExportRequestState()
	@State private var packageSnapshot: ScanPackageExportSnapshot?
	@State private var locallyCommittedPackageUpdates = Set<Date>()
	@State private var identityRequests: [UUID: ScanIdentityConfirmedRequest] = [:]
	@State private var identityScan: Scan?
	@State private var showIdentityEditor = false
	@State private var receivedIdentityRequest = false
	@State private var activeItem: ScanPackageItem?
	@State private var showSourcePicker = false
	@State private var presentedBatch: ScanExportBatch?
	@State private var presentedBatchID: UUID?
	@State private var showExportResult = false
	@State private var isResultDismissing = false
	@State private var showDeletePackageConfirmation = false
	@State private var itemPendingDeletion: ScanPackageItem?

	private var activeSources: [Scan] {
		var result: [Scan] = []
		var seen = Set<UUID>()
		for item in package.itemsArray {
			for association in item.sourcesArray {
				guard let scan = association.scan, !scan.isDeleted, scan.deletedAt == nil,
					let id = scan.id, seen.insert(id).inserted else { continue }
				result.append(scan)
			}
		}
		return result
	}

	private var canReadSourceTitles: Bool {
		ScanPackageSourceAccess.mayDisplayTitles(scans: activeSources, grant: grant, access: access, foreground: scenePhase == .active)
	}

	private var missingItems: [ScanPackageItem] { ScanPackages.missingRequiredItems(in: package) }
	private var currentBatch: ScanExportBatch? { exportState.currentBatch }

	var body: some View {
		ScrollView {
			VStack(alignment: .leading, spacing: 16) {
				packageNameSection
				saveTemplateSection
				checklistSection
				purposeSection
				outputSection
				if let errorMessage { statusCard(errorMessage) }
				if let preparedMessage { statusCard(preparedMessage) }
				if let importMessage { statusCard(importMessage) }
			}
			.padding(20)
		}
		.background(ScanTheme.canvas.ignoresSafeArea())
		.accessibilityIdentifier("packages.detail")
		.navigationTitle(package.name ?? L10n.t("材料包", "Package"))
		.navigationBarTitleDisplayMode(.inline)
		.photosPicker(isPresented: $packagePhotoPickerPresented, selection: $packagePhotoItems, maxSelectionCount: 20, matching: .images)
		.onChange(of: packagePhotoItems) { items in
			guard !items.isEmpty else { return }
			onPackagePhotosSelected(items)
			packagePhotoItems = []
		}
		.onChange(of: packagePhotoPickerPresented) { showing in
			if !showing, packagePhotoItems.isEmpty { onPackagePhotosCancelled() }
		}
		.toolbar {
			ToolbarItem(placement: .destructiveAction) {
				Button(L10n.t("删除材料包", "Delete package"), role: .destructive) { showDeletePackageConfirmation = true }
					.accessibilityIdentifier("packages.delete.request")
			}
		}
		.task { await authorizeSources() }
		.onAppear { packageNameDraft = package.name ?? ""; resetTitleDrafts() }
		.onChange(of: package.updatedAt) { updatedAt in
			if let updatedAt, locallyCommittedPackageUpdates.remove(updatedAt) != nil { return }
			invalidatePackageWork(clearIdentity: true)
			Task { await authorizeSources() }
		}
		.onChange(of: access.generation) { _ in revokeAccess() }
		.onChange(of: scenePhase) { phase in if phase != .active { revokeAccess() } else { Task { await authorizeSources() } } }
		.onChange(of: isPresented) { presented in if !presented { leaveDetail() } }
		.sheet(isPresented: $showSourcePicker) {
			if let activeItem {
				ScanPackageSourcePicker(item: activeItem) { scan in
					do {
						try ScanPackages.addSource(scan, to: activeItem, in: context)
						showSourcePicker = false
					} catch { errorMessage = L10n.t("没能关联这份扫描件。", "Could not link this scan.") }
				}
			}
		}
		.sheet(isPresented: $showIdentityEditor, onDismiss: identityEditorDismissed) {
			if let identityScan {
				ScanIdentityExportView(scan: identityScan, initialPurpose: purpose, packagePDFOnly: true, onConfirmedRequest: acceptIdentityRequest)
			}
		}
		.sheet(isPresented: $showExportResult, onDismiss: dismissResult) {
			if let batch = presentedBatch, let grant {
				NavigationView {
					ScrollView {
						ScanExportResultView(
							artifacts: batch.artifacts,
							service: exportService,
							grant: grant,
							context: context,
							manifest: batch.manifest,
							summary: batch.summary,
							targetMet: batch.artifacts.allSatisfy(\.targetMet),
							isEnabled: exportState.currentBatch?.id == batch.id,
							identityPreviewURLs: [],
							privacyConfirmationArtifactID: identityRequests.isEmpty ? nil : batch.artifacts.first?.id,
							isPrivacyConfirmed: false,
							canConfirmPrivacy: exportState.currentBatch?.id == batch.id,
							privacyPreviewArtifacts: batch.artifacts.contains(where: { $0.kind == .zip })
								? batch.constituentPDFs.filter { artifact in
									artifact.sourcePages.contains { identityRequests[$0.scanID] != nil }
								}
								: (identityRequests.isEmpty ? [] : batch.artifacts),
							privacyReviewArtifacts: batch.artifacts.contains(where: { $0.kind == .zip })
								? batch.constituentPDFs.filter { artifact in
									artifact.sourcePages.contains { identityRequests[$0.scanID] != nil }
								}
								: [],
							onConfirmPrivacy: {
								guard exportState.currentBatch?.id == batch.id,
								      batch.artifacts.count == 1, let artifact = batch.artifacts.first else { return false }
								do { try exportService.validate(artifact, grant: grant, context: context); return true }
								catch { return false }
							},
							onBegin: { beginConsumer(batch) },
							onFinish: { result in finishConsumer(batch, result: result) },
							onCancel: { _ = ScanPackageExportConsumer.cancel(batch.id, state: &exportState, service: exportService) },
							onSaveIdentityCopy: nil,
							onAcceptOversize: nil
						).padding(20)
					}
					.background(ScanTheme.canvas.ignoresSafeArea())
					.navigationTitle(L10n.t("材料包交付", "Package delivery"))
					.navigationBarTitleDisplayMode(.inline)
				}
			}
		}
		.confirmationDialog(L10n.t("必需材料尚未齐全", "Required materials are missing"), isPresented: $missingConfirmation) {
			Button(L10n.t("仍生成未齐全的文件", "Continue with an incomplete package")) {
			exportRequestState.continueIncomplete(startExport)
			}.accessibilityIdentifier("packages.missing.continue")
			Button(L10n.t("返回补齐材料", "Go back and add materials"), role: .cancel) { exportRequestState.cancelOrInvalidate() }
				.accessibilityIdentifier("packages.missing.cancel")
		} message: {
			Text(missingItems.map { $0.title ?? "" }.joined(separator: L10n.t("、", ", ")))
		}
		.confirmationDialog(L10n.t("删除材料包？", "Delete this package?"), isPresented: $showDeletePackageConfirmation, titleVisibility: .visible) {
			Button(L10n.t("删除清单", "Delete checklist"), role: .destructive) {
				invalidatePackageWork(clearIdentity: true)
				do { try ScanPackages.delete(package, in: context); dismiss() }
				catch { errorMessage = L10n.t("删除失败；原件仍保留。", "Deletion failed; source scans remain untouched.") }
			}.accessibilityIdentifier("packages.delete.confirm")
			Button(L10n.t("取消", "Cancel"), role: .cancel) {}
		} message: {
			Text(L10n.t("只删除材料包、条目和关联，不删除来源扫描件。", "Only the package, checklist items, and links are removed; source scans stay intact."))
		}
	}

	private var packageNameSection: some View {
		HStack(spacing: 8) {
			TextField(L10n.t("材料包名称", "Package name"), text: $packageNameDraft)
				.textFieldStyle(.roundedBorder).onSubmit { _ = commitPackageName() }.accessibilityIdentifier("packages.name.edit")
			Button(L10n.t("保存", "Save")) { _ = commitPackageName() }
				.buttonStyle(SettingsPressStyle()).disabled(packageNameDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
				.accessibilityIdentifier("packages.name.save")
		}
		.padding(16).background(ScanTheme.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
	}

	private var saveTemplateSection: some View {
		VStack(alignment: .leading, spacing: 8) {
			TextField(L10n.t("保存当前清单为模板", "Save checklist as template"), text: $templateNameDraft)
				.textFieldStyle(.roundedBorder).accessibilityIdentifier("packages.template.name")
			Button(L10n.t("保存模板", "Save template")) { saveTemplate() }
				.disabled(templateNameDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || package.itemsArray.isEmpty)
				.accessibilityIdentifier("packages.template.save")
		}
		.padding(16).background(ScanTheme.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
	}

	private func saveTemplate() {
		let entries = package.itemsArray.map { ScanPackageTemplate.Entry(title: $0.title ?? "", required: $0.required) }
		do {
			try ScanPackageTemplateStore.save(.init(name: templateNameDraft, entries: entries), to: ScannerSettingsDefaults.store)
			templateNameDraft = ""
			errorMessage = nil
		} catch {
			errorMessage = L10n.t("模板名称或清单无效，现有模板未更改。", "The template name or checklist is invalid; saved templates were unchanged.")
		}
	}

	private var checklistSection: some View {
		VStack(alignment: .leading, spacing: 12) {
			HStack {
				Text(L10n.t("清单", "Checklist")).font(.system(size: 16, weight: .semibold)).foregroundColor(ScanTheme.ink)
				Spacer()
				if !missingItems.isEmpty {
					Label(L10n.t("未齐全 · \(missingItems.count)", "Incomplete · \(missingItems.count)"), systemImage: "exclamationmark.triangle.fill")
						.font(.system(size: 12, weight: .semibold)).foregroundColor(ScanTheme.gold)
				}
			}
			ForEach(package.itemsArray, id: \.objectID) { item in itemRow(item) }
			HStack(spacing: 8) {
				TextField(L10n.t("添加自定义条目", "Add a custom item"), text: $newItemTitle).textFieldStyle(.roundedBorder).accessibilityIdentifier("packages.item.new.title")
				Button(L10n.t("添加", "Add"), action: addItem).disabled(newItemTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
					.accessibilityIdentifier("packages.item.add")
			}
			if isAuthorizing { ProgressView(L10n.t("正在验证扫描件访问权限…", "Verifying scan access…")) }
		}
		.padding(16).frame(maxWidth: .infinity, alignment: .leading)
		.background(ScanTheme.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
	}

	private func itemRow(_ item: ScanPackageItem) -> some View {
		VStack(alignment: .leading, spacing: 9) {
			HStack(spacing: 8) {
				TextField(L10n.t("条目名称", "Item name"), text: Binding(
					get: { titleDrafts[item.objectID] ?? item.title ?? "" },
					set: { titleDrafts[item.objectID] = $0 }
				)).textFieldStyle(.roundedBorder).onSubmit { commit(item) }
					.accessibilityIdentifier("packages.item.\(item.order).title")
				Toggle(L10n.t("必需", "Required"), isOn: Binding(
					get: { item.required }, set: { value in
						do { try ScanPackages.update(item, title: titleDrafts[item.objectID] ?? item.title ?? "", required: value, in: context); invalidatePackageWork(clearIdentity: true) }
						catch { errorMessage = L10n.t("保存清单失败。", "Could not save the checklist.") }
					}
				)).labelsHidden().accessibilityLabel(L10n.t("必需条目", "Required item"))
				Button(role: .destructive) { itemPendingDeletion = item } label: { Image(systemName: "trash") }
					.accessibilityLabel(L10n.t("删除条目", "Delete item"))
					.accessibilityIdentifier("packages.item.delete.request.\(item.order)")
				if let index = package.itemsArray.firstIndex(of: item) {
					Button { moveItem(item, from: index, delta: -1) } label: { Image(systemName: "chevron.up") }
						.accessibilityLabel(L10n.t("上移条目", "Move item up"))
						.accessibilityIdentifier("packages.item.\(item.order).moveUp").disabled(index == 0)
					Button { moveItem(item, from: index, delta: 1) } label: { Image(systemName: "chevron.down") }
						.accessibilityLabel(L10n.t("下移条目", "Move item down"))
						.accessibilityIdentifier("packages.item.\(item.order).moveDown").disabled(index == package.itemsArray.count - 1)
				}
			}
			ForEach(item.sourcesArray, id: \.objectID) { association in
				HStack(spacing: 8) {
					Text(sourceTitle(association)).font(.system(size: 13)).foregroundColor(association.scan?.deletedAt == nil ? ScanTheme.muted : ScanTheme.gold)
					Spacer()
					Button { moveSource(association, in: item, delta: -1) } label: { Image(systemName: "chevron.up") }.disabled(association == item.sourcesArray.first)
					Button { moveSource(association, in: item, delta: 1) } label: { Image(systemName: "chevron.down") }.disabled(association == item.sourcesArray.last)
					Button(role: .destructive) { removeSource(association) } label: { Image(systemName: "xmark.circle") }
				}
				.padding(.leading, 10)
			}
			HStack {
				Button { activeItem = item; showSourcePicker = true } label: { Label(L10n.t("选择已有扫描件", "Choose existing scan"), systemImage: "doc.badge.plus") }
					.font(.system(size: 13, weight: .medium))
					.accessibilityIdentifier("packages.item.\(item.order).chooseSource")
				Menu {
					ForEach(ScanCategory.allCases) { category in
						Section(category.title) {
							Button(L10n.t("扫描新增", "Scan new"), systemImage: "doc.viewfinder") { onStartCamera(item, category) }
							Button(L10n.t("从相册导入", "Import from Photos"), systemImage: "photo.on.rectangle") { onPickPhotos(item, category) }
							Button(L10n.t("从文件导入", "Import from Files"), systemImage: "folder") { onPickFiles(item, category) }
						}
					}
					} label: { Image(systemName: "ellipsis.circle").font(.system(size: 18)) }
					.accessibilityLabel(L10n.t("扫描或导入材料", "Scan or import material"))
					.disabled(isImportBusy)
			}
		}
		.padding(10).background(ScanTheme.well, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
		.confirmationDialog(L10n.t("移除清单条目？", "Remove checklist item?"), isPresented: Binding(get: { itemPendingDeletion?.objectID == item.objectID }, set: { if !$0 { itemPendingDeletion = nil } }), titleVisibility: .visible) {
			Button(L10n.t("仅移除此条目及关联", "Remove only this item and its links"), role: .destructive) {
				delete(item)
				itemPendingDeletion = nil
			}.accessibilityIdentifier("packages.item.delete.confirm")
			Button(L10n.t("取消", "Cancel"), role: .cancel) { itemPendingDeletion = nil }
				.accessibilityIdentifier("packages.item.delete.cancel")
		} message: {
			Text(L10n.t("只移除此条目及其关联，不删除来源扫描件。", "Only this checklist item and its links are removed; source scans are not deleted."))
		}
	}

	private var purposeSection: some View {
		VStack(alignment: .leading, spacing: 10) {
			Text(L10n.t("统一用途", "Shared purpose")).font(.system(size: 15, weight: .semibold)).foregroundColor(ScanTheme.ink)
			TextField(L10n.t("填写本次材料用途", "Enter the purpose for this package"), text: Binding(get: { purpose }, set: { value in
				guard value != purpose else { return }
				purpose = value; purposeConfirmed = false; identityRequests.removeAll(); invalidatePackageWork(clearIdentity: true)
			})).textFieldStyle(.roundedBorder).accessibilityIdentifier("packages.purpose")
			Button(purposeConfirmed ? L10n.t("已确认本次用途", "Purpose confirmed") : L10n.t("确认本次统一用途", "Confirm this shared purpose")) {
				let cleaned = purpose.trimmingCharacters(in: .whitespacesAndNewlines)
				guard !cleaned.isEmpty else { errorMessage = L10n.t("请先填写用途。", "Enter a purpose first."); return }
				purpose = cleaned
				purposeConfirmed = true
			}.buttonStyle(SettingsPressStyle()).accessibilityIdentifier("packages.purpose.confirm")
		}
		.padding(16).frame(maxWidth: .infinity, alignment: .leading)
		.background(ScanTheme.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
	}

	private var outputSection: some View {
		VStack(alignment: .leading, spacing: 10) {
			Text(L10n.t("交付方式", "Delivery format")).font(.system(size: 15, weight: .semibold)).foregroundColor(ScanTheme.ink)
			Button { requestExport(.pdf) } label: { Label(L10n.t("制作合并 PDF", "Create combined PDF"), systemImage: "doc.richtext") }
				.buttonStyle(SettingsPressStyle()).disabled(isPreparing || isAuthorizing || !purposeConfirmed)
				.accessibilityIdentifier("packages.output.pdf")
			Button { requestExport(.zip) } label: { Label(L10n.t("制作分文件 ZIP", "Create separate-file ZIP"), systemImage: "archivebox") }
				.buttonStyle(SettingsPressStyle()).disabled(isPreparing || isAuthorizing || !purposeConfirmed)
				.accessibilityIdentifier("packages.output.zip")
			if isPreparing { ProgressView(L10n.t("正在生成安全文件…", "Preparing safe files…")) }
		}
		.padding(16).frame(maxWidth: .infinity, alignment: .leading)
		.background(ScanTheme.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
	}

	private func statusCard(_ text: String) -> some View {
		Text(text).font(.system(size: 14, weight: .medium)).foregroundColor(ScanTheme.ink)
			.padding(14).frame(maxWidth: .infinity, alignment: .leading)
			.background(ScanTheme.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
	}

	private func sourceTitle(_ association: ScanPackageSource) -> String {
		guard let scan = association.scan else { return L10n.t("来源扫描件已删除", "Source scan deleted") }
		if scan.deletedAt != nil { return L10n.t("来源位于最近删除", "Source is in Recently Deleted") }
		guard canReadSourceTitles else { return L10n.t("已关联扫描件（等待验证）", "Linked scan (access not verified)") }
		return scan.title ?? L10n.t("扫描件", "Scan")
	}

	private func addItem() {
		do {
			let item = try ScanPackages.addItem(title: newItemTitle, to: package, in: context)
			titleDrafts[item.objectID] = item.title
			newItemTitle = ""; invalidatePackageWork(clearIdentity: true)
		} catch { errorMessage = L10n.t("请输入有效的条目名称。", "Enter a valid item name.") }
	}

	@discardableResult
	private func commitPackageName() -> Bool {
		do {
			let oldUpdatedAt = package.updatedAt
			try ScanPackages.rename(package, to: packageNameDraft, in: context)
			if package.updatedAt != oldUpdatedAt, let updatedAt = package.updatedAt { locallyCommittedPackageUpdates.insert(updatedAt) }
			packageNameDraft = package.name ?? ""
			invalidatePackageWork(clearIdentity: true); errorMessage = nil
			return true
		} catch { errorMessage = L10n.t("材料包名称不能为空。", "Package names cannot be empty."); return false }
	}

	private func resetTitleDrafts() {
		for item in package.itemsArray { titleDrafts[item.objectID] = item.title ?? "" }
	}

	private func commit(_ item: ScanPackageItem) {
		do {
			try ScanPackages.update(item, title: titleDrafts[item.objectID] ?? item.title ?? "", required: item.required, in: context)
			invalidatePackageWork(clearIdentity: true); errorMessage = nil
		} catch { errorMessage = L10n.t("条目名称不能为空。", "Item names cannot be empty.") }
	}

	private func delete(_ item: ScanPackageItem) {
		do { try ScanPackages.delete(item, in: context); titleDrafts.removeValue(forKey: item.objectID); invalidatePackageWork(clearIdentity: true) }
		catch { errorMessage = L10n.t("删除条目失败。", "Could not delete the checklist item.") }
	}

	private func moveItem(_ item: ScanPackageItem, from index: Int, delta: Int) {
		let destination = delta < 0 ? index - 1 : index + 2
		do { try ScanPackages.moveItems(in: package, from: IndexSet(integer: index), to: destination, context: context); invalidatePackageWork(clearIdentity: true) }
		catch { errorMessage = L10n.t("调整清单顺序失败。", "Could not reorder the checklist.") }
	}

	private func removeSource(_ source: ScanPackageSource) {
		do { try ScanPackages.removeSource(source, in: context); invalidatePackageWork(clearIdentity: true) }
		catch { errorMessage = L10n.t("移除关联失败。", "Could not remove the source link.") }
	}

	private func moveSource(_ source: ScanPackageSource, in item: ScanPackageItem, delta: Int) {
		guard let index = item.sourcesArray.firstIndex(of: source) else { return }
		do { try ScanPackages.moveSource(source, in: item, to: index + delta, context: context); invalidatePackageWork(clearIdentity: true) }
		catch { errorMessage = L10n.t("调整材料顺序失败。", "Could not reorder the materials.") }
	}

	private func commitDrafts() throws {
		for item in package.itemsArray {
			let title = titleDrafts[item.objectID] ?? item.title ?? ""
			if title != item.title {
				try ScanPackages.update(item, title: title, required: item.required, in: context)
				if let updatedAt = package.updatedAt { locallyCommittedPackageUpdates.insert(updatedAt) }
			}
		}
	}

	private func authorizeSources() async {
		let scans = activeSources
		guard !scans.isEmpty else { grant = nil; isAuthorizing = false; return }
		if let grant, (try? access.validate(grant, scans: scans)) != nil { isAuthorizing = false; return }
		isAuthorizing = true
		defer { isAuthorizing = false }
		do { grant = try await access.authorize(scans: scans, reason: L10n.t("查看和制作材料包", "View and prepare a document package")) }
		catch { grant = nil; errorMessage = L10n.t("无法验证扫描件访问权限。", "Could not verify scan access.") }
	}

	private func requestExport(_ format: ScanPackageOutputFormat) {
		guard commitPackageName() else { exportRequestState.cancelOrInvalidate(); return }
		do { try commitDrafts() }
		catch { exportRequestState.cancelOrInvalidate(); errorMessage = L10n.t("请修正空白条目后再生成。", "Fix blank checklist items before preparing files."); return }
		if !exportRequestState.stage(format, hasMissingItems: !missingItems.isEmpty) { missingConfirmation = true; return }
		startExport(format)
	}

	private func startExport(_ format: ScanPackageOutputFormat) {
		errorMessage = nil
		exportTask?.cancel()
		let operationID = exportTaskIdentity.begin()
		exportTask = Task {
			defer { if exportTaskIdentity.finish(operationID) { exportTask = nil } }
			await authorizeSources()
			guard !Task.isCancelled, exportTaskIdentity.currentID == operationID else { return }
			guard let grant, !activeSources.isEmpty else { errorMessage = L10n.t("请先关联至少一份有效扫描件。", "Link at least one active scan first."); return }
			do {
				try access.validate(grant, scans: activeSources)
				let snapshot = try ScanPackages.snapshot(package, in: context)
				packageSnapshot = snapshot
				let nextIdentity = activeSources.first { scan in scan.scanCategory == .identity && identityRequests[scan.id ?? UUID()] == nil }
				if let nextIdentity {
					identityScan = nextIdentity
					showIdentityEditor = true
					return
				}
				try await preparePackage(format, snapshot: snapshot, sources: activeSources, grant: grant, operationID: operationID)
			} catch {
				guard !Task.isCancelled, exportTaskIdentity.currentID == operationID else { return }
				errorMessage = L10n.t("扫描件或清单已变化，请重新核对。", "A source or checklist changed. Review it again.")
			}
		}
	}

	private func acceptIdentityRequest(_ confirmed: ScanIdentityConfirmedRequest) {
		guard let packageSnapshot else { errorMessage = L10n.t("材料包已变化，请重新开始。", "The package changed. Start again."); return }
		do {
			try ScanPackages.validate(packageSnapshot, package: package, in: context)
			try ScanPackages.validateIdentityRequest(confirmed, in: context)
			let watermark = confirmed.request.options.watermark ?? ""
			guard let scanID = confirmed.request.pages.first?.scanID, purposeConfirmed,
				watermark == purpose || watermark.hasPrefix(purpose + " ·") else { throw ScanPackageError.stale }
			identityRequests[scanID] = confirmed
			receivedIdentityRequest = true
			showIdentityEditor = false
		} catch {
			errorMessage = L10n.t("证件页已变化或未完成核对，请重新核对。", "Identity pages changed or were not fully reviewed. Review them again.")
			showIdentityEditor = false
		}
	}

	private func identityEditorDismissed() {
		guard isPresented else {
			receivedIdentityRequest = false
			identityScan = nil
			identityRequests.removeAll()
			packageSnapshot = nil
			exportRequestState.cancelOrInvalidate()
			return
		}
		guard receivedIdentityRequest else {
			identityScan = nil
			identityRequests.removeAll()
			packageSnapshot = nil
			exportRequestState.cancelOrInvalidate()
			return
		}
		receivedIdentityRequest = false
		identityScan = nil
		guard let pendingFormat = exportRequestState.pendingFormat, let packageSnapshot, let grant else { return }
		do {
			try ScanPackages.validate(packageSnapshot, package: package, in: context)
			try access.validate(grant, scans: activeSources)
			if let next = activeSources.first(where: { $0.scanCategory == .identity && identityRequests[$0.id ?? UUID()] == nil }) {
				identityScan = next
				DispatchQueue.main.async { showIdentityEditor = true }
			} else {
				startPackagePreparation(pendingFormat, snapshot: packageSnapshot, sources: activeSources, grant: grant)
			}
		} catch {
			identityRequests.removeAll()
			errorMessage = L10n.t("来源在证件核对期间发生变化，请重新开始。", "A source changed during identity review. Start again.")
		}
	}

	private func startPackagePreparation(_ format: ScanPackageOutputFormat, snapshot: ScanPackageExportSnapshot, sources: [Scan], grant: ScanAccessGrant) {
		exportTask?.cancel()
		let operationID = exportTaskIdentity.begin()
		exportTask = Task {
			defer { if exportTaskIdentity.finish(operationID) { exportTask = nil } }
			do { try await preparePackage(format, snapshot: snapshot, sources: sources, grant: grant, operationID: operationID) }
			catch {
				guard !Task.isCancelled, exportTaskIdentity.currentID == operationID else { return }
				errorMessage = L10n.t("材料包生成失败，请检查来源后重试。", "Could not prepare the package. Review its sources and try again.")
			}
		}
	}

	private func preparePackage(_ format: ScanPackageOutputFormat, snapshot: ScanPackageExportSnapshot, sources: [Scan], grant: ScanAccessGrant, operationID: UUID) async throws {
		guard !isPreparing else { throw ScanExportError.cancelled }
		isPreparing = true
		let generation = exportState.beginGeneration()
		if let old = generation.released { exportService.releaseGroup(old.artifacts) }
		defer { isPreparing = false }
		let packageID = package.objectID
		let context = self.context
		let access = self.access
		let identityRequests = self.identityRequests
		let frozenScans = sources
		let validate: @MainActor () throws -> Void = {
			guard let currentPackage = try context.existingObject(with: packageID) as? ScanPackage else { throw ScanPackageError.stale }
			try ScanPackages.validate(snapshot, package: currentPackage, in: context)
			try access.validate(grant, scans: frozenScans)
			for request in identityRequests.values { try ScanPackages.validateIdentityRequest(request, in: context) }
		}
		let batch = try await ScanPackageExportBuilder.prepare(package: package, snapshot: snapshot, sources: sources, identityRequests: identityRequests, purpose: purpose, format: format, grant: grant, context: context, exportService: exportService, validate: validate)
		guard !Task.isCancelled, exportTaskIdentity.currentID == operationID else { exportService.releaseGroup(batch.artifacts); return }
		let replaced = exportState.publish(batch, token: generation.token)
		guard exportState.accepts(generation.token) else { exportService.releaseGroup(batch.artifacts); return }
		if let replaced { exportService.releaseGroup(replaced.artifacts) }
		presentedBatch = batch; presentedBatchID = batch.id; showExportResult = true
	}

	private func beginConsumer(_ batch: ScanExportBatch) -> Bool {
		guard exportState.beginConsumer(batch.id), let grant else { return false }
		do {
			for artifact in batch.artifacts { try exportService.validate(artifact, grant: grant, context: context) }
			return true
		} catch {
			_ = ScanPackageExportConsumer.cancel(batch.id, state: &exportState, service: exportService)
			errorMessage = L10n.t("材料来源已变化，请重新生成。", "Package sources changed. Prepare the files again.")
			return false
		}
	}

	private func finishConsumer(_ batch: ScanExportBatch, result: String?) {
		if let released = exportState.finishConsumer(batch.id) { exportService.releaseGroup(released.artifacts) }
		if let result { preparedMessage = result }
		if presentedBatchID == batch.id { presentedBatch = nil; presentedBatchID = nil }
	}

	private func dismissResult() {
		guard !isResultDismissing else { isResultDismissing = false; return }
		if let id = presentedBatchID, let released = exportState.dismiss(id) { exportService.releaseGroup(released.artifacts) }
		presentedBatch = nil; presentedBatchID = nil
	}

	private func revokeAccess() {
		grant = nil
		invalidatePackageWork(clearIdentity: true)
		if scenePhase == .active { Task { await authorizeSources() } }
	}

	private func leaveDetail() {
		invalidatePackageWork(clearIdentity: true)
	}

	private func invalidatePackageWork(clearIdentity: Bool) {
		exportTask?.cancel(); exportTask = nil; _ = exportTaskIdentity.cancel()
		if let released = exportState.invalidate() { exportService.releaseGroup(released.artifacts) }
		packageSnapshot = nil; exportRequestState.cancelOrInvalidate()
		if clearIdentity { identityRequests.removeAll() }
		if showExportResult { isResultDismissing = true; showExportResult = false }
	}
}

@MainActor
private struct ScanPackageSourcePicker: View {
	@Environment(\.dismiss) private var dismiss
	@Environment(\.managedObjectContext) private var context
	@Environment(\.scenePhase) private var scenePhase
	@ObservedObject private var access = ScanAccessSession.shared
	@ObservedObject var item: ScanPackageItem
	@FetchRequest(sortDescriptors: [NSSortDescriptor(keyPath: \Scan.timestamp, ascending: false)], predicate: NSPredicate(format: "deletedAt == nil")) private var scans: FetchedResults<Scan>
	@State private var grant: ScanAccessGrant?
	@State private var errorMessage: String?
	@State private var isAuthorizing = false
	@State private var needsAuthorizationRefresh = false
	let onSelect: (Scan) -> Void

	var body: some View {
		NavigationView {
			List {
				if mayDisplayTitles, let grant {
			ForEach(scans, id: \.objectID) { scan in
				Button {
							guard (try? access.validate(grant, scans: [scan])) != nil else { errorMessage = L10n.t("访问权限已失效。", "Scan access expired."); return }
							onSelect(scan)
							dismiss()
						} label: {
							HStack { Text(scan.title ?? L10n.t("扫描件", "Scan")); Spacer(); Text(scan.scanCategory.title).foregroundColor(ScanTheme.muted) }
						}.accessibilityIdentifier("packages.source.select.\(scan.id?.uuidString.lowercased() ?? "missing")")
					}
				} else {
					if scans.isEmpty { Text(L10n.t("当前没有可选的扫描件。", "There are no scans to choose.")) }
					else if isAuthorizing { ProgressView(L10n.t("正在验证扫描件访问权限…", "Verifying scan access…")) }
					else { Text(errorMessage ?? L10n.t("重新验证后显示扫描件。", "Scans are hidden until access is verified again.")) }
				}
				if let errorMessage { Text(errorMessage).foregroundColor(ScanTheme.gold) }
			}
			.navigationTitle(L10n.t("选择扫描件", "Choose a scan"))
			.navigationBarTitleDisplayMode(.inline)
			.toolbar { ToolbarItem(placement: .cancellationAction) { Button(L10n.t("取消", "Cancel"), action: dismiss.callAsFunction) } }
		}
		.task { await authorize() }
		.onChange(of: access.generation) { _ in
			grant = nil
			requestAuthorizationRefresh()
		}
		.onChange(of: scenePhase) { phase in
			grant = nil
			requestAuthorizationRefresh()
		}
		.onChange(of: scans.count) { _ in
			grant = nil
			requestAuthorizationRefresh()
		}
	}

	private var mayDisplayTitles: Bool {
		ScanPackageSourceAccess.mayDisplayTitles(scans: Array(scans), grant: grant, access: access, foreground: scenePhase == .active)
	}

	private func authorize() async {
		guard !scans.isEmpty else { grant = nil; errorMessage = L10n.t("当前没有可选的扫描件。", "There are no scans to choose."); return }
		isAuthorizing = true
		let authorizedScans = Array(scans)
		defer {
			isAuthorizing = false
			if needsAuthorizationRefresh {
				needsAuthorizationRefresh = false
				requestAuthorizationRefresh()
			}
		}
		do {
			let newGrant = try await access.authorize(scans: authorizedScans, reason: L10n.t("选择已有材料", "Choose existing material"))
			guard Set(authorizedScans.map(\.objectID)) == Set(scans.map(\.objectID)) else {
				grant = nil
				needsAuthorizationRefresh = true
				return
			}
			try access.validate(newGrant, scans: authorizedScans)
			grant = newGrant
			errorMessage = nil
		} catch {
			grant = nil
			errorMessage = L10n.t("无法验证扫描件访问权限；扫描件名称已隐藏。", "Could not verify scan access; scan titles are hidden.")
		}
	}

	private func requestAuthorizationRefresh() {
		guard scenePhase == .active else { needsAuthorizationRefresh = false; return }
		guard !isAuthorizing else { needsAuthorizationRefresh = true; return }
		Task { await authorize() }
	}
}
