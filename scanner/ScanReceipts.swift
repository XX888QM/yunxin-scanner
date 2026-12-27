import CoreData
import Foundation

extension Scan {
	func invalidateReceiptConfirmation() {
		guard receiptConfirmedAt != nil else { return }
		receiptConfirmedAt = nil
		reimbursementRaw = "pending"
	}

	func setReceiptDate(_ date: Date?, calendar: Calendar = .current) {
		if let date, let milliseconds = Int64(exactly: (date.timeIntervalSince1970 * 1000).rounded()) {
			let day = ScanReceipts.dateString(date, calendar: calendar)
			if day == ScanReceipts.matchedDay(receiptDay, date: receiptDate), receiptDisplayDate(calendar: calendar) == date { return }
			receiptDay = "\(day)@\(milliseconds)"
		} else {
			receiptDay = nil
		}
		receiptDate = date
	}

	func receiptDisplayDate(calendar: Calendar = .current) -> Date? {
		ScanReceipts.displayDate(receiptDate, day: ScanReceipts.matchedDay(receiptDay, date: receiptDate), calendar: calendar)
	}
}

struct ScanReceiptDraft {
	var merchant: String
	var date: Date?
	var amount: Decimal?
	var currency: String
	var reimbursed: Bool
	var openedState: ScanReceiptConfirmationBaseline? = nil
	var calendar: Calendar = .current
}

struct ScanReceiptConfirmationBaseline: Equatable {
	struct OriginalPage: Equatable {
		let objectID: NSManagedObjectID
		let id: UUID?
		let imageRevision: Int32

		init(_ page: ScanCapture) {
			objectID = page.objectID
			id = page.id
			imageRevision = page.imageRevision
		}
	}

	let id: UUID
	let locked: Bool
	let wasConfirmed: Bool
	let merchant: String?
	let amountText: String?
	let date: Date?
	let storedDay: String?
	var day: String? { ScanReceipts.matchedDay(storedDay, date: date) }
	let currency: String?
	let confirmedAt: Date?
	let reimbursement: String?
	var originalPages: [OriginalPage]? = nil

	func matchesOriginalPages(of scan: Scan) -> Bool {
		guard let originalPages else { return true }
		return scan.capturesArray.map(OriginalPage.init) == originalPages
	}

	func isStillCurrent(_ current: ScanReceiptConfirmationBaseline) -> Bool {
		guard wasConfirmed || current.wasConfirmed else {
			return id == current.id && locked == current.locked && originalPages == current.originalPages
		}
		return self == current
	}
}

struct ScanReceiptBusinessSnapshot: Equatable {
	struct Page: Equatable { let id: UUID; let order: Int32; let revision: Int64 }
	struct Receipt: Equatable {
		let id: UUID
		let merchant: String?
		let amountText: String?
		let date: Date?
		let day: String?
		let currency: String?
		let confirmedAt: Date?
		let reimbursement: String?
		let title: String?
		let categoryRaw: String?
		let watermark: String?
		let pages: [Page]
	}
	let orderedIDs: [UUID]
	let receipts: [Receipt]
}

@MainActor
final class ScanReceipts {
	private let access: ScanAccessSession
	init() { access = .shared }
	init(access: ScanAccessSession) { self.access = access }

	func confirmationBaseline(for scan: Scan, includeOriginalPages: Bool = false) throws -> ScanReceiptConfirmationBaseline {
		guard let id = scan.id, scan.scanCategory == .receipt, !scan.isDeleted, scan.deletedAt == nil else { throw ScanExportError.unavailablePage }
		return ScanReceiptConfirmationBaseline(id: id, locked: scan.locked, wasConfirmed: scan.receiptConfirmedAt != nil, merchant: scan.merchant, amountText: scan.amountText, date: scan.receiptDate, storedDay: scan.receiptDay, currency: scan.receiptCurrency, confirmedAt: scan.receiptConfirmedAt, reimbursement: scan.reimbursementRaw, originalPages: includeOriginalPages ? scan.capturesArray.map(ScanReceiptConfirmationBaseline.OriginalPage.init) : nil)
	}

	func confirm(_ draft: ScanReceiptDraft, for scan: Scan, grant: ScanAccessGrant) throws {
		try confirm(draft, for: scan, baseline: draft.openedState ?? confirmationBaseline(for: scan), grant: grant)
	}

	func confirm(_ draft: ScanReceiptDraft, for scan: Scan, baseline: ScanReceiptConfirmationBaseline, grant: ScanAccessGrant) throws {
		try access.validate(grant, scans: [scan])
		guard !scan.objectID.isTemporaryID, let scanID = scan.id, scanID == baseline.id,
			let coordinator = scan.managedObjectContext?.persistentStoreCoordinator else { throw ScanExportError.unavailablePage }
		guard baseline.matchesOriginalPages(of: scan) else { throw ScanExportError.stale }
		let amountText = try Self.amountText(draft.amount)
		let merchant = draft.merchant.trimmingCharacters(in: .whitespacesAndNewlines)
		let currency = draft.currency.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
		let reimbursement = draft.reimbursed ? "reimbursed" : "pending"
		let objectID = scan.objectID
		let contexts = scan.managedObjectContext.map { [$0] } ?? []
		try ScanPageTransaction.perform(coordinator: coordinator, mergingInto: contexts) { context in
			guard let local = try? context.existingObject(with: objectID) as? Scan,
				local.id == scanID, !local.isDeleted, local.deletedAt == nil, local.locked == baseline.locked,
				local.scanCategory == .receipt, baseline.matchesOriginalPages(of: local) else { throw ScanExportError.stale }
			if baseline.wasConfirmed {
				guard local.receiptConfirmedAt == baseline.confirmedAt, local.merchant == baseline.merchant,
					local.amountText == baseline.amountText, local.receiptDate == baseline.date, local.receiptDay == baseline.storedDay,
					local.receiptCurrency == baseline.currency, local.reimbursementRaw == baseline.reimbursement else { throw ScanExportError.stale }
			} else {
				guard local.receiptConfirmedAt == nil else { throw ScanExportError.stale }
			}
			local.merchant = merchant.isEmpty ? nil : merchant
			local.amountText = amountText
			local.setReceiptDate(draft.date, calendar: draft.calendar)
			local.receiptCurrency = currency.isEmpty ? nil : currency
			local.reimbursementRaw = reimbursement
			local.receiptConfirmedAt = Date()
			local.lastUpdate = Date()
			local.title = ReceiptParser.suggestedTitle(for: local)
		}
	}

	func setReimbursed(_ reimbursed: Bool, for scan: Scan, grant: ScanAccessGrant) throws {
		try access.validate(grant, scans: [scan])
		guard scan.scanCategory == .receipt, !scan.objectID.isTemporaryID,
			scan.receiptConfirmedAt != nil,
			let coordinator = scan.managedObjectContext?.persistentStoreCoordinator else { throw ScanExportError.invalidRequest }
		guard let expectedID = scan.id else { throw ScanExportError.unavailablePage }
		let objectID = scan.objectID
		let expectedLocked = scan.locked
		let contexts = scan.managedObjectContext.map { [$0] } ?? []
		try ScanPageTransaction.perform(coordinator: coordinator, mergingInto: contexts) { context in
			guard let local = try? context.existingObject(with: objectID) as? Scan,
				local.id == expectedID, !local.isDeleted, local.deletedAt == nil, local.locked == expectedLocked,
				local.receiptConfirmedAt != nil, local.scanCategory == .receipt else { throw ScanExportError.stale }
			local.reimbursementRaw = reimbursed ? "reimbursed" : "pending"
			local.lastUpdate = Date()
		}
	}

	func totals(scans: [Scan], month: Date, calendar: Calendar, grant: ScanAccessGrant) throws -> [String: Decimal] {
		try validate(scans, grant: grant)
		var result: [String: Decimal] = [:]
		for scan in Self.monthItems(scans: scans, month: month, calendar: calendar) where scan.receiptConfirmedAt != nil {
			guard let currency = Self.trimmed(scan.receiptCurrency), !currency.isEmpty,
				let amount = Self.decimal(from: scan.amountText) else { continue }
			result[currency.uppercased(), default: .zero] += amount
		}
		return result
	}

	func unknownDateItems(scans: [Scan], month: Date, calendar: Calendar, grant: ScanAccessGrant) throws -> [Scan] {
		try validate(scans, grant: grant)
		return scans.filter { $0.scanCategory == .receipt && $0.receiptDate == nil }
			.sorted { ($0.id?.uuidString ?? "") < ($1.id?.uuidString ?? "") }
	}

	func csv(scans: [Scan], month: Date, calendar: Calendar, grant: ScanAccessGrant) throws -> Data {
		try csv(scans: scans, month: month, calendar: calendar, grant: grant, selectedIDs: nil)
	}

	private func csv(scans: [Scan], month: Date, calendar: Calendar, grant: ScanAccessGrant, selectedIDs: Set<UUID>?) throws -> Data {
		try validate(scans, grant: grant)
		let rows = Self.monthItems(scans: scans, month: month, calendar: calendar).filter {
			$0.receiptConfirmedAt != nil && (selectedIDs == nil || $0.id.map { selectedIDs!.contains($0) } == true)
		}
		var lines = [[L10n.t("商户", "Merchant"), L10n.t("日期", "Date"), L10n.t("金额", "Amount"), L10n.t("币种", "Currency"), L10n.t("报销状态", "Reimbursement status"), L10n.t("对应票据 PDF", "Receipt PDF")]]
		for (index, scan) in rows.enumerated() {
			let pdfName = scan.capturesArray.contains(where: { $0.deletedAt == nil }) ? Self.pdfMemberName(index + 1) : ""
			lines.append([
				Self.csvCell(scan.merchant ?? ""),
				scan.receiptDisplayDate(calendar: calendar).map { Self.dateString($0, calendar: calendar) } ?? "",
				Self.decimal(from: scan.amountText).map { NSDecimalNumber(decimal: $0).stringValue } ?? "",
				Self.csvCell(Self.trimmed(scan.receiptCurrency)?.uppercased() ?? ""),
				(scan.reimbursementRaw == "reimbursed") ? L10n.t("已报销", "Reimbursed") : L10n.t("待报销", "Pending reimbursement"),
				pdfName
			])
		}
		let text = lines.map { $0.map(Self.csvField).joined(separator: ",") }.joined(separator: "\r\n") + "\r\n"
		// Excel 直接打开 CSV 时，用 UTF-8 BOM 标识中文内容。
		return Data(("\u{FEFF}" + text).utf8)
	}

	func prepareExport(scans: [Scan], month: Date, calendar: Calendar, grant: ScanAccessGrant, context: NSManagedObjectContext, service: ScanExportService, selectedIDs: Set<UUID>? = nil, progress: @escaping (Int, Int) -> Void = { _, _ in }) async throws -> ScanExportBatch {
		let snapshot = try businessSnapshot(scans: scans, grant: grant)
		let validateMetadata = Self.validator(for: snapshot, in: context)
		let csvData = try csv(scans: scans, month: month, calendar: calendar, grant: grant, selectedIDs: selectedIDs)
		let monthly = Self.monthItems(scans: scans, month: month, calendar: calendar)
		let included = monthly.filter { scan in
			scan.receiptConfirmedAt != nil && (selectedIDs == nil || scan.id.map { selectedIDs!.contains($0) } == true)
		}
		let unknownDates = scans.filter { $0.scanCategory == .receipt && $0.receiptDate == nil }
		let summary = Self.exportSummary(included: included, allMonthly: monthly, unknownDates: unknownDates)
		let allPages = snapshot.receipts.flatMap { receipt in
			receipt.pages.map { ScanPageReference(scanID: receipt.id, pageID: $0.id) }
		}
		let sourceIDs = snapshot.orderedIDs
		let monthName = Self.monthName(month, calendar: calendar)
		let csvMemberName = "\(monthName)-receipts.csv"
		let csvArtifact = try service.prepareCSV(data: csvData, displayName: "\(monthName)-receipts", scanIDs: sourceIDs, pages: allPages, grant: grant, context: context, validateMetadata: validateMetadata)
		var generated = [csvArtifact]
		var constituentPDFs: [ScanExportArtifact] = []
		var parts: [(artifact: ScanExportArtifact, names: [String])] = [(csvArtifact, [csvMemberName])]
		var manifest = [csvMemberName]
		let renderable = included.filter { !$0.capturesArray.isEmpty }
		let total = renderable.count
		do {
			for (index, scan) in included.enumerated() {
				try validateMetadata()
				let pages = try ScanPageIdentityValidation.activeReferences(for: scan)
				guard !pages.isEmpty else { continue }
				let request = ScanExportRequest(pages: pages, kind: .pdf, options: ScanExportOptions(), targetBytes: nil, redactions: [], displayName: Self.pdfMemberName(index + 1).replacingOccurrences(of: ".pdf", with: ""))
				let artifact = try await service.prepare(request, grant: grant, context: context, validateMetadata: validateMetadata) { done, _ in progress(done, max(total, 1)) }
				generated.append(artifact)
				constituentPDFs.append(artifact)
				try validateMetadata()
				try service.validate(artifact, grant: grant, context: context)
				let name = Self.pdfMemberName(index + 1)
				parts.append((artifact, [name])); manifest.append(name)
			}
			guard !manifest.isEmpty else { throw ScanExportError.invalidRequest }
			if parts.count > 1 {
				try validateMetadata()
				let archive = try await service.prepareArchive(parts: parts, displayName: L10n.t("\(monthName)-收据", "\(monthName)-receipts"), grant: grant, context: context, validateMetadata: validateMetadata)
				generated.append(archive)
				return ScanExportBatch(artifacts: [csvArtifact, archive], constituentPDFs: constituentPDFs, manifest: manifest, summary: summary)
			}
			return ScanExportBatch(artifacts: [csvArtifact], constituentPDFs: constituentPDFs, manifest: manifest, summary: summary)
		} catch {
			service.releaseGroup(generated)
			throw error
		}
	}

	func monthlyItems(scans: [Scan], month: Date, calendar: Calendar, grant: ScanAccessGrant) throws -> [Scan] {
		try validate(scans, grant: grant)
		return Self.monthItems(scans: scans, month: month, calendar: calendar)
	}

	func businessSnapshot(scans: [Scan], grant: ScanAccessGrant) throws -> ScanReceiptBusinessSnapshot {
		try validate(scans, grant: grant)
		let ids = scans.compactMap(\.id)
		guard ids.count == scans.count, Set(ids).count == ids.count else { throw ScanExportError.invalidRequest }
		let receipts = try scans.map(Self.receiptSnapshot)
		return ScanReceiptBusinessSnapshot(orderedIDs: ids, receipts: receipts)
	}

	private static func receiptSnapshot(_ scan: Scan) throws -> ScanReceiptBusinessSnapshot.Receipt {
		guard let id = scan.id, let references = try? ScanPageIdentityValidation.activeReferences(for: scan) else { throw ScanExportError.stale }
		let pages = zip(scan.capturesArray, references).map { pair in
			ScanReceiptBusinessSnapshot.Page(id: pair.1.pageID, order: pair.0.order, revision: Int64(pair.0.contentRevision))
		}
		return ScanReceiptBusinessSnapshot.Receipt(id: id, merchant: scan.merchant, amountText: scan.amountText, date: scan.receiptDate, day: scan.receiptDay, currency: scan.receiptCurrency, confirmedAt: scan.receiptConfirmedAt, reimbursement: scan.reimbursementRaw, title: scan.title, categoryRaw: scan.categoryRaw, watermark: scan.watermarkText, pages: pages)
	}

	static func validator(for snapshot: ScanReceiptBusinessSnapshot, in context: NSManagedObjectContext) -> @MainActor () throws -> Void {
		{ try Self.validate(snapshot, in: context) }
	}

	static func validate(_ snapshot: ScanReceiptBusinessSnapshot, in context: NSManagedObjectContext) throws {
		guard snapshot.orderedIDs == snapshot.receipts.map(\.id), Set(snapshot.orderedIDs).count == snapshot.orderedIDs.count else { throw ScanExportError.stale }
		try validateMetadata(snapshot, in: context)
		try validateMetadata(snapshot, in: ScanExportService.verificationContext(for: context))
	}

	private static func validateMetadata(_ snapshot: ScanReceiptBusinessSnapshot, in context: NSManagedObjectContext) throws {
		for expected in snapshot.receipts {
			guard let scan = try? ScanPageIdentityValidation.uniqueScan(with: expected.id, in: context),
				scan.deletedAt == nil, try receiptSnapshot(scan) == expected else { throw ScanExportError.stale }
		}
	}

	private func validate(_ scans: [Scan], grant: ScanAccessGrant) throws {
		guard !scans.isEmpty, scans.allSatisfy({ $0.scanCategory == .receipt }) else { throw ScanExportError.invalidRequest }
		try access.validate(grant, scans: scans)
		for scan in scans {
			do { _ = try ScanPageIdentityValidation.activeReferences(for: scan) }
			catch { throw ScanExportError.stale }
		}
	}

	static func decimal(from value: String?) -> Decimal? {
		ReceiptAmount.parse(value)?.decimal
	}

	static func decimal(fromInput value: String, decimalSeparator: String? = Locale.current.decimalSeparator) -> Decimal? {
		let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
		guard decimalSeparator == ",", !text.contains("."), text.filter({ $0 == "," }).count == 1 else { return decimal(from: text) }
		return decimal(from: text.replacingOccurrences(of: ",", with: "."))
	}

	static func draftCurrency(_ stored: String?, detected: String? = nil, locale: Locale = .current) -> String {
		let value = trimmed(stored) ?? ""
		return value.isEmpty ? (detected ?? locale.currency?.identifier ?? "CNY") : value
	}

	static func missingCurrencyCount(in scans: [Scan]) -> Int {
		scans.filter { $0.receiptConfirmedAt != nil && decimal(from: $0.amountText) != nil && (trimmed($0.receiptCurrency) ?? "").isEmpty }.count
	}

	static func monthItems(scans: [Scan], month: Date, calendar: Calendar) -> [Scan] {
		guard let interval = calendar.dateInterval(of: .month, for: month) else { return [] }
		return scans.compactMap { scan -> (scan: Scan, date: Date)? in
			guard scan.scanCategory == .receipt, let date = scan.receiptDisplayDate(calendar: calendar),
				date >= interval.start, date < interval.end else { return nil }
			return (scan, date)
		}.sorted {
			if $0.date != $1.date { return $0.date < $1.date }
			return ($0.scan.id?.uuidString ?? "") < ($1.scan.id?.uuidString ?? "")
		}.map(\.scan)
	}

	private static func pageOrder(_ lhs: ScanCapture, _ rhs: ScanCapture) -> Bool {
		lhs.order == rhs.order ? (lhs.id?.uuidString ?? "") < (rhs.id?.uuidString ?? "") : lhs.order < rhs.order
	}

	private static func monthName(_ month: Date, calendar: Calendar) -> String {
		let components = calendar.dateComponents([.year, .month], from: month)
		return String(format: "%04d-%02d", components.year ?? 0, components.month ?? 0)
	}

	static func pdfMemberName(_ index: Int) -> String { String(format: "%03d-receipt.pdf", index) }

	private static func displayMerchant(_ scan: Scan) -> String {
		let merchant = scan.merchant?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
		return merchant.isEmpty ? L10n.t("未填写商户", "Merchant not entered") : merchant
	}

	private static func exportSummary(included: [Scan], allMonthly: [Scan], unknownDates: [Scan]) -> String {
		let includedIDs = Set(included.compactMap(\.id))
		let includedLines = included.enumerated().map { index, scan in
			let label = displayMerchant(scan)
			var missing: [String] = []
			if scan.merchant?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false { missing.append(L10n.t("商户", "merchant")) }
			if decimal(from: scan.amountText) == nil { missing.append(L10n.t("金额", "amount")) }
			if trimmed(scan.receiptCurrency)?.isEmpty != false { missing.append(L10n.t("币种", "currency")) }
			if scan.capturesArray.allSatisfy({ $0.deletedAt != nil }) { missing.append(L10n.t("扫描页", "scan page")) }
			let detail = missing.isEmpty ? L10n.t("字段完整", "fields complete") : L10n.t("缺少：\(missing.joined(separator: "、"))", "Missing: \(missing.joined(separator: ", "))")
			let filename = scan.capturesArray.contains(where: { $0.deletedAt == nil }) ? pdfMemberName(index + 1) : ""
			return "• \(filename.isEmpty ? label : "\(filename) · \(label)") — \(detail)"
		}
		let excludedLines = allMonthly.filter { scan in scan.id.map { !includedIDs.contains($0) } ?? true }.map { scan in
			let label = displayMerchant(scan)
			let reason = scan.receiptConfirmedAt == nil ? L10n.t("待确认", "not confirmed") : L10n.t("本次未选", "not selected")
			return "• \(label) — \(reason)"
		} + unknownDates.map { "• \(displayMerchant($0)) — \(L10n.t("日期未知，未归入本月", "unknown date; excluded from this month"))" }
		return ([L10n.t("包含：", "Included:" )] + (includedLines.isEmpty ? [L10n.t("• 无", "• None")] : includedLines)
			+ [L10n.t("排除：", "Excluded:")] + (excludedLines.isEmpty ? [L10n.t("• 无", "• None")] : excludedLines)).joined(separator: "\n")
	}

	static func amountText(_ amount: Decimal?) throws -> String? {
		guard let amount else { return nil }
		let number = NSDecimalNumber(decimal: amount)
		guard number.compare(NSDecimalNumber.notANumber) != .orderedSame else { throw ScanExportError.invalidRequest }
		return number.stringValue
	}

	static func csvField(_ value: String) -> String {
		let escaped = value.replacingOccurrences(of: "\"", with: "\"\"")
		guard escaped.contains(",") || escaped.contains("\"") || escaped.contains("\n") || escaped.contains("\r") else { return escaped }
		return "\"\(escaped)\""
	}

	static func csvCell(_ value: String) -> String {
		let firstMeaningful = value.unicodeScalars.first { !CharacterSet.whitespacesAndNewlines.union(.controlCharacters).contains($0) }
		guard let scalar = firstMeaningful, "=+-@".unicodeScalars.contains(scalar) else { return value }
		return "'" + value
	}

	nonisolated static func dateString(_ date: Date, calendar: Calendar) -> String {
		Date.ISO8601FormatStyle(timeZone: calendar.timeZone).year().month().day().format(date)
	}

	nonisolated static func matchedDay(_ value: String?, date: Date?) -> String? {
		guard let value, let date, let separator = value.firstIndex(of: "@"),
			let milliseconds = Int64(value[value.index(after: separator)...]),
			abs(date.timeIntervalSince1970 * 1000 - Double(milliseconds)) <= 1 else { return nil }
		return String(value[..<separator])
	}

	nonisolated static func displayDate(_ date: Date?, day: String?, calendar: Calendar) -> Date? {
		guard let date, let day, dateString(date, calendar: calendar) != day else { return date }
		let utc = Date.ISO8601FormatStyle().year().month().day()
		guard let start = try? utc.parse(day), utc.format(start) == day,
			date >= start.addingTimeInterval(-14 * 3600),
			date < start.addingTimeInterval((24 + 12) * 3600) else { return date }
		var gregorian = Calendar(identifier: .gregorian)
		gregorian.timeZone = .gmt
		let components = gregorian.dateComponents([.year, .month, .day], from: start)
		gregorian.timeZone = calendar.timeZone
		return gregorian.date(from: components) ?? date
	}

	private static func trimmed(_ value: String?) -> String? {
		value?.trimmingCharacters(in: .whitespacesAndNewlines)
	}
}
