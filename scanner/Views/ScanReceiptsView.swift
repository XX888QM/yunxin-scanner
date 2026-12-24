import CoreData
import SwiftUI

@MainActor
struct ScanReceiptsView: View {
	@Environment(\.managedObjectContext) private var context
	@ObservedObject private var access = ScanAccessSession.shared
	@EnvironmentObject private var editorPresentation: ScanEditorPresentation
	@FetchRequest(sortDescriptors: [NSSortDescriptor(keyPath: \Scan.receiptDate, ascending: false), NSSortDescriptor(keyPath: \Scan.timestamp, ascending: false)], predicate: NSPredicate(format: "deletedAt == nil AND categoryRaw == %@", ScanCategory.receipt.rawValue), animation: .default)
	private var receipts: FetchedResults<Scan>
	@State private var service = ScanReceipts()
	@State private var exportService = ScanExportService()
	@State private var grant: ScanAccessGrant?
	@State private var selectedMonth = Calendar.current.startOfMonth(for: Date())
	@State private var statusFilter = ReceiptStatusFilter.all
	@State private var selectedIDs: Set<UUID> = []
	@State private var hasSelection = false
	@State private var exportState = ScanExportBatchState()
	@State private var exportTask: Task<Void, Never>?
	@State private var presentedBatch: ScanExportBatch?
	@State private var presentedBatchID: UUID?
	@State private var dismissingBatchID: UUID?
	@State private var isResultDismissing = false
	@State private var showExportResult = false
	@State private var isAuthorizing = false
	@State private var isExporting = false
	@State private var errorMessage: String?
	@State private var exportMessage: String?

	private var currentScans: [Scan] { Array(receipts) }
	private var exportResultBinding: Binding<Bool> {
		Binding(get: { showExportResult }, set: { value in
			if !value { dismissingBatchID = presentedBatchID; isResultDismissing = true }
			showExportResult = value
		})
	}
	private var receiptKey: String { currentScans.compactMap(\.id).map(\.uuidString).joined(separator: ",") }
	private var validGrant: ScanAccessGrant? {
		guard editorPresentation.isForegroundActive, let grant else { return nil }
		do { try access.validate(grant, scans: currentScans); return grant } catch { return nil }
	}
	private var monthlyItems: [Scan] {
		guard let validGrant else { return [] }
		return (try? service.monthlyItems(scans: currentScans, month: selectedMonth, calendar: Calendar.current, grant: validGrant)) ?? []
	}
	private var visibleMonthlyItems: [Scan] {
		monthlyItems.filter { scan in
			switch statusFilter {
			case .all: return true
			case .pending: return scan.reimbursementRaw != "reimbursed"
			case .reimbursed: return scan.reimbursementRaw == "reimbursed"
			}
		}
	}
	private var exportIDs: Set<UUID> { selectedIDs.intersection(visibleMonthlyItems.compactMap(\.id)) }
	private var totals: [(String, Decimal)] {
		guard let validGrant, let values = try? service.totals(scans: currentScans, month: selectedMonth, calendar: Calendar.current, grant: validGrant) else { return [] }
		return values.sorted { $0.key < $1.key }
	}
	private var undated: [Scan] {
		guard let validGrant else { return [] }
		return (try? service.unknownDateItems(scans: currentScans, month: selectedMonth, calendar: Calendar.current, grant: validGrant)) ?? []
	}

	var body: some View {
		Group {
			if currentScans.isEmpty {
				Text(L10n.t("暂无收据。", "No receipts yet."))
					.font(.system(size: 15)).foregroundColor(ScanTheme.muted)
					.frame(maxWidth: .infinity, maxHeight: .infinity)
					.background(ScanTheme.canvas.ignoresSafeArea())
			} else if let validGrant {
				ScrollView {
					VStack(alignment: .leading, spacing: 16) {
						monthSection(grant: validGrant)
						totalsSection
						pendingConfirmationSection(grant: validGrant)
						monthlySection(grant: validGrant)
						undatedSection(grant: validGrant)
						if let errorMessage { messageCard(errorMessage) }
						if let exportMessage { messageCard(exportMessage) }
					}
					.padding(20)
				}
				.background(ScanTheme.canvas.ignoresSafeArea())
			} else {
				VStack(spacing: 12) {
					ProgressView()
					Text(L10n.t("正在验证收据访问权限…", "Verifying receipt access…"))
						.font(.system(size: 15)).foregroundColor(ScanTheme.muted)
					if let errorMessage { Text(errorMessage).font(.system(size: 14)).foregroundColor(ScanTheme.ink) }
				}
				.frame(maxWidth: .infinity, maxHeight: .infinity)
				.background(ScanTheme.canvas.ignoresSafeArea())
			}
		}
		.navigationTitle(L10n.t("收据台账", "Receipt ledger"))
		.navigationBarTitleDisplayMode(.inline)
		.task(id: receiptKey) { await authorize() }
		.onChange(of: access.generation) { _ in
			if validGrant == nil { revokeAccess() }
		}
		.onChange(of: receiptKey) { _ in invalidateExport() }
		.onChange(of: statusFilter) { _ in invalidateExport() }
		.onDisappear { invalidateExport() }
		.onChange(of: editorPresentation.applicationPhase) { phase in
			if phase != .active { revokeAccess() }
			else if grant == nil { Task { await authorize() } }
		}
		.onChange(of: editorPresentation.item?.id) { id in
			if id == nil && validGrant == nil { Task { await authorize() } }
		}
		.onChange(of: selectedMonth) { value in
			let calendar = Calendar.current
			let month = calendar.startOfMonth(for: value)
			selectedMonth = month
			if let grant = validGrant,
				let items = try? service.monthlyItems(scans: currentScans, month: month, calendar: calendar, grant: grant) {
				selectedIDs = Set(items.filter { $0.receiptConfirmedAt != nil }.compactMap(\.id))
				hasSelection = true
			} else { selectedIDs = []; hasSelection = false }
			invalidateExport()
		}
		.sheet(isPresented: exportResultBinding, onDismiss: dismissPresentedResult) {
			if let batch = presentedBatch, let grant = validGrant {
				NavigationView {
					ScrollView(.vertical, showsIndicators: true) { ScanExportResultView(
						artifacts: batch.artifacts,
						service: exportService,
						grant: grant,
						context: context,
						manifest: batch.manifest,
						summary: batch.summary,
						targetMet: true,
						isEnabled: validGrant != nil && exportState.currentBatch?.id == batch.id,
						identityPreviewURLs: [],
						privacyConfirmationArtifactID: nil,
						isPrivacyConfirmed: false,
						canConfirmPrivacy: false,
						privacyPreviewArtifacts: [],
						privacyReviewArtifacts: [],
						onConfirmPrivacy: nil,
						onBegin: { exportState.beginConsumer(batch.id) },
						onFinish: { message in
							if let finished = exportState.finishConsumer(batch.id) { exportService.releaseGroup(finished.artifacts) }
							if presentedBatchID == batch.id {
								closeResultSheet()
								if exportState.currentBatch == nil { exportMessage = message }
							}
						},
						onCancel: {
							if let retired = exportState.cancelConsumer(batch.id) { exportService.releaseGroup(retired.artifacts) }
							if presentedBatchID == batch.id, exportState.currentBatch == nil { closeResultSheet() }
						},
						onSaveIdentityCopy: nil,
						onAcceptOversize: nil
					).padding(20) }
					.background(ScanTheme.canvas.ignoresSafeArea())
					.navigationTitle(L10n.t("导出预览", "Export preview"))
					.toolbar { ToolbarItem(placement: .cancellationAction) { Button(L10n.t("关闭", "Close")) { closeExportResult() }.accessibilityIdentifier("receipts.result.close") } }
				}
			}
		}
	}

	private func monthSection(grant: ScanAccessGrant) -> some View {
		section(L10n.t("月度筛选", "Month")) {
			DatePicker(L10n.t("选择月份", "Select month"), selection: $selectedMonth, displayedComponents: .date)
				.datePickerStyle(.compact)
				.accessibilityIdentifier("receipts.month")
			HStack {
				ForEach(ReceiptStatusFilter.allCases) { value in
					Button(value.title) { statusFilter = value }
						.font(.system(size: 13, weight: .semibold))
						.foregroundColor(statusFilter == value ? ScanTheme.onCta : ScanTheme.ink)
						.padding(.horizontal, 12).frame(minHeight: 36)
						.background(statusFilter == value ? ScanTheme.cta : ScanTheme.well, in: Capsule())
						.accessibilityAddTraits(statusFilter == value ? [.isSelected] : [])
				}
			}
			if !visibleMonthlyItems.isEmpty {
				Button(isExporting ? L10n.t("正在准备…", "Preparing…") : L10n.t("预览并导出 CSV + 票据 ZIP", "Preview and export CSV + receipt ZIP"), action: prepareExport)
					.buttonStyle(SettingsPressStyle()).disabled(isExporting || exportIDs.isEmpty)
					.accessibilityIdentifier("receipts.export")
			}
		}
	}

	private var totalsSection: some View {
		section(L10n.t("本月按币种合计（仅已确认）", "Monthly totals by currency (confirmed only)")) {
			if totals.isEmpty {
				Text(L10n.t("暂无可汇总的已确认金额。", "No confirmed amounts to total."))
					.font(.system(size: 14)).foregroundColor(ScanTheme.muted)
			} else {
				ForEach(totals, id: \.0) { currency, amount in
					HStack { Text(currency); Spacer(); Text(NSDecimalNumber(decimal: amount).stringValue) }
						.font(.system(size: 17, weight: .semibold)).foregroundColor(ScanTheme.ink)
				}
			}
			let missing = ScanReceipts.missingCurrencyCount(in: monthlyItems)
			if missing > 0 {
				Text(L10n.t("有 \(missing) 张已确认收据未填币种，未计入合计；点「编辑字段」补上币种即可。", "\(missing) confirmed receipt(s) have no currency and are not in the totals. Use Edit fields to add one."))
					.font(.system(size: 13)).foregroundColor(ScanTheme.muted)
			}
		}
	}

	private func pendingConfirmationSection(grant: ScanAccessGrant) -> some View {
		let pending = currentScans.filter { $0.receiptConfirmedAt == nil }
		return section(L10n.t("待确认", "Needs confirmation")) {
			if pending.isEmpty {
				Text(L10n.t("没有待确认收据。", "No receipts are waiting for confirmation."))
					.font(.system(size: 14)).foregroundColor(ScanTheme.muted)
			} else {
				ForEach(pending, id: \.objectID) { scan in receiptRow(scan, grant: grant, selectable: false) }
			}
		}
	}

	private func monthlySection(grant: ScanAccessGrant) -> some View {
		section(L10n.t("本月收据", "This month")) {
			if visibleMonthlyItems.isEmpty {
				Text(L10n.t("这个月还没有收据。", "No receipts for this month."))
					.font(.system(size: 14)).foregroundColor(ScanTheme.muted)
			} else {
				ForEach(visibleMonthlyItems, id: \.objectID) { scan in receiptRow(scan, grant: grant, selectable: scan.receiptConfirmedAt != nil) }
			}
		}
	}

	private func undatedSection(grant: ScanAccessGrant) -> some View {
		section(L10n.t("日期待确认（不计入月份）", "Date unknown (not assigned to a month)")) {
			if undated.isEmpty {
				Text(L10n.t("没有日期未知的收据。", "No receipts with unknown dates."))
					.font(.system(size: 14)).foregroundColor(ScanTheme.muted)
			} else {
				ForEach(undated, id: \.objectID) { scan in receiptRow(scan, grant: grant, selectable: false) }
			}
		}
	}

	private func receiptRow(_ scan: Scan, grant: ScanAccessGrant, selectable: Bool) -> some View {
		VStack(alignment: .leading, spacing: 9) {
			HStack(alignment: .top) {
				VStack(alignment: .leading, spacing: 4) {
					Text(scan.merchant?.isEmpty == false ? scan.merchant! : L10n.t("未填写商户", "Merchant not entered"))
						.font(.system(size: 16, weight: .semibold)).foregroundColor(ScanTheme.ink)
						.accessibilityIdentifier("receipts.row.merchant.\(scan.id?.uuidString.lowercased() ?? "missing")")
					HStack(spacing: 8) {
					Text(scan.amountText ?? L10n.t("金额待补", "Amount missing"))
						.accessibilityIdentifier("receipts.row.details.\(scan.id?.uuidString.lowercased() ?? "missing")")
						if let currency = scan.receiptCurrency, !currency.isEmpty { Text(currency) }
						if let date = scan.receiptDate { Text(date, style: .date) }
					}
					.font(.system(size: 13)).foregroundColor(ScanTheme.muted)
					Text(scan.receiptConfirmedAt == nil ? L10n.t("待确认", "Needs confirmation") : (scan.reimbursementRaw == "reimbursed" ? L10n.t("已报销", "Reimbursed") : L10n.t("待报销", "Pending reimbursement")))
						.font(.system(size: 12, weight: .semibold)).foregroundColor(ScanTheme.gold)
				}
				Spacer(minLength: 4)
				if selectable, let id = scan.id {
					Button { toggleSelected(id) } label: {
						Image(systemName: selectedIDs.contains(id) ? "checkmark.circle.fill" : "circle")
							.font(.system(size: 21)).foregroundColor(selectedIDs.contains(id) ? ScanTheme.cta : ScanTheme.muted)
					}
					.accessibilityLabel(selectedIDs.contains(id) ? L10n.t("从导出清单排除", "Exclude from export") : L10n.t("加入导出清单", "Include in export"))
				}
			}
			HStack {
				Button(L10n.t("编辑字段", "Edit fields")) {
					guard let grant = validGrant else { return }
					let selection = $selectedIDs
					let month = selectedMonth
					editorPresentation.openReceipt(scan, grant: grant) {
						if let id = scan.id, let date = scan.receiptDate,
							ScanReceipts.isInMonth(date, month: month, calendar: Calendar.current) {
							selection.wrappedValue.insert(id)
						}
					}
				}
					.buttonStyle(SettingsPressStyle())
					.accessibilityIdentifier("receipts.edit.\(scan.id?.uuidString.lowercased() ?? "missing")")
				if scan.receiptConfirmedAt != nil {
					Button(scan.reimbursementRaw == "reimbursed" ? L10n.t("标为待报销", "Mark pending") : L10n.t("标为已报销", "Mark reimbursed")) {
						setReimbursed(scan.reimbursementRaw != "reimbursed", scan: scan, grant: grant)
					}.buttonStyle(SettingsPressStyle())
				}
			}
			.font(.system(size: 13, weight: .semibold)).foregroundColor(ScanTheme.ink)
		}
		.padding(12)
		.background(ScanTheme.well, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
	}

	private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
		VStack(alignment: .leading, spacing: 12) {
			Text(title).font(.system(size: 13, weight: .semibold)).foregroundColor(ScanTheme.muted)
			content()
		}
		.padding(16).frame(maxWidth: .infinity, alignment: .leading)
		.background(ScanTheme.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
		.overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(ScanTheme.line, lineWidth: 1))
	}

	private func messageCard(_ message: String) -> some View {
		Text(message).font(.system(size: 14, weight: .medium)).foregroundColor(ScanTheme.ink)
			.padding(14).frame(maxWidth: .infinity, alignment: .leading)
			.background(ScanTheme.well, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
	}

	private func authorize() async {
		guard editorPresentation.isForegroundActive, grant == nil, !isAuthorizing, editorPresentation.item == nil else { return }
		guard !currentScans.isEmpty else { grant = nil; return }
		isAuthorizing = true
		defer { isAuthorizing = false }
		do {
			let authorized = try await access.authorize(scans: currentScans, reason: L10n.t("查看收据台账", "View the receipt ledger"))
			try access.validate(authorized, scans: currentScans)
			grant = authorized
			let confirmed = Set(try service.monthlyItems(scans: currentScans, month: selectedMonth, calendar: Calendar.current, grant: authorized).filter { $0.receiptConfirmedAt != nil }.compactMap(\.id))
			selectedIDs = hasSelection ? selectedIDs.intersection(confirmed) : confirmed
			hasSelection = true
			errorMessage = nil
		} catch {
			grant = nil
			errorMessage = L10n.t("无法验证收据访问权限。", "Could not verify receipt access.")
		}
	}

	private func revokeAccess() {
		grant = nil
		invalidateExport()
		if editorPresentation.isForegroundActive { Task { await authorize() } }
	}

	private func prepareExport() {
		let selection = exportIDs
		guard let grant = validGrant, !isExporting, !selection.isEmpty else { return }
		let generation = exportState.beginGeneration()
		if let released = generation.released { exportService.releaseGroup(released.artifacts) }
		let token = generation.token
		let scans = currentScans
		let month = selectedMonth
		let calendar = Calendar.current
		closeResultSheet()
		isExporting = true
		errorMessage = nil
		exportMessage = nil
		exportTask = Task { @MainActor in
			do {
				let batch = try await service.prepareExport(scans: scans, month: month, calendar: calendar, grant: grant, context: context, service: exportService, selectedIDs: selection)
				guard !Task.isCancelled, exportState.accepts(token),
					(try? access.validate(grant, scans: scans)) != nil else {
					exportService.releaseGroup(batch.artifacts)
					if exportState.accepts(token) { throw ScanExportError.stale }
					return
				}
				let previous = exportState.publish(batch, token: token)
				guard exportState.currentBatch?.id == batch.id else { exportService.releaseGroup(batch.artifacts); return }
				if let previous { exportService.releaseGroup(previous.artifacts) }
				if !showExportResult && !isResultDismissing { presentResult(batch) }
			} catch {
				if exportState.accepts(token), !Task.isCancelled {
					if let exportError = error as? ScanExportError, !exportError.isContentFailure { exportMessage = L10n.t("收据或访问状态已变化，已取消本次导出，请重新预览。", "Receipt data or access changed. Export cancelled; prepare a new preview.") }
					else { exportMessage = L10n.t("收据导出失败：\(error.localizedDescription)", "Receipt export failed: \(error.localizedDescription)") }
				}
			}
			if exportState.accepts(token) { isExporting = false; exportTask = nil }
		}
	}

	private func setReimbursed(_ value: Bool, scan: Scan, grant: ScanAccessGrant) {
		do { try service.setReimbursed(value, for: scan, grant: grant); errorMessage = nil }
		catch { errorMessage = L10n.t("保存报销状态失败。", "Could not save the reimbursement status.") }
	}

	private func toggleSelected(_ id: UUID) {
		if selectedIDs.contains(id) { selectedIDs.remove(id) } else { selectedIDs.insert(id) }
		invalidateExport()
	}

	private func invalidateExport() {
		exportTask?.cancel()
		exportTask = nil
		isExporting = false
		if let released = exportState.invalidate() { exportService.releaseGroup(released.artifacts) }
		closeResultSheet()
	}

	private func closeExportResult() {
		closeResultSheet()
	}

	private func closeResultSheet() {
		if showExportResult {
			dismissingBatchID = presentedBatchID
			isResultDismissing = true
			showExportResult = false
		}
	}

	private func presentResult(_ batch: ScanExportBatch) {
		presentedBatch = batch
		presentedBatchID = batch.id
		showExportResult = true
	}

	private func dismissPresentedResult() {
		let dismissedID = dismissingBatchID ?? presentedBatchID
		if let dismissedID, let released = exportState.dismiss(dismissedID) { exportService.releaseGroup(released.artifacts) }
		dismissingBatchID = nil
		isResultDismissing = false
		presentedBatch = nil
		presentedBatchID = nil
		if let next = exportState.currentBatch { presentResult(next) }
	}
}

private enum ReceiptStatusFilter: String, CaseIterable, Identifiable {
	case all, pending, reimbursed
	var id: String { rawValue }
	var title: String {
		switch self {
		case .all: return L10n.t("全部", "All")
		case .pending: return L10n.t("待报销", "Pending")
		case .reimbursed: return L10n.t("已报销", "Reimbursed")
		}
	}
}

private struct ScanReceiptOriginalPreviewRequest: Identifiable {
	let id = UUID()
	let pageID: UUID
	let contentRevision: Int32
}

@MainActor
final class ScanReceiptEditorDraft: ObservableObject {
	private(set) var confirmationBaseline: ScanReceiptConfirmationBaseline
	private let scanObjectID: NSManagedObjectID
	@Published private(set) var notice: String?
	@Published var merchant: String
	@Published var amount: String
	@Published var currency: String
	@Published var receiptDate: Date
	@Published var hasDate: Bool
	@Published var reimbursed: Bool
	@Published var originalPageIndex = 0

	init?(scan: Scan) {
		guard let baseline = try? ScanReceipts().confirmationBaseline(for: scan, includeOriginalPages: true) else { return nil }
		confirmationBaseline = baseline
		scanObjectID = scan.objectID
		merchant = baseline.merchant ?? ""
		amount = baseline.amountText ?? ""
		currency = ScanReceipts.draftCurrency(baseline.currency, detected: ReceiptParser.suggestions(for: scan).currency)
		receiptDate = baseline.date ?? Date()
		hasDate = baseline.date != nil
		reimbursed = baseline.reimbursement == "reimbursed"
	}

	func matchesOriginalReceipt(_ scan: Scan) -> Bool {
		scan.objectID == scanObjectID
			&& (try? ScanReceipts().confirmationBaseline(for: scan, includeOriginalPages: true)).map { confirmationBaseline.isStillCurrent($0) } == true
	}

	func rebase(onto scan: Scan) -> Bool {
		let old = confirmationBaseline
		guard scan.objectID == scanObjectID,
			let fresh = try? ScanReceipts().confirmationBaseline(for: scan, includeOriginalPages: true),
			fresh.locked == old.locked else { return false }
		if merchant == (old.merchant ?? "") { merchant = fresh.merchant ?? "" }
		if amount == (old.amountText ?? "") { amount = fresh.amountText ?? "" }
		if currency == ScanReceipts.draftCurrency(old.currency) { currency = ScanReceipts.draftCurrency(fresh.currency, detected: ReceiptParser.suggestions(for: scan).currency) }
		if hasDate == (old.date != nil), !hasDate || receiptDate == old.date {
			hasDate = fresh.date != nil
			if let date = fresh.date { receiptDate = date }
		}
		if reimbursed == (old.reimbursement == "reimbursed") { reimbursed = fresh.reimbursement == "reimbursed" }
		confirmationBaseline = fresh
		notice = L10n.t("收据已变化，你填写的内容已保留；请核对后再点确认。", "The receipt changed. What you entered was kept; review it, then confirm again.")
		return true
	}
}

@MainActor
struct ScanReceiptEditorView: View {
	@ObservedObject private var access = ScanAccessSession.shared
	@ObservedObject var scan: Scan
	@ObservedObject var draft: ScanReceiptEditorDraft
	let grant: ScanAccessGrant
	@ObservedObject var presentation: ScanEditorPresentation
	let onConfirm: () -> Void
	let onClose: () -> Void
	@State private var errorMessage: String?
	@State private var originalPreviewRequest: ScanReceiptOriginalPreviewRequest?

	var body: some View {
		NavigationView {
			Group {
			if hasCurrentAccess {
			Form {
				Section(L10n.t("收据信息", "Receipt details")) {
					TextField(L10n.t("商户", "Merchant"), text: $draft.merchant)
						.accessibilityIdentifier("receipts.editor.merchant")
					TextField(L10n.t("金额", "Amount"), text: $draft.amount).keyboardType(.decimalPad).accessibilityIdentifier("receipts.editor.amount")
					if !validAmount { Text(L10n.t("金额格式无效或数值超出范围。", "The amount is invalid or out of range.")).font(.system(size: 13)).foregroundColor(.red) }
					TextField(L10n.t("币种代码（例如 CNY）", "Currency code (for example, CNY)"), text: $draft.currency).textInputAutocapitalization(.characters).autocorrectionDisabled().accessibilityIdentifier("receipts.editor.currency")
					Button(L10n.t("重新采用机器识别建议", "Adopt machine suggestions"), action: adoptSuggestions)
						.disabled(scan.totalRecognizedItems == 0)
					Toggle(L10n.t("有明确日期", "Date is known"), isOn: $draft.hasDate)
					if draft.hasDate { DatePicker(L10n.t("收据日期", "Receipt date"), selection: $draft.receiptDate, displayedComponents: .date) }
					Toggle(L10n.t("已报销", "Reimbursed"), isOn: $draft.reimbursed)
				}
				Section(L10n.t("原图对照", "Original receipt")) {
					if scan.capturesArray.count > 1 {
						Picker(L10n.t("页面", "Page"), selection: $draft.originalPageIndex) {
							ForEach(scan.capturesArray.indices, id: \.self) { index in Text("\(index + 1)").tag(index) }
						}
					}
					Button(L10n.t("查看原图", "View original image")) {
						if let capture = originalCapture, let pageID = capture.id {
							originalPreviewRequest = ScanReceiptOriginalPreviewRequest(pageID: pageID, contentRevision: capture.contentRevision)
						}
					}
						.disabled(originalCapture == nil || !hasCurrentAccess)
						.accessibilityIdentifier("receipts.editor.original")
				}
				if let message = errorMessage ?? draft.notice { Section { Text(message).foregroundColor(.red) } }
				Section {
					Text(L10n.t("未填写的日期保持未知，不会自动使用今天。金额只接受完整数字。", "An empty date stays unknown; it is never set to today automatically. Amounts must be complete numbers."))
						.font(.system(size: 13)).foregroundColor(ScanTheme.muted)
				}
			}
			} else {
				ScanTheme.canvas.ignoresSafeArea()
			}
			}
			.navigationTitle(L10n.t("确认收据", "Confirm receipt"))
			.navigationBarTitleDisplayMode(.inline)
			.toolbar {
				ToolbarItem(placement: .cancellationAction) { Button(L10n.t("取消", "Cancel"), action: onClose).accessibilityIdentifier("receipts.editor.cancel") }
				ToolbarItem(placement: .confirmationAction) { Button(L10n.t("确认", "Confirm"), action: confirm).disabled(!hasCurrentAccess || !validAmount).accessibilityIdentifier("receipts.confirm.\(scan.id?.uuidString.lowercased() ?? "missing")") }
			}
			.sheet(item: $originalPreviewRequest) { request in
				if hasCurrentAccess, let capture = scan.capturesArray.first(where: { $0.id == request.pageID }),
					capture.contentRevision == request.contentRevision {
					QuickLookView(scanCapture: capture, grant: grant, isReadOnly: true)
				} else {
					VStack(spacing: 12) {
						Text(L10n.t("当前无法读取这张原图。", "This original image is no longer available."))
							.accessibilityIdentifier("receipts.editor.original.unavailable")
						Button(L10n.t("返回编辑", "Back to editing")) { originalPreviewRequest = nil }
					}
					.frame(maxWidth: .infinity, maxHeight: .infinity)
					.background(ScanTheme.canvas.ignoresSafeArea())
				}
			}
			.onChange(of: access.generation) { _ in originalPreviewRequest = nil }
			.onChange(of: scan.capturesArray.count) { _ in originalPreviewRequest = nil; draft.originalPageIndex = 0 }
			.onChange(of: originalCapture?.id) { id in
				if id != originalPreviewRequest?.pageID { originalPreviewRequest = nil }
			}
			.onChange(of: originalCapture?.contentRevision) { revision in
				if revision != originalPreviewRequest?.contentRevision { originalPreviewRequest = nil }
			}
		}
	}

	private var hasCurrentAccess: Bool {
		presentation.isForegroundActive && (try? access.validate(grant, scans: [scan])) != nil && scan.scanCategory == .receipt
	}

	private var originalCapture: ScanCapture? {
		let pages = scan.capturesArray
		guard pages.indices.contains(draft.originalPageIndex) else { return nil }
		return pages[draft.originalPageIndex]
	}

	private var validAmount: Bool { draft.amount.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || ScanReceipts.decimal(fromInput: draft.amount) != nil }

	private func adoptSuggestions() {
		guard hasCurrentAccess else { return }
		let suggestion = ReceiptParser.suggestions(for: scan)
		draft.merchant = suggestion.merchant ?? ""
		draft.amount = suggestion.amountText ?? ""
		if let currency = suggestion.currency { draft.currency = currency }
		draft.hasDate = suggestion.date != nil
		if let date = suggestion.date { draft.receiptDate = date }
		errorMessage = L10n.t("识别建议已填入草稿；确认后才会保存。", "Recognition suggestions are in the draft and will be saved only when confirmed.")
	}

	private func confirm() {
		guard hasCurrentAccess else { return }
		guard validAmount else { errorMessage = L10n.t("金额格式无效或数值超出范围。", "The amount is invalid or out of range."); return }
		let trimmedAmount = draft.amount.trimmingCharacters(in: .whitespacesAndNewlines)
		let confirmation = ScanReceiptDraft(
			merchant: draft.merchant,
			date: draft.hasDate ? draft.receiptDate : nil,
			amount: trimmedAmount.isEmpty ? nil : ScanReceipts.decimal(fromInput: trimmedAmount),
			currency: draft.currency,
			reimbursed: draft.reimbursed,
			openedState: draft.confirmationBaseline
		)
		do {
			try ScanReceipts(access: access).confirm(confirmation, for: scan, grant: grant)
			onConfirm()
			onClose()
		}
		catch ScanExportError.stale {
			errorMessage = draft.rebase(onto: scan) ? nil : L10n.t("收据已变化，无法在这里保存；请关闭后重新打开。", "The receipt changed and cannot be saved here. Close this and reopen it.")
		}
		catch { errorMessage = L10n.t("保存收据失败。", "Could not save the receipt.") }
	}
}

private extension Calendar {
	func startOfMonth(for date: Date) -> Date { dateInterval(of: .month, for: date)?.start ?? date }
}
