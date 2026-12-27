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

struct ScanPackageSourceAccess {
	private(set) var isAuthorizing = false
	private(set) var needsAuthorization = true

	mutating func invalidate() { needsAuthorization = true }

	mutating func begin(phase: ScenePhase) -> Bool {
		guard phase == .active, needsAuthorization, !isAuthorizing else { return false }
		isAuthorizing = true
		needsAuthorization = false
		return true
	}

	mutating func finish() { isAuthorizing = false }

	static func activeSources(in package: ScanPackage) -> [Scan] {
		var seen = Set<NSManagedObjectID>()
		return package.itemsArray.flatMap { item in
			item.sourcesArray.compactMap { association -> Scan? in
				guard let scan = association.scan, !scan.isDeleted, scan.deletedAt == nil,
					seen.insert(scan.objectID).inserted else { return nil }
				return scan
			}
		}
	}

	@MainActor
	static func mayDisplayTitles(scans: [Scan], grant: ScanAccessGrant?, access: ScanAccessSession, foreground: Bool) -> Bool {
		guard foreground, let grant, !scans.isEmpty else { return false }
		return (try? access.validate(grant, scans: scans)) != nil
	}

	@MainActor
	static func isCurrent(_ package: ScanPackage, snapshot: ScanPackageExportSnapshot?, grant: ScanAccessGrant?, access: ScanAccessSession) -> Bool {
		guard let context = package.managedObjectContext, !package.isDeleted, let grant,
			(try? access.validate(grant, scans: activeSources(in: package))) != nil else { return false }
		guard let snapshot else { return true }
		return (try? ScanPackages.validate(snapshot, package: package, in: context)) != nil
	}
}

struct ScanPackageDrafts {
	private var edits: [NSManagedObjectID: (original: String, value: String)] = [:]

	subscript(id: NSManagedObjectID, saved: String?) -> String {
		get { edits[id]?.value ?? saved ?? "" }
		set {
			let original = edits[id]?.original ?? saved ?? ""
			edits[id] = newValue == (saved ?? "") ? nil : (original, newValue)
		}
	}

	mutating func discard(_ id: NSManagedObjectID) { edits[id] = nil }

	func template(name: String, for package: ScanPackage) throws -> ScanPackageTemplate {
		let packageID = package.objectID
		guard !package.isDeleted, !packageID.isTemporaryID, let coordinator = package.managedObjectContext?.persistentStoreCoordinator else { throw ScanPackageError.stale }
		let packageName = package.name
		let items = package.itemsArray
		guard Set(edits.keys).subtracting([packageID]).isSubset(of: items.map(\.objectID)) else { throw ScanPackageError.stale }
		let entries = try items.map { item in
			ScanPackageTemplate.Entry(title: try validated(item.objectID, saved: item.title), required: item.required)
		}
		let baseline = items.map { (id: $0.objectID, title: $0.title, required: $0.required) }
		try ScanPageTransaction.perform(coordinator: coordinator, mergingInto: []) { transaction in
			guard let current = try? transaction.existingObject(with: packageID) as? ScanPackage,
				!current.isDeleted, current.name == packageName,
				current.itemsArray.elementsEqual(baseline, by: { item, expected in
					item.objectID == expected.id && item.title == expected.title && item.required == expected.required
				}) else { throw ScanPackageError.stale }
		}
		return .init(name: name, entries: entries)
	}

	private func validated(_ id: NSManagedObjectID, saved: String?) throws -> String {
		if let edit = edits[id], edit.original != (saved ?? ""), edit.value != saved { throw ScanPackageError.stale }
		let value = self[id, saved].trimmingCharacters(in: .whitespacesAndNewlines)
		guard !value.isEmpty else { throw ScanPackageError.invalidName }
		return value
	}

	mutating func commit(_ package: ScanPackage, only field: NSManagedObjectID? = nil, required: Bool? = nil, in context: NSManagedObjectContext) throws {
		guard package.managedObjectContext === context, !package.isDeleted, let coordinator = context.persistentStoreCoordinator else { throw ScanPackageError.stale }
		let packageID = package.objectID
		if field == nil || field == packageID { _ = try validated(packageID, saved: package.name) }
		let ids = field.map { [$0] } ?? Array(edits.keys)
		guard !ids.isEmpty, required != nil || ids.contains(where: { edits[$0] != nil }) else { return }
		for id in ids where id != packageID {
			guard let item = try? context.existingObject(with: id) as? ScanPackageItem, !item.isDeleted, item.package == package else { throw ScanPackageError.stale }
			_ = try validated(id, saved: item.title)
		}
		let drafts = self
		try ScanPageTransaction.perform(coordinator: coordinator, mergingInto: [context]) { transaction in
			guard let local = try? transaction.existingObject(with: packageID) as? ScanPackage, !local.isDeleted else { throw ScanPackageError.stale }
			for id in ids {
				if id == packageID {
					local.name = try drafts.validated(id, saved: local.name)
				} else {
					guard let item = try? transaction.existingObject(with: id) as? ScanPackageItem,
						!item.isDeleted, item.package == local else { throw ScanPackageError.stale }
					let title = try drafts.validated(id, saved: item.title)
					if drafts.edits[id] != nil { item.title = title }
					if let required { item.required = required }
				}
			}
			if transaction.hasChanges { local.updatedAt = Date() }
		}
		for id in ids { discard(id) }
	}
}

@MainActor
struct ScanPackagesView: View {
	@Environment(\.managedObjectContext) private var context
	@FetchRequest(librarySort: [NSSortDescriptor(keyPath: \ScanPackage.updatedAt, ascending: false)]) private var packages: FetchedResults<ScanPackage>
	@State private var packageName = ""
	@FocusState private var isNameFocused: Bool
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
						.focused($isNameFocused)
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
		.scrollDismissesKeyboard(.immediately)
		.background(ScanTheme.canvas.ignoresSafeArea())
		.navigationTitle(L10n.t("办事材料包", "Document packages"))
		.navigationBarTitleDisplayMode(.inline)
	}

	private func create(_ template: ScanPackageTemplate?) {
		isNameFocused = false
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
	private enum Field: Hashable { case name, template, newItem, purpose, item(NSManagedObjectID) }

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
	@FocusState private var focusedField: Field?
	@State private var drafts = ScanPackageDrafts()
	@State private var showDraftConflict = false
	@State private var templateNameDraft = ""
	@State private var packagePhotoItems: [PhotosPickerItem] = []
	@State private var newItemTitle = ""
	@State private var purpose = L10n.t("仅用于办理业务", "For this application only")
	@State private var purposeConfirmed = false
	@State private var sourceAccess = ScanPackageSourceAccess()
	@State private var isPreparing = false
	@State private var errorMessage: String?
	@State private var preparedMessage: String?
	@State private var missingConfirmation = false
	@State private var exportRequestState = ScanPackageExportRequestState()
	@State private var packageSnapshot: ScanPackageExportSnapshot?
	@State private var locallyCommittedUpdate: Date?
	@State private var identityRequests: [UUID: ScanIdentityConfirmedRequest] = [:]
	@State private var identityScan: Scan?
	@State private var showIdentityEditor = false
	@State private var receivedIdentityRequest = false
	@State private var activeItem: ScanPackageItem?
	@State private var showSourcePicker = false
	@State private var presentedBatch: ScanExportBatch?
	@State private var showExportResult = false
	@State private var showDeletePackageConfirmation = false
	@State private var itemPendingDeletion: ScanPackageItem?

	private var activeSources: [Scan] { ScanPackageSourceAccess.activeSources(in: package) }

	private var canReadSourceTitles: Bool {
		ScanPackageSourceAccess.mayDisplayTitles(scans: activeSources, grant: grant, access: access, foreground: scenePhase == .active)
	}

	private var hasCurrentAccess: Bool {
		ScanPackageSourceAccess.isCurrent(package, snapshot: packageSnapshot, grant: grant, access: access)
	}

	private var missingItems: [ScanPackageItem] { ScanPackages.missingRequiredItems(in: package) }
	private var packageNameDraft: String { drafts[package.objectID, package.name] }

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
		.scrollDismissesKeyboard(.immediately)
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
		.onChange(of: package.updatedAt) { updatedAt in
			defer { locallyCommittedUpdate = nil }
			if let updatedAt, locallyCommittedUpdate == updatedAt { return }
			invalidatePackageWork(clearIdentity: true)
			sourceAccess.invalidate()
			Task { await authorizeSources() }
		}
		.onReceive(NotificationCenter.default.publisher(for: .NSManagedObjectContextObjectsDidChange, object: context)) { notification in
			handleSourceContextChange(notification)
		}
		.onChange(of: access.generation) { _ in if !hasCurrentAccess { revokeAccess() } }
		.onChange(of: scenePhase) { phase in
			if ScanAccessSession.shouldRevokeAccess(phase: phase, ignoringSceneLock: ScanAuth.shouldIgnoreSceneLock) {
				revokeAccess()
			} else if phase == .active, sourceAccess.needsAuthorization { Task { await authorizeSources() } }
		}
		.onChange(of: isPresented) { presented in if !presented { leaveDetail() } }
		.alert(L10n.t("材料包已在别处更新", "Package updated elsewhere"), isPresented: $showDraftConflict) {
			Button(L10n.t("放弃本机未保存的名称", "Discard unsaved names"), role: .destructive) { drafts = ScanPackageDrafts() }
			Button(L10n.t("保留输入", "Keep my edits"), role: .cancel) {}
		} message: {
			Text(L10n.t("没有覆盖同步的内容。请核对材料包和清单条目名称后重试。", "Synced changes were preserved. Review the package and item names before trying again."))
		}
		.sheet(isPresented: $showSourcePicker, onDismiss: {
			activeItem = nil
			Task { await authorizeSources() }
		}) {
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
			if let identityScan, packageSnapshot != nil, hasCurrentAccess {
				ScanIdentityExportView(scan: identityScan, initialPurpose: purpose, packagePDFOnly: true, onConfirmedRequest: acceptIdentityRequest)
			}
		}
		.sheet(isPresented: $showExportResult, onDismiss: dismissResult) {
			if let batch = presentedBatch, let grant, scenePhase == .active, packageSnapshot != nil, hasCurrentAccess {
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
							onCancel: {
								if ScanPackageExportConsumer.cancel(batch.id, state: &exportState, service: exportService),
									presentedBatch?.id == batch.id { showExportResult = false }
							},
							onSaveIdentityCopy: nil,
							onAcceptOversize: nil
						).padding(20)
					}
					.background(ScanTheme.canvas.ignoresSafeArea())
					.navigationTitle(L10n.t("材料包交付", "Package delivery"))
					.navigationBarTitleDisplayMode(.inline)
					.toolbar {
						ToolbarItem(placement: .cancellationAction) {
							Button(L10n.t("关闭", "Close")) { showExportResult = false }
								.accessibilityIdentifier("packages.result.close")
						}
					}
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

	private func draftText(_ id: NSManagedObjectID, saved: String?) -> Binding<String> {
		Binding(get: { drafts[id, saved] }, set: { value in
			guard value != drafts[id, saved] else { return }
			drafts[id, saved] = value
			if exportRequestState.pendingFormat != nil { invalidatePackageWork(clearIdentity: true) }
		})
	}

	private var packageNameSection: some View {
		HStack(spacing: 8) {
			TextField(L10n.t("材料包名称", "Package name"), text: draftText(package.objectID, saved: package.name))
				.focused($focusedField, equals: .name)
				.textFieldStyle(.roundedBorder).onSubmit { commitDrafts(only: package.objectID) }.accessibilityIdentifier("packages.name.edit")
			Button(L10n.t("保存", "Save")) { commitDrafts(only: package.objectID) }
				.buttonStyle(SettingsPressStyle()).disabled(packageNameDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
				.accessibilityIdentifier("packages.name.save")
		}
		.padding(16).background(ScanTheme.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
	}

	private var saveTemplateSection: some View {
		VStack(alignment: .leading, spacing: 8) {
			TextField(L10n.t("保存当前清单为模板", "Save checklist as template"), text: $templateNameDraft)
				.focused($focusedField, equals: .template)
				.textFieldStyle(.roundedBorder).accessibilityIdentifier("packages.template.name")
			Button(L10n.t("保存模板", "Save template")) { saveTemplate() }
				.disabled(templateNameDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || package.itemsArray.isEmpty)
				.accessibilityIdentifier("packages.template.save")
		}
		.padding(16).background(ScanTheme.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
	}

	private func saveTemplate() {
		focusedField = nil
		do {
			try ScanPackageTemplateStore.save(drafts.template(name: templateNameDraft, for: package), to: ScannerSettingsDefaults.store)
			templateNameDraft = ""
			errorMessage = nil
		} catch ScanPackageError.stale {
			showDraftConflict = true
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
					.focused($focusedField, equals: .newItem)
				Button(L10n.t("添加", "Add"), action: addItem).disabled(newItemTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
					.accessibilityIdentifier("packages.item.add")
			}
			if sourceAccess.isAuthorizing { ProgressView(L10n.t("正在验证扫描件访问权限…", "Verifying scan access…")) }
		}
		.padding(16).frame(maxWidth: .infinity, alignment: .leading)
		.background(ScanTheme.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
	}

	private func itemRow(_ item: ScanPackageItem) -> some View {
		VStack(alignment: .leading, spacing: 9) {
			HStack(spacing: 8) {
				TextField(L10n.t("条目名称", "Item name"), text: draftText(item.objectID, saved: item.title))
					.focused($focusedField, equals: .item(item.objectID))
					.textFieldStyle(.roundedBorder).onSubmit { commitDrafts(only: item.objectID) }
					.accessibilityIdentifier("packages.item.\(item.order).title")
				Toggle(L10n.t("必需", "Required"), isOn: Binding(
					get: { item.required }, set: { commitDrafts(only: item.objectID, required: $0) }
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
				Button { focusedField = nil; activeItem = item; showSourcePicker = true } label: { Label(L10n.t("选择已有扫描件", "Choose existing scan"), systemImage: "doc.badge.plus") }
					.font(.system(size: 13, weight: .medium))
					.disabled(sourceAccess.isAuthorizing)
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
				.focused($focusedField, equals: .purpose)
			Button(purposeConfirmed ? L10n.t("已确认本次用途", "Purpose confirmed") : L10n.t("确认本次统一用途", "Confirm this shared purpose")) {
				focusedField = nil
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
				.buttonStyle(SettingsPressStyle()).disabled(isPreparing || sourceAccess.isAuthorizing || !purposeConfirmed)
				.accessibilityIdentifier("packages.output.pdf")
			Button { requestExport(.zip) } label: { Label(L10n.t("制作分文件 ZIP", "Create separate-file ZIP"), systemImage: "archivebox") }
				.buttonStyle(SettingsPressStyle()).disabled(isPreparing || sourceAccess.isAuthorizing || !purposeConfirmed)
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
		guard let scan = association.scan, !scan.isDeleted else { return L10n.t("来源扫描件已删除", "Source scan deleted") }
		if scan.deletedAt != nil { return L10n.t("来源位于最近删除", "Source is in Recently Deleted") }
		guard canReadSourceTitles else { return L10n.t("已关联扫描件（等待验证）", "Linked scan (access not verified)") }
		return scan.title ?? L10n.t("扫描件", "Scan")
	}

	private func addItem() {
		focusedField = nil
		do {
			try ScanPackages.addItem(title: newItemTitle, to: package, in: context)
			newItemTitle = ""; invalidatePackageWork(clearIdentity: true)
		} catch { errorMessage = L10n.t("请输入有效的条目名称。", "Enter a valid item name.") }
	}

	@discardableResult
	private func commitDrafts(only field: NSManagedObjectID? = nil, required: Bool? = nil) -> Bool {
		focusedField = nil
		invalidatePackageWork(clearIdentity: true)
		do {
			let oldUpdatedAt = package.updatedAt
			try drafts.commit(package, only: field, required: required, in: context)
			if package.updatedAt != oldUpdatedAt { locallyCommittedUpdate = package.updatedAt }
			errorMessage = nil
			return true
		} catch ScanPackageError.stale {
			showDraftConflict = true
		} catch ScanPackageError.invalidName {
			errorMessage = L10n.t("材料包和条目名称不能为空。", "Package and item names cannot be empty.")
		} catch {
			errorMessage = L10n.t("保存清单失败，请重试。", "Could not save the checklist. Try again.")
		}
		return false
	}

	private func delete(_ item: ScanPackageItem) {
		do { try ScanPackages.delete(item, in: context); drafts.discard(item.objectID); invalidatePackageWork(clearIdentity: true) }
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

	private func authorizeSources() async {
		guard isPresented, activeItem == nil, !showIdentityEditor, sourceAccess.begin(phase: scenePhase) else { return }
		defer {
			sourceAccess.finish()
			if sourceAccess.needsAuthorization { Task { await authorizeSources() } }
		}
		let scans = activeSources
		guard !scans.isEmpty else { grant = nil; return }
		if let grant, (try? access.validate(grant, scans: scans)) != nil { return }
		do {
			let authorized = try await access.authorize(scans: scans, reason: L10n.t("查看和制作材料包", "View and prepare a document package"))
			guard isPresented, !Task.isCancelled, !sourceAccess.needsAuthorization else { return }
			try access.validate(authorized, scans: activeSources)
			grant = authorized
		} catch {
			guard !Task.isCancelled, !sourceAccess.needsAuthorization else { return }
			grant = nil
			errorMessage = L10n.t("无法验证扫描件访问权限。", "Could not verify scan access.")
		}
	}

	private func requestExport(_ format: ScanPackageOutputFormat) {
		guard commitDrafts() else { return }
		preparedMessage = nil
		if !exportRequestState.stage(format, hasMissingItems: !missingItems.isEmpty) { missingConfirmation = true; return }
		startExport(format)
	}

	private func startExport(_ format: ScanPackageOutputFormat) {
		errorMessage = nil
		exportTask?.cancel()
		let operationID = exportTaskIdentity.begin()
		exportTask = Task {
			defer { if exportTaskIdentity.finish(operationID) { exportTask = nil } }
			guard !Task.isCancelled, exportTaskIdentity.currentID == operationID else { return }
			sourceAccess.invalidate()
			await authorizeSources()
			guard !Task.isCancelled, exportTaskIdentity.currentID == operationID else { return }
			guard !activeSources.isEmpty else { errorMessage = L10n.t("请先关联至少一份有效扫描件。", "Link at least one active scan first."); return }
			guard let grant else { return }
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
				errorMessage = (error as? ScanExportError)?.errorDescription ?? L10n.t("扫描件或清单已变化，请重新核对。", "A source or checklist changed. Review it again.")
			}
		}
	}

	private func acceptIdentityRequest(_ confirmed: ScanIdentityConfirmedRequest) {
		guard let packageSnapshot, let grant else { errorMessage = L10n.t("材料包已变化，请重新开始。", "The package changed. Start again."); return }
		do {
			try access.validate(grant, scans: activeSources)
			try ScanPackages.validate(packageSnapshot, package: package, in: context)
			try ScanPackages.validateIdentityRequest(confirmed, in: context)
			let watermark = confirmed.request.options.watermark ?? ""
			guard let scanID = confirmed.request.pages.first?.scanID, scanID == identityScan?.id, purposeConfirmed,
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
		guard isPresented, receivedIdentityRequest else {
			receivedIdentityRequest = false
			identityScan = nil
			identityRequests.removeAll()
			packageSnapshot = nil
			exportRequestState.cancelOrInvalidate()
			if isPresented, sourceAccess.needsAuthorization { Task { await authorizeSources() } }
			return
		}
		receivedIdentityRequest = false
		identityScan = nil
		guard let pendingFormat = exportRequestState.pendingFormat, let packageSnapshot, let grant else { return }
		do {
			try ScanPackages.validate(packageSnapshot, package: package, in: context)
			try access.validate(grant, scans: activeSources)
			if let next = activeSources.first(where: { $0.scanCategory == .identity && identityRequests[$0.id ?? UUID()] == nil }) {
				DispatchQueue.main.async {
					guard isPresented, self.packageSnapshot == packageSnapshot, exportRequestState.pendingFormat == pendingFormat else { return }
					identityScan = next
					showIdentityEditor = true
				}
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
				errorMessage = (error as? ScanExportError)?.errorDescription ?? L10n.t("材料包生成失败，请检查来源后重试。", "Could not prepare the package. Review its sources and try again.")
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
		if presentedBatch == nil { presentResult(batch) }
	}

	private func presentResult(_ batch: ScanExportBatch) {
		presentedBatch = batch
		showExportResult = true
	}

	private func beginConsumer(_ batch: ScanExportBatch) -> Bool {
		guard scenePhase == .active, let grant, exportState.beginConsumer(batch.id) else { return false }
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
		guard let released = exportState.finishConsumer(batch.id) else { return }
		exportService.releaseGroup(released.artifacts)
		guard presentedBatch?.id == batch.id else { return }
		if showExportResult, exportState.currentBatch == nil { preparedMessage = result }
		showExportResult = false
	}

	private func dismissResult() {
		if let id = presentedBatch?.id, let released = exportState.dismiss(id) { exportService.releaseGroup(released.artifacts) }
		presentedBatch = nil
		if let next = exportState.currentBatch { presentResult(next) }
		else if exportTaskIdentity.currentID == nil, !showIdentityEditor {
			packageSnapshot = nil
			identityRequests.removeAll()
			exportRequestState.cancelOrInvalidate()
		}
	}

	private func handleSourceContextChange(_ notification: Notification) {
		guard grant != nil, !sourceAccess.isAuthorizing else { return }
		let keys = [NSInsertedObjectsKey, NSUpdatedObjectsKey, NSDeletedObjectsKey, NSRefreshedObjectsKey, NSInvalidatedObjectsKey]
		let relevant = keys.contains { key in
			guard let objects = notification.userInfo?[key] as? Set<NSManagedObject> else { return false }
			return objects.contains { $0 is Scan || $0 is ScanCapture || $0 is ScanPackageSource || $0 is ScanPackageItem || $0 is ScanPackage }
		}
		guard relevant || notification.userInfo?[NSInvalidatedAllObjectsKey] != nil, !hasCurrentAccess else { return }
		if packageSnapshot != nil {
			errorMessage = L10n.t("材料来源已变化，请重新生成。", "Package sources changed. Prepare the files again.")
		}
		revokeAccess()
	}

	private func revokeAccess() {
		grant = nil
		sourceAccess.invalidate()
		invalidatePackageWork(clearIdentity: true)
		if scenePhase == .active { Task { await authorizeSources() } }
	}

	private func leaveDetail() {
		grant = nil
		sourceAccess.invalidate()
		invalidatePackageWork(clearIdentity: true)
	}

	private func invalidatePackageWork(clearIdentity: Bool) {
		exportTask?.cancel(); exportTask = nil; _ = exportTaskIdentity.cancel()
		if let released = exportState.invalidate() { exportService.releaseGroup(released.artifacts) }
		packageSnapshot = nil; exportRequestState.cancelOrInvalidate()
		if clearIdentity { identityRequests.removeAll() }
		receivedIdentityRequest = false
		showIdentityEditor = false
		showExportResult = false
		missingConfirmation = false
	}
}

@MainActor
private struct ScanPackageSourcePicker: View {
	@Environment(\.dismiss) private var dismiss
	@Environment(\.managedObjectContext) private var context
	@Environment(\.scenePhase) private var scenePhase
	@ObservedObject private var access = ScanAccessSession.shared
	@ObservedObject var item: ScanPackageItem
	@FetchRequest(librarySort: [NSSortDescriptor(keyPath: \Scan.timestamp, ascending: false)], predicate: NSPredicate(format: "deletedAt == nil")) private var scans: FetchedResults<Scan>
	@State private var grant: ScanAccessGrant?
	@State private var errorMessage: String?
	@State private var sourceAccess = ScanPackageSourceAccess()
	let onSelect: (Scan) -> Void

	var body: some View {
		NavigationView {
			List {
				if mayDisplayTitles, let grant {
					ForEach(scans, id: \.objectID) { scan in
						Button {
							guard scenePhase == .active, (try? access.validate(grant, scans: [scan])) != nil else { errorMessage = L10n.t("访问权限已失效。", "Scan access expired."); return }
							onSelect(scan)
							dismiss()
						} label: {
							HStack { Text(scan.title ?? L10n.t("扫描件", "Scan")); Spacer(); Text(scan.scanCategory.title).foregroundColor(ScanTheme.muted) }
						}.accessibilityIdentifier("packages.source.select.\(scan.id?.uuidString.lowercased() ?? "missing")")
					}
				} else {
					if scans.isEmpty { Text(L10n.t("当前没有可选的扫描件。", "There are no scans to choose.")) }
					else if sourceAccess.isAuthorizing { ProgressView(L10n.t("正在验证扫描件访问权限…", "Verifying scan access…")) }
					else {
						Text(errorMessage ?? L10n.t("重新验证后显示扫描件。", "Scans are hidden until access is verified again."))
						Button(L10n.t("重新验证", "Verify again"), action: requestAuthorizationRefresh)
					}
				}
			}
			.navigationTitle(L10n.t("选择扫描件", "Choose a scan"))
			.navigationBarTitleDisplayMode(.inline)
			.toolbar { ToolbarItem(placement: .cancellationAction) { Button(L10n.t("取消", "Cancel"), action: dismiss.callAsFunction) } }
		}
		.task { await authorize() }
		.onChange(of: access.generation) { _ in requestAuthorizationRefresh() }
		.onChange(of: scenePhase) { phase in
			if ScanAccessSession.shouldRevokeAccess(phase: phase, ignoringSceneLock: ScanAuth.shouldIgnoreSceneLock) {
				requestAuthorizationRefresh()
			} else if phase == .active, sourceAccess.needsAuthorization { Task { await authorize() } }
		}
		.onChange(of: Set(scans.map(\.objectID))) { _ in requestAuthorizationRefresh() }
	}

	private var mayDisplayTitles: Bool {
		ScanPackageSourceAccess.mayDisplayTitles(scans: Array(scans), grant: grant, access: access, foreground: scenePhase == .active)
	}

	private func authorize() async {
		guard sourceAccess.begin(phase: scenePhase) else { return }
		defer {
			sourceAccess.finish()
			if sourceAccess.needsAuthorization { Task { await authorize() } }
		}
		guard !scans.isEmpty else { grant = nil; return }
		let authorizedScans = Array(scans)
		do {
			let newGrant = try await access.authorize(scans: authorizedScans, reason: L10n.t("选择已有材料", "Choose existing material"))
			guard !Task.isCancelled, !sourceAccess.needsAuthorization else { return }
			guard Set(authorizedScans.map(\.objectID)) == Set(scans.map(\.objectID)) else {
				grant = nil
				sourceAccess.invalidate()
				return
			}
			try access.validate(newGrant, scans: authorizedScans)
			grant = newGrant
			errorMessage = nil
		} catch {
			guard !Task.isCancelled, !sourceAccess.needsAuthorization else { return }
			grant = nil
			errorMessage = L10n.t("无法验证扫描件访问权限；扫描件名称已隐藏。", "Could not verify scan access; scan titles are hidden.")
		}
	}

	private func requestAuthorizationRefresh() {
		grant = nil
		sourceAccess.invalidate()
		if scenePhase == .active { Task { await authorize() } }
	}
}
