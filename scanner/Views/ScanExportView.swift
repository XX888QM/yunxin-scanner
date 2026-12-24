import CoreData
import PDFKit
import QuickLook
import SwiftUI
import UIKit

struct ScanExportWorkflowState {
	private(set) var currentArtifact: ScanExportArtifact?
	private(set) var activeArtifact: ScanExportArtifact?
	private(set) var customTargetText = ""
	private(set) var customTargetDraftIsDirty = false

	init(customTargetText: String = "") { self.customTargetText = customTargetText }

	var isConsuming: Bool { activeArtifact != nil }

	mutating func publish(_ artifact: ScanExportArtifact) -> ScanExportArtifact? {
		let replaced = currentArtifact
		currentArtifact = artifact
		return replaced?.id == activeArtifact?.id ? nil : replaced
	}

	mutating func invalidateCurrent() -> ScanExportArtifact? {
		let invalidated = currentArtifact
		currentArtifact = nil
		return invalidated?.id == activeArtifact?.id ? nil : invalidated
	}

	mutating func beginConsumer(_ artifact: ScanExportArtifact) -> Bool {
		guard activeArtifact == nil, currentArtifact?.id == artifact.id else { return false }
		activeArtifact = artifact
		return true
	}

	mutating func finishConsumer(_ id: UUID) -> ScanExportArtifact? {
		guard let consumed = activeArtifact, consumed.id == id else { return nil }
		activeArtifact = nil
		if currentArtifact?.id == id { currentArtifact = nil }
		return consumed
	}

	mutating func cancelConsumer(_ id: UUID) -> Bool {
		guard activeArtifact?.id == id else { return false }
		activeArtifact = nil
		return true
	}

	mutating func editCustomTarget(_ text: String) -> ScanExportArtifact? {
		customTargetText = text
		customTargetDraftIsDirty = true
		return invalidateCurrent()
	}

	func pendingCustomTargetBytes() throws -> Int64 {
		guard let megabytes = Double(customTargetText), let bytes = try ScanExportRequest.byteTarget(megabytes: megabytes) else {
			throw ScanExportError.invalidRequest
		}
		return bytes
	}

	mutating func applyCustomTarget() throws -> Int64 {
		let targetBytes = try pendingCustomTargetBytes()
		customTargetDraftIsDirty = false
		return targetBytes
	}

	mutating func restoreCustomTarget(_ text: String) {
		customTargetText = text
		customTargetDraftIsDirty = false
	}

	func hasAppliedCustomTarget(_ bytes: Int64?) -> Bool {
		!customTargetDraftIsDirty && (bytes ?? 0) > 0
	}
}

@MainActor
struct ScanExportSheet: View {
	@Environment(\.dismiss) private var dismiss
	@Environment(\.managedObjectContext) private var context
	@Environment(\.scenePhase) private var scenePhase
	@ObservedObject private var accessSession = ScanAccessSession.shared
	@ObservedObject private var settings = SettingsStore.shared
	let request: ScanExportRequest
	let quickShare: Bool
	@State private var service = ScanExportService()
	@State private var scan: Scan?
	@State private var grant: ScanAccessGrant?
	@State private var workflowState = ScanExportWorkflowState()
	@State private var kind: ScanExportKind
	@State private var quality: ScanExportQuality
	@State private var filter: ScanExportFilter
	@State private var paper: ScanExportPaper
	@State private var targetBytes: Int64?
	@State private var targetChoice: String
	@State private var status: String?
	@State private var operationMessage: String?
	@State private var isPreparing = false
	@State private var preparationProgress: (done: Int, total: Int)?
	@State private var cancelledPreparationTaskKey: String?
	@State private var isVisible = false
	@State private var oversizeConfirmed = false
	@State private var privacyConfirmedArtifactID: UUID?
	@State private var identityPresetSelected = false
	@State private var manualReviewConfirmed = false
	@State private var manualReviewRequired = false
	@State private var authorizedSourceCategory: ScanCategory?
	@State private var sourceAccessNeedsReauthorization = false
	@State private var knownSourceObjectIDs: Set<NSManagedObjectID> = []
	@State private var presetName = ""
	@FocusState private var isPresetNameFocused: Bool
	@State private var restartToken = UUID()
	@State private var consumerRefreshTaskKey: String?
	@State private var identitySeed: ScanExportRequest?
	@State private var showIdentityEditor = false
	@State private var identityPreviewURLs: [URL] = []
	@State private var identityPreviewReady = false
	@State private var identityCopySaved = false
	@State private var prepareGeneration = UUID()
	let onIdentityEdit: ((ScanExportRequest) -> Void)?
	private let resumedTask: ScanTaskCheckpoint?
	@State private var exportTaskStore = ScanTaskStore()
	@State private var exportTaskID: UUID?

	private static let builtInPresets: [(String, ScanExportPreset, Bool)] = [
		("wechat", ScanExportPreset(name: "wechat", kind: .jpeg, quality: .standard, filter: .color, paper: .original, targetBytes: nil), false),
		("a4-print", ScanExportPreset(name: "a4-print", kind: .pdf, quality: .standard, filter: .color, paper: .a4, targetBytes: nil), false),
		("id-copy", ScanExportPreset(name: "id-copy", kind: .pdf, quality: .sharp, filter: .color, paper: .a4, targetBytes: nil), true)
	]

	init(request: ScanExportRequest, resumedTask: ScanTaskCheckpoint? = nil, quickShare: Bool = false, onIdentityEdit: ((ScanExportRequest) -> Void)? = nil) {
		self.request = request
		self.quickShare = quickShare
		self.onIdentityEdit = onIdentityEdit
		self.resumedTask = resumedTask
		_exportTaskID = State(initialValue: resumedTask?.id)
		let preset = resumedTask?.preset
		_kind = State(initialValue: preset?.kind ?? request.kind)
		_quality = State(initialValue: preset?.quality ?? request.options.quality)
		_filter = State(initialValue: preset?.filter ?? request.options.filter)
		_paper = State(initialValue: preset?.paper ?? request.options.paper)
		_targetBytes = State(initialValue: preset?.targetBytes ?? request.targetBytes)
		let choice = Self.targetChoice(for: preset?.targetBytes ?? request.targetBytes)
		_targetChoice = State(initialValue: choice)
		_workflowState = State(initialValue: ScanExportWorkflowState(customTargetText: choice == "custom" ? Self.megabyteText(for: request.targetBytes) : ""))
	}

	private var artifact: ScanExportArtifact? { workflowState.currentArtifact }

	private var configurationKey: String {
		[request.pages.map(\.pageID.uuidString).joined(separator: ","), kind.rawValue, quality.rawValue, filter.rawValue, paper.rawValue, targetChoice, targetBytes.map(String.init) ?? "none", workflowState.customTargetText, String(workflowState.customTargetDraftIsDirty)].joined(separator: "|")
	}

	private var taskKey: String { preparationKey(for: restartToken) }

	private func preparationKey(for token: UUID) -> String {
		"\(configurationKey)|\(token.uuidString)"
	}

	private var savedPresets: [ScanExportPreset] {
		guard let data = settings.scanExportPresetsJSON.data(using: .utf8),
			let values = try? JSONDecoder().decode([ScanExportPreset].self, from: data) else { return [] }
		return values
	}

	private var requiresPrivacyConfirmation: Bool {
		request.identityLayout != nil || scan?.scanCategory == .identity || identityPresetSelected
	}

	private var canConsume: Bool {
		guard artifact != nil, !workflowState.isConsuming, !isPreparing,
			artifact?.targetMet == true || oversizeConfirmed,
			!requiresPrivacyConfirmation || privacyConfirmedArtifactID == artifact?.id,
			!sourceAccessNeedsReauthorization, scenePhase == .active,
			request.identityLayout == nil || identityPreviewReady,
			!manualReviewRequired || manualReviewConfirmed else { return false }
		return true
	}

	private var canConfirmPrivacy: Bool {
		guard artifact != nil, !workflowState.isConsuming, !isPreparing,
		      !sourceAccessNeedsReauthorization, scenePhase == .active else { return false }
		return validateSourceForDisplay()
	}

	private var customTargetBinding: Binding<String> {
		Binding(
			get: { workflowState.customTargetText },
			set: { value in
				guard value != workflowState.customTargetText else { return }
				if let old = workflowState.editCustomTarget(value) { service.release(old) }
				targetChoice = "custom"
				targetBytes = nil
				resetActionConfirmations()
				status = nil
				operationMessage = nil
				restartToken = UUID()
			}
		)
	}

	var body: some View {
		let preparationKey = taskKey
		NavigationView {
			ScrollView(.vertical, showsIndicators: true) { exportContent.padding(20) }
			.background(ScanTheme.canvas.ignoresSafeArea())
			.navigationTitle(quickShare ? L10n.t("正在准备 PDF", "Preparing PDF") : L10n.t("预览与导出", "Preview and export"))
			.navigationBarTitleDisplayMode(.inline)
			.toolbar {
				ToolbarItem(placement: .cancellationAction) {
					Button(L10n.t("关闭", "Close")) { dismiss() }
						.accessibilityIdentifier("export.close")
				}
			}
		}
		.onAppear {
			isVisible = true
			if !quickShare, request.identityLayout == nil, resumedTask == nil { loadSettings() }
		}
		.task(id: preparationKey) {
			guard !Task.isCancelled, taskKey == preparationKey, preparationKey != cancelledPreparationTaskKey else { return }
			cancelledPreparationTaskKey = nil
			await prepareCurrentRequest(key: preparationKey)
		}
		.onChange(of: configurationKey) { _ in
			invalidateArtifact()
			manualReviewRequired = false
			status = nil
			operationMessage = nil
			oversizeConfirmed = false
			privacyConfirmedArtifactID = nil
			manualReviewConfirmed = false
		}
		.onChange(of: accessSession.generation) { _ in
			grant = nil
			sourceAccessNeedsReauthorization = true
			invalidateArtifact()
			identityPreviewReady = false
			if request.identityLayout != nil { onIdentityEdit?(request) }
			restartToken = UUID()
		}
		.onChange(of: scenePhase) { phase in
			if ScanAccessSession.shouldRevokeAccess(phase: phase, ignoringSceneLock: ScanAuth.shouldIgnoreSceneLock) {
				sourceAccessNeedsReauthorization = true
				grant = nil
				invalidateArtifact()
			} else if phase == .active, grant == nil, !isPreparing { restartToken = UUID() }
		}
		.onReceive(NotificationCenter.default.publisher(for: Notification.Name.NSManagedObjectContextObjectsDidChange, object: context)) { notification in
			handleSourceContextChange(notification)
		}
		.onDisappear {
			isVisible = false
			if let exportTaskID { try? exportTaskStore.update(exportTaskID) { $0.state = .paused } }
			invalidateArtifact()
		}
		.sheet(isPresented: $showIdentityEditor, onDismiss: { identitySeed = nil }) {
			if let identitySeed, let scan {
				ScanIdentityExportView(scan: scan, seed: identitySeed, layout: .pages)
			}
		}
	}

	private var exportContent: some View {
		VStack(alignment: .leading, spacing: 18) {
			if quickShare {
				quickShareSection
			} else if request.identityLayout == nil { presetSection; parameterSection }
			else { identityParameters }
			if !quickShare {
				privacySection
				exportResult
			} else {
				previewSection
			}
			if let operationMessage {
				Text(operationMessage).font(.system(size: 14, weight: .semibold)).foregroundColor(ScanTheme.ink).fixedSize(horizontal: false, vertical: true)
			}
			if let status {
				Text(status).font(.system(size: 14, weight: .semibold)).foregroundColor(ScanTheme.ink).fixedSize(horizontal: false, vertical: true)
					.accessibilityIdentifier("export.status")
					.padding(14).frame(maxWidth: .infinity, alignment: .leading)
					.background(ScanTheme.well, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
			}
		}
	}

	private var quickShareSection: some View {
		section(L10n.t("快速分享 PDF", "Quick share PDF")) {
			Text(L10n.t("正在按标准 PDF 设置生成文件，完成后会打开系统分享。", "Preparing a standard PDF, then opening the system share sheet."))
				.font(.system(size: 14)).foregroundColor(ScanTheme.muted)
		}
	}

	@ViewBuilder
	private var exportResult: some View {
		if let artifact, let grant, validateSourceForDisplay() {
			ScanExportResultView(
				artifacts: [artifact], service: service, grant: grant, context: context,
					manifest: [], summary: nil, targetMet: artifact.targetMet,
				isEnabled: canConsume, identityPreviewURLs: identityPreviewReady ? identityPreviewURLs : [],
				privacyConfirmationArtifactID: requiresPrivacyConfirmation ? artifact.id : nil,
				isPrivacyConfirmed: privacyConfirmedArtifactID == artifact.id,
				canConfirmPrivacy: canConfirmPrivacy,
				privacyPreviewArtifacts: requiresPrivacyConfirmation ? [artifact] : [],
				privacyReviewArtifacts: [],
				onConfirmPrivacy: {
					guard validate(artifact) else { return false }
					privacyConfirmedArtifactID = artifact.id
					return true
				},
				onBegin: { beginConsumer(artifact) },
				onFinish: { message in finishConsumer(artifact.id, service: service, message: message) },
				onCancel: { cancelFolderSave() },
				onSaveIdentityCopy: request.identityLayout != nil && !identityCopySaved ? { saveIdentityCopy() } : nil,
				onAcceptOversize: { oversizeConfirmed = true }
			)
		} else {
			previewSection
		}
	}

	private var presetSection: some View {
		section(L10n.t("常用方案", "Presets")) {
			ScrollView(.horizontal, showsIndicators: false) {
				HStack(spacing: 8) {
				ForEach(Self.builtInPresets.indices, id: \.self) { index in
						let entry = Self.builtInPresets[index]
						chip(builtInTitle(entry.0), active: false) { apply(entry.1, identity: entry.2) }
					}
					ForEach(savedPresets) { preset in
						chip(preset.name, active: false) { apply(preset, identity: false, editingName: preset.name) }
							.accessibilityIdentifier("export.preset.use.\(preset.name)")
					}
				}
			}
			HStack(spacing: 8) {
				TextField(L10n.t("自定义方案名称", "Custom preset name"), text: $presetName)
					.textFieldStyle(.roundedBorder)
					.focused($isPresetNameFocused)
						.submitLabel(.done)
						.onSubmit { savePreset() }
						.accessibilityIdentifier("export.preset.name")
				Button(L10n.t("保存方案", "Save preset"), action: savePreset)
					.disabled(presetName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || workflowState.customTargetDraftIsDirty || (targetChoice == "custom" && (targetBytes ?? 0) <= 0))
					.accessibilityIdentifier("export.preset.save")
			}
			ForEach(savedPresets) { preset in
				HStack {
					Text(preset.name).foregroundColor(ScanTheme.ink)
					Spacer()
					Button(L10n.t("删除", "Delete"), role: .destructive) { deletePreset(preset) }
						.accessibilityLabel(L10n.t("删除方案 \(preset.name)", "Delete preset \(preset.name)"))
						.accessibilityIdentifier("export.preset.delete.\(preset.name)")
				}
				.font(.system(size: 14))
			}
		}
	}

	private var parameterSection: some View {
		return section(L10n.t("导出参数", "Export settings")) {
			picker(title: L10n.t("格式", "Format"), values: [(.pdf, "PDF"), (.jpeg, L10n.t("图片", "Images")), (.text, L10n.t("文本", "Text"))], selection: $kind)
			if kind != .text {
				picker(title: L10n.t("清晰度", "Quality"), values: ScanExportQuality.allCases.map { ($0, $0.title) }, selection: $quality)
				picker(title: L10n.t("颜色", "Color"), values: ScanExportFilter.allCases.map { ($0, $0.title) }, selection: $filter)
			}
			if kind == .pdf {
				picker(title: L10n.t("纸张", "Paper"), values: ScanExportPaper.allCases.map { ($0, $0.title) }, selection: $paper)
			}
			sizeTargetControls
		}
	}

	private var identityParameters: some View {
		section(L10n.t("本次用途副本参数", "This identity copy")) {
			Text("\(kind.rawValue.uppercased()) · \(quality.title) · \(filter.title) · \(paper.title)")
				.font(.system(size: 14, weight: .semibold)).foregroundColor(ScanTheme.ink)
			Text(L10n.t("本次水印：\(request.options.watermark ?? "")", "Watermark: \(request.options.watermark ?? "")"))
				.font(.system(size: 14)).foregroundColor(ScanTheme.muted)
			Button(L10n.t("返回修改并重新核对", "Return to edit and review"), action: returnToIdentityEdit)
				.buttonStyle(SettingsPressStyle()).accessibilityIdentifier("identity.returnToEdit")
		}
	}

	private var sizeTargetControls: some View {
		VStack(alignment: .leading, spacing: 8) {
			Text(L10n.t("文件大小目标", "Size target"))
				.font(.system(size: 13, weight: .medium)).foregroundColor(ScanTheme.muted)
			ScrollView(.horizontal, showsIndicators: false) {
				HStack(spacing: 8) {
					ForEach([("none", L10n.t("不限", "No limit")), ("2", "2 MB"), ("5", "5 MB"), ("10", "10 MB"), ("custom", L10n.t("自定义", "Custom"))], id: \.0) { choice, title in
						chip(title, active: targetChoice == choice) { selectTarget(choice) }
							.accessibilityIdentifier("export.target.\(choice)")
					}
				}
			}
			HStack(spacing: 8) {
				TextField(L10n.t("输入 MB", "Enter MB"), text: customTargetBinding)
					.textFieldStyle(.roundedBorder)
					.keyboardType(.decimalPad)
					.accessibilityIdentifier("export.target.customMB")
				Button(L10n.t("应用目标", "Apply target"), action: applyCustomTarget)
					.disabled(targetChoice != "custom" || !workflowState.customTargetDraftIsDirty)
					.accessibilityIdentifier("export.target.apply")
			}
			Text(L10n.t("1 MB = 1,000,000 字节", "1 MB = 1,000,000 bytes"))
				.font(.system(size: 12)).foregroundColor(ScanTheme.muted)
		}
	}

	@ViewBuilder
	private var privacySection: some View {
		if manualReviewRequired {
			section(L10n.t("需要逐页核对", "Page review required")) {
				Text(L10n.t("部分页面没有与当前图像匹配的文字识别结果。请逐页核对下方原图，再确认本次继续。", "Some pages have no OCR result matching the current image. Review each original page below before continuing."))
					.font(.system(size: 14)).foregroundColor(ScanTheme.muted)
				if let scan {
					ForEach(request.pages, id: \.pageID) { reference in
						if let page = scan.capturesArray.first(where: { $0.id == reference.pageID }), let image = page.image {
							VStack(alignment: .leading, spacing: 6) {
								Text(L10n.t("第 \(page.pageNumber) 页", "Page \(page.pageNumber)"))
								Image(uiImage: image).resizable().scaledToFit().frame(maxHeight: 240)
							}
						}
					}
				}
				Button(manualReviewConfirmed ? L10n.t("已核对当前页面", "Pages reviewed") : L10n.t("我已逐页核对", "I reviewed every page")) {
					manualReviewConfirmed = true
					restartToken = UUID()
				}
				.buttonStyle(SettingsPressStyle())
			}
		}
	}

	private var previewSection: some View {
		section(L10n.t("实际文件预览", "File preview")) {
			if isPreparing {
				if let preparationProgress, preparationProgress.total > 0 {
					ProgressView(value: Double(preparationProgress.done), total: Double(preparationProgress.total))
					Text(L10n.t("已处理 \(preparationProgress.done)/\(preparationProgress.total) 页", "Processed \(preparationProgress.done)/\(preparationProgress.total) pages"))
						.font(.system(size: 13)).foregroundColor(ScanTheme.muted).accessibilityIdentifier("export.progress.count")
				} else { ProgressView(L10n.t("正在准备导出…", "Preparing export…")) }
				Button(L10n.t("取消生成", "Cancel preparation"), role: .cancel, action: cancelPreparation)
					.accessibilityIdentifier("export.progress.cancel")
			} else if let status {
				Text(status).font(.system(size: 14)).foregroundColor(ScanTheme.muted).accessibilityIdentifier("export.status")
			} else {
				Text(L10n.t("尚无可预览的文件。", "No preview file is available yet."))
					.font(.system(size: 14)).foregroundColor(ScanTheme.muted)
			}
		}
	}

	private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
		VStack(alignment: .leading, spacing: 10) {
			Text(title).font(.system(size: 13, weight: .semibold)).foregroundColor(ScanTheme.muted)
			content()
		}
		.padding(16)
		.frame(maxWidth: .infinity, alignment: .leading)
		.background(ScanTheme.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
		.overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(ScanTheme.line, lineWidth: 1))
	}

	private func picker<Value: Hashable & RawRepresentable>(title: String, values: [(Value, String)], selection: Binding<Value>) -> some View where Value.RawValue == String {
		VStack(alignment: .leading, spacing: 7) {
			Text(title).font(.system(size: 13, weight: .medium)).foregroundColor(ScanTheme.muted)
			ScrollView(.horizontal, showsIndicators: false) {
				HStack(spacing: 8) {
				ForEach(values.indices, id: \.self) { index in
					let value = values[index]
					chip(value.1, active: selection.wrappedValue == value.0) { selection.wrappedValue = value.0 }
						.accessibilityIdentifier("export.option.\(value.0.rawValue)")
					}
				}
			}
		}
	}

	private func chip(_ title: String, active: Bool, action: @escaping () -> Void) -> some View {
		Button(action: action) {
			Text(title).font(.system(size: 14, weight: .semibold))
				.foregroundColor(active ? ScanTheme.onCta : ScanTheme.ink)
				.padding(.horizontal, 12).frame(minHeight: 36)
				.background(active ? ScanTheme.cta : ScanTheme.well, in: Capsule())
				.contentShape(Capsule()).frame(minHeight: 44)
		}
		.buttonStyle(SettingsPressStyle())
		.accessibilityAddTraits(active ? [.isSelected] : [])
	}

	private func loadSettings() {
		quality = ScanExportQuality(rawValue: settings.lastExportQuality) ?? request.options.quality
		filter = ScanExportFilter(rawValue: settings.lastExportFilter) ?? request.options.filter
		paper = ScanExportPaper(rawValue: settings.lastExportPaper) ?? request.options.paper
		kind = settings.lastExportKind == "jpg" ? .jpeg : (ScanExportKind(rawValue: settings.lastExportKind) ?? request.kind)
		targetBytes = settings.lastExportTargetBytes > 0 ? Int64(settings.lastExportTargetBytes) : request.targetBytes
		targetChoice = Self.targetChoice(for: targetBytes)
		workflowState.restoreCustomTarget(targetChoice == "custom" ? Self.megabyteText(for: targetBytes) : "")
	}

	static func targetChoice(for bytes: Int64?) -> String {
		guard let bytes else { return "none" }
		switch bytes {
		case 2_000_000: return "2"
		case 5_000_000: return "5"
		case 10_000_000: return "10"
		default: return "custom"
		}
	}

	static func megabyteText(for bytes: Int64?) -> String {
		guard let bytes else { return "" }
		return String(Double(bytes) / 1_000_000)
	}

	private func selectTarget(_ choice: String) {
		invalidateArtifact()
		targetChoice = choice
		status = nil
		operationMessage = nil
		if choice == "custom" {
			if let old = workflowState.editCustomTarget(workflowState.customTargetText) { service.release(old) }
			targetBytes = nil
		} else {
			workflowState.restoreCustomTarget("")
			switch choice {
			case "2": targetBytes = 2_000_000
			case "5": targetBytes = 5_000_000
			case "10": targetBytes = 10_000_000
			default: targetBytes = nil
			}
		}
		restartToken = UUID()
	}

	private func applyCustomTarget() {
		guard targetChoice == "custom" else { return }
		do {
			targetBytes = try workflowState.applyCustomTarget()
			status = nil
			restartToken = UUID()
		} catch {
			targetBytes = nil
			status = L10n.t("请输入有限且大于 0 的 MB 数值。", "Enter a finite MB value greater than 0.")
		}
	}

	private func resetActionConfirmations() {
		oversizeConfirmed = false
		privacyConfirmedArtifactID = nil
		manualReviewConfirmed = false
	}

	private func prepareCurrentRequest(key generationTaskKey: String) async {
		guard isVisible else { return }
		let isConsumerRefresh = generationTaskKey == consumerRefreshTaskKey
		consumerRefreshTaskKey = nil
		let generation = UUID()
		prepareGeneration = generation
		isPreparing = true
		preparationProgress = nil
		if request.identityLayout != nil { identityPreviewReady = false; identityPreviewURLs = [] }
		status = nil
		manualReviewRequired = false
		defer { if prepareGeneration == generation { isPreparing = false } }
		if targetChoice == "custom" {
			if workflowState.customTargetDraftIsDirty {
				let isPositiveMB = (try? workflowState.pendingCustomTargetBytes()) != nil
				status = isPositiveMB
					? L10n.t("自定义大小已编辑，请点击「应用目标」后生成新预览。", "Custom size is edited. Apply it before preparing a new preview.")
				: L10n.t("请输入有限且大于 0 的 MB 数值。", "Enter a finite MB value greater than 0.")
					return
			}
			guard (targetBytes ?? 0) > 0 else {
				status = L10n.t("请输入并应用一个大于 0 的 MB 目标。", "Enter and apply a custom MB target greater than 0.")
				return
			}
		}
		do {
			let source = try sourceScan()
			scan = source
			if quickShare && (source.scanCategory == .identity || source.locked) {
				status = L10n.t("受保护或证件扫描件请使用完整导出并核对预览。", "Use the full export flow to review protected or identity scans.")
				return
			}
			let accessGrant: ScanAccessGrant
			if let grant {
				try accessSession.validate(grant, scans: [source])
				accessGrant = grant
			} else {
				accessGrant = try await accessSession.authorize(scans: [source], reason: L10n.t("导出这份扫描件", "Export this scan"))
				guard !Task.isCancelled, isVisible, prepareGeneration == generation, taskKey == generationTaskKey else { return }
				try accessSession.validate(accessGrant, scans: [source])
				grant = accessGrant
			}
			if authorizedSourceCategory == nil { authorizedSourceCategory = source.scanCategory }
			guard !ScanAccessSession.shouldRevokeAccess(phase: scenePhase, ignoringSceneLock: ScanAuth.shouldIgnoreSceneLock), source.scanCategory == authorizedSourceCategory,
			      source.deletedAt == nil, !source.isDeleted else { throw ScanExportError.unavailablePage }
			authorizedSourceCategory = source.scanCategory
			sourceAccessNeedsReauthorization = false
			knownSourceObjectIDs = Set([source.objectID] + source.capturesArray.flatMap { [$0.objectID] + $0.recognizedItemsArray.map(\.objectID) })
			if kind == .text, source.totalRecognizedItems == 0 {
				status = L10n.t("还没有识别文字。先回到详情点「开始识别」。", "No recognized text yet. Return to the scan and choose Recognize first.")
				return
			}
			let next: ScanExportRequest
			if request.identityLayout != nil {
				next = request
			} else {
				let preset = ScanExportPreset(name: "", kind: kind, quality: quality, filter: filter, paper: paper, targetBytes: targetBytes)
				var ordinary = preset.makeRequest(pages: request.pages, displayName: request.displayName)
				ordinary.options.searchable = request.options.searchable
				ordinary.options.watermark = requiresPrivacyConfirmation ? source.resolvedWatermark : nil
				ordinary.options.redactDigits = source.scanCategory == .identity || identityPresetSelected
				ordinary.redactions = request.redactions
				if manualReviewConfirmed {
					ordinary.manualReviewRevisions = Dictionary(uniqueKeysWithValues: request.pages.compactMap { reference in
						guard let page = source.capturesArray.first(where: { $0.id == reference.pageID }) else { return nil }
						return (reference.pageID, Int64(page.contentRevision))
					})
				}
				next = ordinary
			}
			if !quickShare, request.identityLayout == nil, !isConsumerRefresh {
				let liveRevisions = Dictionary(uniqueKeysWithValues: source.capturesArray.compactMap { page in page.id.map { ($0, page.contentRevision) } })
				var checkpoint: ScanTaskCheckpoint
				if let exportTaskID {
					do {
						checkpoint = try exportTaskStore.checkpoint(id: exportTaskID)
						try exportTaskStore.validateExportResume(checkpoint, liveContentRevisions: liveRevisions)
					} catch {
						status = L10n.t("扫描页已变化或不存在，已暂停恢复。请重新开始一次导出。", "An export page changed or is missing. Resume is paused; start a new export.")
						return
					}
				} else {
					checkpoint = ScanTaskCheckpoint(kind: .export, destinationScanID: source.id)
					checkpoint.orderedPageReferences = request.pages
					checkpoint.expectedContentRevisions = Dictionary(uniqueKeysWithValues: request.pages.compactMap { reference in
						guard let revision = liveRevisions[reference.pageID] else { return nil }
						return (reference.pageID, revision)
					})
				}
				checkpoint.preset = ScanExportPreset(name: "resume", kind: kind, quality: quality, filter: filter, paper: paper, targetBytes: targetBytes)
				checkpoint.state = .running
				do {
					try exportTaskStore.save(checkpoint)
					exportTaskID = checkpoint.id
				} catch {
					status = L10n.t("导出任务参数没能保存，请确认本机资料库可用后重试。", "Export parameters could not be saved. Check local storage and retry.")
					return
				}
			}
			let prepared = try await service.prepare(next, grant: accessGrant, context: context) { done, total in
				guard prepareGeneration == generation else { return }
				preparationProgress = (done, total)
			}
			guard !Task.isCancelled, isVisible, prepareGeneration == generation, taskKey == generationTaskKey else { service.release(prepared); return }
			if request.identityLayout != nil {
				do {
					identityPreviewURLs = try service.identityPreviewURLs(for: prepared, grant: accessGrant, context: context)
					identityPreviewReady = identityPreviewURLs.count == prepared.pageCount && identityPreviewURLs.allSatisfy { UIImage(contentsOfFile: $0.path)?.cgImage != nil }
					guard identityPreviewReady else { service.release(prepared); throw ScanExportError.corruptPage }
				}
				catch { service.release(prepared); throw error }
			}
			finishPreparationCheckpoint()
			if let replaced = workflowState.publish(prepared) { service.release(replaced) }
			if !quickShare {
				settings.lastExportKind = kind.rawValue
				settings.lastExportQuality = quality.rawValue
				settings.lastExportFilter = filter.rawValue
				settings.lastExportPaper = paper.rawValue
				settings.lastExportTargetBytes = Int(targetBytes ?? 0)
			}
			if quickShare { presentQuickShare(prepared) }
		} catch let error as ScanExportError {
			guard prepareGeneration == generation, isVisible, taskKey == generationTaskKey else { return }
			if let exportTaskID {
				try? exportTaskStore.update(exportTaskID) { $0.state = error.isCancellation ? .paused : .failed }
			}
			if request.identityLayout != nil && ((error.pageReference != nil && !error.isContentFailure) || error.isCancellation) {
				status = L10n.t("核对的页面已变化，请返回重新核对。", "A reviewed page changed. Return and review again.")
			} else if case .pageFailed(_, .ocrReviewRequired) = error {
				manualReviewRequired = true
				status = L10n.t("需要逐页复核原图后才能生成证件导出文件。", "Review each original identity page before preparing this export.")
			} else if !Task.isCancelled && !error.isCancellation {
				let failedPage = error.pageReference.flatMap { reference in scan?.capturesArray.first(where: { $0.id == reference.pageID }) }
				let page = failedPage.map { L10n.t("第 \($0.pageNumber) 页：", "Page \($0.pageNumber): ") } ?? ""
				status = L10n.t("预览文件生成失败：\(page)\(error.localizedDescription)", "Could not prepare preview: \(page)\(error.localizedDescription)")
			}
		} catch is CancellationError {
			if prepareGeneration == generation, isVisible, taskKey == generationTaskKey, let exportTaskID {
				try? exportTaskStore.update(exportTaskID) { $0.state = .paused }
			}
		} catch let error as CocoaError where error.code == .fileWriteOutOfSpace {
			guard !Task.isCancelled, prepareGeneration == generation, isVisible, taskKey == generationTaskKey else { return }
			if let exportTaskID { try? exportTaskStore.update(exportTaskID) { $0.state = .failed } }
			status = L10n.t("存储空间不足，无法生成导出文件。请清理空间后重试。", "Not enough storage to prepare the export. Free up space and try again.")
		} catch {
			guard !Task.isCancelled, prepareGeneration == generation, isVisible, taskKey == generationTaskKey else { return }
			if let exportTaskID { try? exportTaskStore.update(exportTaskID) { $0.state = .failed } }
			status = L10n.t("无法打开这份扫描件，请重新验证后再试。", "Could not open this scan. Authenticate again and retry.")
		}
	}

	private func finishPreparationCheckpoint() {
		guard let exportTaskID else { return }
		do {
			try exportTaskStore.remove(id: exportTaskID)
		} catch {
			do {
				try exportTaskStore.update(exportTaskID) { $0.state = .completed }
			} catch {
				status = L10n.t("预览已生成，但导出恢复记录未能清除。可返回扫描件列表放弃该任务。", "The preview is ready, but its recovery record could not be cleared. You can discard it from the scan library.")
				return
			}
		}
		self.exportTaskID = nil
	}

	private func presentQuickShare(_ artifact: ScanExportArtifact) {
		guard quickShare, let scan, scan.scanCategory != .identity, !scan.locked else {
			if let released = workflowState.invalidateCurrent() { service.release(released) }
			status = L10n.t("受保护或证件扫描件请使用完整导出并核对预览。", "Use the full export flow to review protected or identity scans.")
			return
		}
		guard beginConsumer(artifact) else { return }
		let controller = UIActivityViewController(activityItems: artifact.urls, applicationActivities: nil)
		controller.completionWithItemsHandler = { _, completed, _, error in
			Task { @MainActor in
				let message: String?
				if let error { message = error.localizedDescription }
				else if !completed { message = L10n.t("已取消分享。", "Sharing was cancelled.") }
				else { message = nil }
				finishConsumer(artifact.id, service: service, message: message)
				if error == nil, isVisible { dismiss() }
			}
		}
		if !SharePresenter.present(controller) {
			finishConsumer(artifact.id, service: service, message: L10n.t("无法打开系统分享面板。", "Could not open the system share sheet."))
		}
	}

	private func sourceScan() throws -> Scan {
		let scanIDs = Set(request.pages.map(\.scanID))
		guard scanIDs.count == 1, let id = scanIDs.first else { throw ScanExportError.invalidRequest }
		let fetch = NSFetchRequest<Scan>(entityName: "Scan")
		fetch.fetchLimit = 1
		fetch.predicate = NSPredicate(format: "id == %@ AND deletedAt == nil", id as CVarArg)
		guard let result = try context.fetch(fetch).first else { throw ScanExportError.unavailablePage }
		return result
	}

	private func validateSourceForDisplay() -> Bool {
		guard scenePhase == .active, !sourceAccessNeedsReauthorization,
		      let scan, let grant, scan.deletedAt == nil, !scan.isDeleted,
		      scan.scanCategory == authorizedSourceCategory else { return false }
		return (try? accessSession.validate(grant, scans: [scan])) != nil
	}

	private func handleSourceContextChange(_ notification: Notification) {
		let keys = [NSInsertedObjectsKey, NSUpdatedObjectsKey, NSDeletedObjectsKey, NSRefreshedObjectsKey, NSInvalidatedObjectsKey]
		let changed = keys.flatMap { notification.userInfo?[$0] as? Set<NSManagedObject> ?? [] }
		guard changed.contains(where: { knownSourceObjectIDs.contains($0.objectID) || (($0 as? ScanCapture)?.parent?.objectID == scan?.objectID) || (($0 as? ScanRecognizedItem)?.parent?.parent?.objectID == scan?.objectID) }) else { return }
		guard validateSourceForDisplay() else {
			sourceAccessNeedsReauthorization = true
			grant = nil
			invalidateArtifact()
			manualReviewRequired = false
			return
		}
		// Any source-row/page edit binds a new preview and manual review to new data.
		invalidateArtifact()
		manualReviewRequired = false
		restartToken = UUID()
	}

	private func cancelPreparation() {
		guard isPreparing else { return }
		prepareGeneration = UUID()
		isPreparing = false
		preparationProgress = nil
		if let exportTaskID { try? exportTaskStore.update(exportTaskID) { $0.state = .paused } }
		let token = UUID()
		cancelledPreparationTaskKey = preparationKey(for: token)
		restartToken = token
		if quickShare {
			dismiss()
			return
		}
		status = L10n.t("已取消生成；可以重新生成预览。", "Preparation canceled. You can prepare a new preview.")
	}

	private func invalidateArtifact() {
		if let old = workflowState.invalidateCurrent() { service.release(old) }
		identityPreviewURLs = []
		identityPreviewReady = false
		resetActionConfirmations()
	}

	private func apply(_ preset: ScanExportPreset, identity: Bool) {
		apply(preset, identity: identity, editingName: nil)
	}

	private func apply(_ preset: ScanExportPreset, identity: Bool, editingName: String?) {
		if identity {
			guard Set(request.pages.map(\.scanID)).count == 1 else {
				status = L10n.t("多份扫描件不能直接制作单一证件副本；请逐份核对。", "A single identity copy cannot combine multiple scans. Review each scan separately.")
				return
			}
			invalidateArtifact()
			var seed = preset.makeRequest(pages: request.pages, displayName: request.displayName)
			seed.options.searchable = request.options.searchable
			if let onIdentityEdit { onIdentityEdit(seed) }
			else { identitySeed = seed; showIdentityEditor = true }
			return
		}
		invalidateArtifact()
		identityPresetSelected = identity
		presetName = editingName ?? ""
		privacyConfirmedArtifactID = nil
		manualReviewConfirmed = false
		status = nil
		kind = preset.kind
		quality = preset.quality
		filter = preset.filter
		paper = preset.paper
		targetBytes = preset.targetBytes
		targetChoice = Self.targetChoice(for: preset.targetBytes)
		workflowState.restoreCustomTarget(targetChoice == "custom" ? Self.megabyteText(for: preset.targetBytes) : "")
		settings.lastExportKind = preset.kind.rawValue
		restartToken = UUID()
	}

	private func returnToIdentityEdit() {
		guard request.identityLayout != nil else { return }
		invalidateArtifact()
		restartToken = UUID()
		if let onIdentityEdit { onIdentityEdit(request) } else { dismiss() }
	}

	private func saveIdentityCopy() {
		guard request.identityLayout != nil, let artifact, canConsume, beginConsumer(artifact) else { return }
		guard let grant, validate(artifact) else { finishConsumer(artifact.id, service: service, message: nil); return }
		do {
			_ = try service.saveIdentityCopy(from: artifact, title: request.displayName, grant: grant, context: context)
			identityCopySaved = true
			operationMessage = L10n.t("用途副本已保存到扫描件库。", "Identity copy saved to Scans.")
		} catch {
			operationMessage = L10n.t("用途副本保存失败：\(error.localizedDescription)", "Could not save identity copy: \(error.localizedDescription)")
		}
		finishConsumer(artifact.id, service: service, message: operationMessage)
	}

	private func builtInTitle(_ key: String) -> String {
		switch key {
		case "wechat": return L10n.t("微信发送", "Send in WeChat")
		case "a4-print": return L10n.t("A4 打印", "A4 print")
		default: return L10n.t("证件副本", "ID copy")
		}
	}

	private func savePreset() {
		let name = presetName.trimmingCharacters(in: .whitespacesAndNewlines)
		guard !name.isEmpty else { return }
		guard targetChoice != "custom" || workflowState.hasAppliedCustomTarget(targetBytes) else {
			status = L10n.t("请先应用有效的自定义大小目标，再保存方案。", "Apply a valid custom size target before saving this preset.")
			return
		}
		var values = savedPresets.filter { $0.name != name }
		values.append(ScanExportPreset(name: name, kind: kind, quality: quality, filter: filter, paper: paper, targetBytes: targetBytes))
		persist(values)
		presetName = ""
		isPresetNameFocused = false
	}

	private func deletePreset(_ preset: ScanExportPreset) {
		persist(savedPresets.filter { $0.id != preset.id })
	}

	private func persist(_ presets: [ScanExportPreset]) {
		guard let data = try? JSONEncoder().encode(presets), let value = String(data: data, encoding: .utf8) else { return }
		settings.scanExportPresetsJSON = value
	}

	private func validate(_ artifact: ScanExportArtifact) -> Bool {
		guard let scan, let grant else { status = L10n.t("访问授权已失效，请重新打开预览。", "Access expired. Reopen the preview."); return false }
		do {
			try accessSession.validate(grant, scans: [scan])
			try service.validate(artifact, grant: grant, context: context)
			return true
		} catch {
			invalidateArtifact()
			status = L10n.t("扫描页或授权已变化，请重新生成预览。", "A page or access grant changed. Prepare the preview again.")
			restartToken = UUID()
			return false
		}
	}

	private func beginConsumer(_ artifact: ScanExportArtifact) -> Bool {
		guard workflowState.beginConsumer(artifact) else { return false }
		guard validate(artifact) else {
			finishConsumer(artifact.id, service: service, message: nil)
			return false
		}
		return true
	}

	private func finishConsumer(_ id: UUID, service: ScanExportService, message: String?) {
		guard let consumed = workflowState.finishConsumer(id) else { return }
		service.release(consumed)
		operationMessage = message
		guard !quickShare, isVisible, !isPreparing, workflowState.currentArtifact == nil, exportTaskID == nil else { return }
		resetActionConfirmations()
		let token = UUID()
		consumerRefreshTaskKey = preparationKey(for: token)
		restartToken = token
	}

	private func cancelFolderSave() {
		guard let artifact = workflowState.activeArtifact else { return }
		guard workflowState.currentArtifact?.id == artifact.id else {
			finishConsumer(artifact.id, service: service, message: nil)
			return
		}
		_ = workflowState.cancelConsumer(artifact.id)
	}
}

struct ScanPDFPreview: UIViewRepresentable {
	let url: URL
	let expectedPageCount: Int?
	let onReadinessChanged: (Bool) -> Void

	init(url: URL, expectedPageCount: Int? = nil, onReadinessChanged: @escaping (Bool) -> Void = { _ in }) {
		self.url = url
		self.expectedPageCount = expectedPageCount
		self.onReadinessChanged = onReadinessChanged
	}

	func makeUIView(context: Context) -> PDFView {
		let view = ScanExportPDFView()
		view.autoScales = true
		view.displayMode = .singlePageContinuous
		view.displayDirection = .vertical
		view.expectedPageCount = expectedPageCount
		view.onReadinessChanged = onReadinessChanged
		view.document = context.coordinator.makeReadOnlyDocument(from: url)
		view.isAccessibilityElement = true
		view.accessibilityIdentifier = "export.pagePreview"
		view.accessibilityLabel = L10n.t("PDF 页面预览", "PDF page preview")
		view.accessibilityValue = String(view.document?.pageCount ?? 0)
		return view
	}

	func updateUIView(_ view: PDFView, context: Context) {
		guard let renderView = view as? ScanExportPDFView else { return }
		renderView.expectedPageCount = expectedPageCount
		renderView.onReadinessChanged = onReadinessChanged
		if context.coordinator.sourceURL != url {
			renderView.resetReadiness()
			renderView.document = context.coordinator.makeReadOnlyDocument(from: url)
		}
		view.accessibilityValue = String(view.document?.pageCount ?? 0)
		renderView.setNeedsLayout()
	}

	static func dismantleUIView(_ view: PDFView, coordinator: Coordinator) {
		view.document = nil
		coordinator.releasePreview()
	}

	func makeCoordinator() -> Coordinator { Coordinator() }

	final class Coordinator {
		private(set) var sourceURL: URL?
		private var previewURL: URL?

		func makeReadOnlyDocument(from sourceURL: URL) -> PDFDocument? {
			releasePreview()
			guard let source = PDFDocument(url: sourceURL) else { return nil }
			let previewURL = sourceURL.deletingLastPathComponent().appendingPathComponent(".preview-\(UUID().uuidString).pdf")
			let options: [PDFDocumentWriteOption: Any] = [
			.ownerPasswordOption: UUID().uuidString,
			.accessPermissionsOption: NSNumber(value: 0)
			]
			guard source.write(to: previewURL, withOptions: options) else { return nil }
			do {
				try FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: previewURL.path)
			} catch {
				try? FileManager.default.removeItem(at: previewURL)
				return nil
			}
			guard let document = PDFDocument(url: previewURL), document.isEncrypted,
			      !document.isLocked, !document.allowsCopying else {
				try? FileManager.default.removeItem(at: previewURL)
				return nil
			}
			self.sourceURL = sourceURL
			self.previewURL = previewURL
			return document
		}

		func releasePreview() {
			if let previewURL { try? FileManager.default.removeItem(at: previewURL) }
			previewURL = nil
			sourceURL = nil
		}
	}
}

private final class ScanExportPDFView: PDFView {
	var expectedPageCount: Int?
	var onReadinessChanged: ((Bool) -> Void)?
	private var lastReadiness: Bool?

	override func layoutSubviews() {
		super.layoutSubviews()
		reportReadinessIfChanged()
	}

	override func didMoveToWindow() {
		super.didMoveToWindow()
		setNeedsLayout()
	}

	func resetReadiness() { lastReadiness = nil }

	private func reportReadinessIfChanged() {
		let ready: Bool
		if let document, document.pageCount > 0,
		   expectedPageCount == nil || document.pageCount == expectedPageCount,
		   let documentView, documentView.window === window,
		   bounds.width > 0, bounds.height > 0,
		   documentView.bounds.width > 0, documentView.bounds.height > 0,
		   isActuallyVisibleInWindow, !visiblePages.isEmpty {
			ready = visiblePages.contains { !$0.bounds(for: .mediaBox).isEmpty }
		} else { ready = false }
		guard lastReadiness != ready else { return }
		lastReadiness = ready
		onReadinessChanged?(ready)
	}

	private var isActuallyVisibleInWindow: Bool {
		guard let window else { return false }
		var visibleRect = convert(bounds, to: window).intersection(window.bounds)
		var ancestor = superview
		while let view = ancestor, !visibleRect.isNull, !visibleRect.isEmpty {
			if view.clipsToBounds {
				visibleRect = visibleRect.intersection(view.convert(view.bounds, to: window))
			}
			ancestor = view.superview
		}
		return !visibleRect.isNull && !visibleRect.isEmpty
	}
}

struct ScanExportQuickLook: UIViewControllerRepresentable {
	let urls: [URL]

	func makeUIViewController(context: Context) -> QLPreviewController {
		let controller = QLPreviewController()
		controller.dataSource = context.coordinator
		return controller
	}

	func updateUIViewController(_ controller: QLPreviewController, context: Context) {
		context.coordinator.urls = urls
		controller.reloadData()
	}

	func makeCoordinator() -> Coordinator { Coordinator(urls: urls) }

	final class Coordinator: NSObject, QLPreviewControllerDataSource {
		var urls: [URL]
		init(urls: [URL]) { self.urls = urls }
		func numberOfPreviewItems(in controller: QLPreviewController) -> Int { urls.count }
		func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem { urls[index] as NSURL }
	}
}
