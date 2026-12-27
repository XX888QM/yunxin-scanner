import CoreData

@MainActor
enum ScanPackageExportConsumer {
	@discardableResult
	static func cancel(_ batchID: UUID, state: inout ScanExportBatchState, service: ScanExportService) -> Bool {
		guard let obsolete = state.cancelConsumer(batchID) else { return false }
		service.releaseGroup(obsolete.artifacts)
		return true
	}
}

@MainActor
enum ScanPackageExportBuilder {
	static func prepare(
		package: ScanPackage,
		snapshot: ScanPackageExportSnapshot,
		sources: [Scan],
		identityRequests: [UUID: ScanIdentityConfirmedRequest],
		purpose: String,
		format: ScanPackageOutputFormat,
		grant: ScanAccessGrant,
		context: NSManagedObjectContext,
		exportService: ScanExportService,
		validate: @escaping @MainActor () throws -> Void
	) async throws -> ScanExportBatch {
		try validate()
		try ScanPackages.validate(snapshot, package: package, in: context)
		let appearances = package.itemsArray.flatMap { item in
			item.sourcesArray.compactMap { association -> (scan: Scan, label: String)? in
				guard let scan = association.scan, !scan.isDeleted, scan.deletedAt == nil, !scan.capturesArray.isEmpty else { return nil }
				return (scan, item.title ?? "")
			}
		}
		var artifactsByScan: [UUID: ScanExportArtifact] = [:]
		var childArtifacts: [ScanExportArtifact] = []
		var finalArtifact: ScanExportArtifact?
		var transferredToBatch = false
		defer {
			if !transferredToBatch {
				exportService.releaseGroup(childArtifacts + (finalArtifact.map { [$0] } ?? []))
			}
		}
		for scan in sources {
			guard let scanID = scan.id else { throw ScanPackageError.stale }
			let request: ScanExportRequest
			if scan.scanCategory == .identity {
				guard let confirmed = identityRequests[scanID] else { throw ScanPackageError.stale }
				guard confirmed.request.kind == .pdf,
					confirmed.request.identityLayout != nil,
					Set(confirmed.request.pages.map(\.scanID)) == [scanID] else { throw ScanExportError.invalidRequest }
				try ScanPackages.validateIdentityRequest(confirmed, in: context)
				request = confirmed.request
			} else {
				let pages: [ScanPageReference]
				do { pages = try ScanPageIdentityValidation.activeReferences(for: scan) }
				catch { throw ScanPackageError.stale }
				guard !pages.isEmpty else { continue }
				var options = ScanExportOptions()
				options.watermark = purpose
				request = ScanExportRequest(pages: pages, kind: .pdf, options: options, targetBytes: nil, redactions: [], displayName: "\(package.name ?? L10n.t("材料包", "Package"))-\(scan.title ?? L10n.t("扫描件", "Scan"))")
			}
			let artifact = try await exportService.prepare(request, grant: grant, context: context, validateMetadata: validate) { _, _ in }
			artifactsByScan[scanID] = artifact
			childArtifacts.append(artifact)
		}
		try validate()
		let orderedArtifacts = try appearances.map { appearance -> ScanExportArtifact in
			let scan = appearance.scan
			guard let scanID = scan.id, !scan.objectID.isTemporaryID,
				let artifact = artifactsByScan[scanID] else { throw ScanPackageError.stale }
			return artifact
		}
		guard !orderedArtifacts.isEmpty else { throw ScanExportError.invalidRequest }
		let missingItems = ScanPackages.missingRequiredItems(in: package)
		let incomplete = !missingItems.isEmpty
		let suffix = incomplete ? ScanPackageDefaults.incompleteSuffix(chinese: SettingsStore.shared.usesChinese) : ""
		let displayName = "\(package.name ?? L10n.t("材料包", "Package"))\(suffix)"
		let manifest = appearances.indices.map { String(format: "%03d-", $0 + 1) + ScanExportArchive.asciiLabel(appearances[$0].label, fallback: "document") + ".pdf" }
		let packageID = package.objectID
		let validateDelivery: @MainActor () throws -> Void = {
			try validate()
			let verification = try ScanExportService.verificationContext(for: context)
			guard let stored = try? verification.existingObject(with: packageID) as? ScanPackage else { throw ScanPackageError.stale }
			try ScanPackages.validate(snapshot, package: stored, in: verification)
		}
		let final: ScanExportArtifact
		if format == .pdf {
			final = try await exportService.prepareCombinedPDF(parts: orderedArtifacts, displayName: displayName, grant: grant, context: context, validateMetadata: validateDelivery)
		} else {
			let parts = zip(orderedArtifacts, manifest).map { (artifact: $0.0, names: [$0.1]) }
			final = try await exportService.prepareArchive(parts: parts, displayName: displayName, grant: grant, context: context, validateMetadata: validateDelivery)
		}
		finalArtifact = final
		try validateDelivery()
		let missingText = missingItems.map { $0.title ?? "" }.joined(separator: L10n.t("、", ", "))
		var summary = incomplete
			? L10n.t("未齐全：缺少 \(missingText)。文件按清单顺序生成。", "Incomplete: missing \(missingText). Files follow checklist order.")
			: L10n.t("\(package.name ?? "材料包") · \(orderedArtifacts.count) 份材料 · 用途：\(purpose)", "\(package.name ?? "Package") · \(L10n.count(orderedArtifacts.count, "document")) · Purpose: \(purpose)")
		let oversize = orderedArtifacts.filter { !$0.targetMet }.count
		if oversize > 0 {
			summary += L10n.t("\n有 \(oversize) 份材料超过各自的大小目标。", "\nDocuments over their individual size targets: \(oversize).")
		}
		let batch = ScanExportBatch(artifacts: [final], constituentPDFs: childArtifacts, manifest: manifest, summary: summary)
		transferredToBatch = true
		return batch
	}
}
