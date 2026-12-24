import CoreData
import ImageIO
import PDFKit
import QuickLook
import SwiftUI
import UIKit

struct ScanExportPreviewConfirmationState {
	private(set) var artifactID: UUID?
	private(set) var requiredPreviewIDs: Set<UUID> = []
	private(set) var renderedPreviewIDs: Set<UUID> = []
	private(set) var confirmedArtifactID: UUID?

	mutating func configure(artifactID: UUID, requiredPreviewIDs: Set<UUID>) {
		guard self.artifactID != artifactID || self.requiredPreviewIDs != requiredPreviewIDs else { return }
		self.artifactID = artifactID
		self.requiredPreviewIDs = requiredPreviewIDs
		renderedPreviewIDs = []
		confirmedArtifactID = nil
	}

	mutating func recordRenderedPreview(_ previewID: UUID, artifactID: UUID) {
		guard self.artifactID == artifactID, requiredPreviewIDs.contains(previewID) else { return }
		renderedPreviewIDs.insert(previewID)
	}

	func canConfirm(artifactID: UUID, requiredPreviewIDs: Set<UUID>) -> Bool {
		self.artifactID == artifactID && self.requiredPreviewIDs == requiredPreviewIDs
			&& !requiredPreviewIDs.isEmpty && requiredPreviewIDs.isSubset(of: renderedPreviewIDs)
	}

	mutating func confirm(artifactID: UUID, requiredPreviewIDs: Set<UUID>, validateArtifact: () -> Bool) -> Bool {
		guard canConfirm(artifactID: artifactID, requiredPreviewIDs: requiredPreviewIDs), validateArtifact() else { return false }
		confirmedArtifactID = artifactID
		return true
	}

	func isConfirmed(artifactID: UUID) -> Bool { confirmedArtifactID == artifactID }
}

@MainActor
struct ScanExportResultView: View {
	let artifacts: [ScanExportArtifact]
	let service: ScanExportService
	let grant: ScanAccessGrant
	let context: NSManagedObjectContext
	let manifest: [String]
	let summary: String?
	let targetMet: Bool
	let isEnabled: Bool
	let identityPreviewURLs: [URL]
	let privacyConfirmationArtifactID: UUID?
	let isPrivacyConfirmed: Bool
	let canConfirmPrivacy: Bool
	let privacyPreviewArtifacts: [ScanExportArtifact]
	let privacyReviewArtifacts: [ScanExportArtifact]
	let onConfirmPrivacy: (() -> Bool)?
	let onBegin: () -> Bool
	let onFinish: (String?) -> Void
	let onCancel: () -> Void
	let onSaveIdentityCopy: (() -> Void)?
	let onAcceptOversize: (() -> Void)?
	@State private var isConsuming = false
	@State private var showOverwriteConfirmation = false
	@State private var showQuickLook = false
	@State private var activeURLs: [URL] = []
	@State private var status: String?
	@State private var previewConfirmation = ScanExportPreviewConfirmationState()
	@State private var renderedImageKeys = Set<String>()

	private var urls: [URL] { artifacts.flatMap(\.urls) }
	private var requiredPreviewIDs: Set<UUID> { Set(privacyPreviewArtifacts.map(\.id)) }
	private var previewIdentity: String {
		"\(privacyConfirmationArtifactID?.uuidString ?? "none")|\(requiredPreviewIDs.map(\.uuidString).sorted().joined(separator: ","))"
	}
	private var hasReadyIdentityPreviews: Bool {
		guard let privacyConfirmationArtifactID else { return false }
		return previewConfirmation.canConfirm(artifactID: privacyConfirmationArtifactID, requiredPreviewIDs: requiredPreviewIDs)
	}
	private var isConfirmedForCurrentArtifact: Bool {
		guard let privacyConfirmationArtifactID else { return false }
		return isPrivacyConfirmed || previewConfirmation.isConfirmed(artifactID: privacyConfirmationArtifactID)
	}
	private var canUse: Bool {
		isEnabled && !isConsuming && !artifacts.isEmpty
			&& (!requiresIdentityConfirmation || (isConfirmedForCurrentArtifact && hasReadyIdentityPreviews))
	}
	private var requiresIdentityConfirmation: Bool { privacyConfirmationArtifactID != nil }

	var body: some View {
		VStack(alignment: .leading, spacing: 14) {
			VStack(alignment: .leading, spacing: 10) {
				Text(L10n.t("实际文件预览", "File preview"))
					.font(.system(size: 13, weight: .semibold)).foregroundColor(ScanTheme.muted)
				ForEach(Array(artifacts.enumerated()), id: \.element.id) { _, artifact in
					filePreview(artifact)
				}
				if let summary {
					Text(summary).font(.system(size: 14, weight: .medium)).foregroundColor(ScanTheme.ink)
						.accessibilityIdentifier(summary.localizedCaseInsensitiveContains("incomplete") || summary.contains("未齐全") ? "packages.incomplete.summary" : "export.summary")
				}
				if !targetMet {
					Label(L10n.t("文件仍超过大小目标", "The file is still over the size target"), systemImage: "exclamationmark.triangle")
						.foregroundColor(ScanTheme.gold)
					if let onAcceptOversize {
						Button(L10n.t("仍使用当前文件", "Use this file anyway"), action: onAcceptOversize)
							.buttonStyle(SettingsPressStyle()).disabled(isConsuming)
					}
				}
				if !manifest.isEmpty {
					Text(artifacts.contains(where: { $0.kind == .zip })
						? L10n.t("本次生成清单（ZIP 打包输入）", "Generated manifest (ZIP inputs)")
						: L10n.t("本次生成清单", "Generated manifest"))
						.font(.system(size: 13, weight: .semibold)).foregroundColor(ScanTheme.muted)
					ForEach(Array(manifest.enumerated()), id: \.offset) { _, name in
						Text(name).font(.system(size: 13, design: .monospaced)).foregroundColor(ScanTheme.ink)
					}
				}
				if !identityPreviewURLs.isEmpty {
					Text(L10n.t("将保存到扫描件库的图片", "Images saved to the scan library"))
						.font(.system(size: 13, weight: .semibold)).foregroundColor(ScanTheme.muted)
					ForEach(Array(identityPreviewURLs.enumerated()), id: \.element.path) { entry in
						ScanExportPagePreview(url: entry.element)
							.accessibilityIdentifier("identity.saved.image.\(entry.offset + 1)")
					}
				}
				if !privacyReviewArtifacts.isEmpty {
					Text(L10n.t("证件材料实际预览", "Identity document previews"))
						.font(.system(size: 13, weight: .semibold)).foregroundColor(ScanTheme.muted)
					ForEach(privacyReviewArtifacts, id: \.id) { artifact in
						Text(artifact.urls.first?.lastPathComponent ?? L10n.t("证件文件", "Identity document"))
							.font(.system(size: 13, weight: .medium)).foregroundColor(ScanTheme.muted)
						if let url = artifact.urls.first {
							ScanPDFPreview(url: url, expectedPageCount: artifact.pageCount) { ready in
								if ready { recordPreview(artifact.id) }
							}.frame(height: 420)
						}
					}
				}
			}
			.padding(16)
			.frame(maxWidth: .infinity, alignment: .leading)
			.background(ScanTheme.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
			.overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(ScanTheme.line, lineWidth: 1))

			if requiresIdentityConfirmation {
				VStack(alignment: .leading, spacing: 10) {
					Text(L10n.t("本次证件隐私确认", "Confirm this ID export"))
						.font(.system(size: 13, weight: .semibold)).foregroundColor(ScanTheme.muted)
					Text(L10n.t("自动识别可能漏掉证件信息。请核对上方实际文件预览后，再确认本次文件。", "Automatic detection may miss identity information. Review the actual file preview above before confirming this file."))
						.font(.system(size: 14)).foregroundColor(ScanTheme.muted)
					Button(isConfirmedForCurrentArtifact ? L10n.t("已确认本次文件", "File confirmed") : L10n.t("确认上方文件后导出", "Confirm the previewed file")) {
						guard canConfirmPrivacy, hasReadyIdentityPreviews,
						      let privacyConfirmationArtifactID,
						      let onConfirmPrivacy,
						      previewConfirmation.confirm(artifactID: privacyConfirmationArtifactID, requiredPreviewIDs: requiredPreviewIDs, validateArtifact: onConfirmPrivacy) else { return }
					}
					.buttonStyle(SettingsPressStyle())
					.disabled(!canConfirmPrivacy || !hasReadyIdentityPreviews || isConsuming)
					.accessibilityIdentifier("export.privacy.confirm")
					if !hasReadyIdentityPreviews {
						Text(L10n.t("实际文件预览尚未成功显示，确认暂不可用。", "The actual file preview has not rendered successfully yet."))
							.font(.system(size: 12)).foregroundColor(ScanTheme.gold)
							.accessibilityIdentifier("export.preview.confirmation.pending")
					}
				}
				.padding(16).frame(maxWidth: .infinity, alignment: .leading)
				.background(ScanTheme.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
				.overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(ScanTheme.line, lineWidth: 1))
			}

			VStack(alignment: .leading, spacing: 10) {
				Text(L10n.t("使用当前文件", "Use these files"))
					.font(.system(size: 13, weight: .semibold)).foregroundColor(ScanTheme.muted)
				Button(L10n.t("分享", "Share"), action: share).buttonStyle(SettingsPressStyle()).disabled(!canUse)
					.accessibilityIdentifier("export.share")
				if artifacts.contains(where: { $0.kind == .pdf || $0.kind == .jpeg }) {
					Button(L10n.t("打印", "Print"), action: printFiles).buttonStyle(SettingsPressStyle()).disabled(!canUse)
						.accessibilityIdentifier("export.print")
				}
				if artifacts.contains(where: { $0.kind == .jpeg }) {
					Button(L10n.t("保存到相册", "Save to Photos"), action: saveToPhotos).buttonStyle(SettingsPressStyle()).disabled(!canUse)
						.accessibilityIdentifier("export.savePhotos")
				}
				Button(folderTitle, action: requestFolderSave).buttonStyle(SettingsPressStyle()).disabled(!canUse)
					.accessibilityIdentifier("export.saveFolder")
				if let onSaveIdentityCopy {
					Button(L10n.t("保存用途副本到扫描件库", "Save identity copy to scans"), action: onSaveIdentityCopy)
						.buttonStyle(SettingsPressStyle()).disabled(!canUse).accessibilityIdentifier("identity.saveCopy")
				}
				if let status { Text(status).font(.system(size: 14, weight: .medium)).foregroundColor(ScanTheme.ink) }
			}
			.padding(16)
			.frame(maxWidth: .infinity, alignment: .leading)
			.background(ScanTheme.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
			.overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(ScanTheme.line, lineWidth: 1))
		}
		.confirmationDialog(L10n.t("覆盖同名文件？", "Replace files with the same name?"), isPresented: $showOverwriteConfirmation) {
			Button(L10n.t("覆盖并保存", "Replace and save"), role: .destructive) { saveToFolder(replacing: true) }
			Button(L10n.t("取消", "Cancel"), role: .cancel) { cancelConsumer() }
		} message: {
			Text(L10n.t("现有文件只有在新文件成功写入时才会替换。", "Existing files are replaced only after each new file is written successfully."))
		}
		.sheet(isPresented: $showQuickLook, onDismiss: finishQuickLook) {
			ScanExportQuickLook(urls: activeURLs)
		}
		.onChange(of: isEnabled) { enabled in
			if !enabled && showQuickLook { showQuickLook = false }
		}
		.onChange(of: previewIdentity) { _ in
			previewConfirmation = ScanExportPreviewConfirmationState()
			renderedImageKeys = []
		}
	}

	private var folderTitle: String {
		if let name = ScanFolderStore.resolvedURL()?.lastPathComponent, !name.isEmpty {
			return L10n.t("保存到「\(name)」", "Save to “\(name)”")
		}
		return L10n.t("先去设置选择文件夹", "Choose a folder in Settings first")
	}

	@ViewBuilder
	private func filePreview(_ artifact: ScanExportArtifact) -> some View {
		let format = artifact.kind == .text ? "TXT" : String(describing: artifact.kind).uppercased()
		HStack {
			Text(artifact.urls.first?.lastPathComponent ?? "")
				.accessibilityIdentifier("export.filename")
			Spacer()
			Text(ByteCountFormatter.string(fromByteCount: artifact.byteCount, countStyle: .file))
				.accessibilityIdentifier("export.actualSize")
		}
		.font(.system(size: 13, weight: .semibold)).foregroundColor(ScanTheme.muted)
		Text(artifact.kind == .pdf || artifact.kind == .jpeg
			? L10n.t("\(format) · \(artifact.pageCount) 页", "\(format) · \(L10n.count(artifact.pageCount, "page"))") : format)
			.font(.system(size: 13)).foregroundColor(ScanTheme.muted)
			.accessibilityIdentifier("export.formatAndPages")
		switch artifact.kind {
		case .pdf:
			if let url = artifact.urls.first {
				ScanPDFPreview(url: url, expectedPageCount: artifact.pageCount) { ready in
					if ready { recordPreview(artifact.id) }
				}.frame(height: 420)
			}
		case .jpeg:
			ForEach(Array(artifact.urls.enumerated()), id: \.element.path) { index, url in
				ScanExportPagePreview(url: url) {
					guard requiresIdentityConfirmation, let privacyConfirmationArtifactID else { return }
					renderedImageKeys.insert("\(artifact.id.uuidString):\(index)")
					let expected = Set(artifact.urls.indices.map { "\(artifact.id.uuidString):\($0)" })
					if expected.isSubset(of: renderedImageKeys) { recordPreview(artifact.id, finalArtifactID: privacyConfirmationArtifactID) }
				}
			}
		case .text, .csv:
			if let url = artifact.urls.first, let text = try? String(contentsOf: url, encoding: .utf8) {
				Text(text).font(.system(.body, design: .monospaced)).foregroundColor(ScanTheme.ink).textSelection(.disabled)
					.modifier(ScanExportVisibleRenderProbe { visible in
						if requiresIdentityConfirmation && visible { recordPreview(artifact.id) }
					})
				Button(L10n.t("复制安全文字", "Copy safe text")) { copySafeText(from: artifact) }
					.buttonStyle(SettingsPressStyle()).disabled(!canUse)
					.accessibilityIdentifier("export.copySafeText")
			}
		case .zip:
			if let url = artifact.urls.first {
				Text(L10n.t("这是实际 ZIP 文件；下方清单是本次生成输入，不是从 ZIP 解包读取的条目。", "This is the actual ZIP file. The manifest below lists inputs and was not read back from the archive."))
					.font(.system(size: 13)).foregroundColor(ScanTheme.muted)
				Button(L10n.t("打开 ZIP 文件", "Open ZIP file")) {
					guard beginConsumer() else { return }
					activeURLs = [url]
					showQuickLook = true
				}
					.buttonStyle(SettingsPressStyle()).disabled(!canUse)
			}
		}
	}

	private func recordPreview(_ previewID: UUID, finalArtifactID: UUID? = nil) {
		guard let artifactID = finalArtifactID ?? privacyConfirmationArtifactID else { return }
		previewConfirmation.configure(artifactID: artifactID, requiredPreviewIDs: requiredPreviewIDs)
		previewConfirmation.recordRenderedPreview(previewID, artifactID: artifactID)
	}

	private func validateAll() -> Bool {
		do {
			for artifact in artifacts { try service.validate(artifact, grant: grant, context: context) }
			return true
		} catch {
			status = L10n.t("文件、来源或访问授权已变化，请重新生成。", "A file, source, or access grant changed. Prepare the export again.")
			return false
		}
	}

	private func beginConsumer() -> Bool {
		guard canUse else { return false }
		guard validateAll() else { return false }
		guard onBegin() else { return false }
		isConsuming = true
		status = nil
		return true
	}

	private func copySafeText(from artifact: ScanExportArtifact) {
		guard artifact.kind == .text || artifact.kind == .csv,
		      let url = artifact.urls.first,
		      beginConsumer() else { return }
		guard validateAll(), let text = try? String(contentsOf: url, encoding: .utf8), validateAll() else {
			cancelConsumer()
			return
		}
		UIPasteboard.general.string = text
		finishConsumer(L10n.t("已复制本次核验的安全文字。", "Copied the validated safe text."))
	}

	private func finishConsumer(_ message: String?) {
		guard isConsuming else { return }
		isConsuming = false
		onFinish(message)
	}

	private func cancelConsumer() {
		guard isConsuming else { return }
		isConsuming = false
		onCancel()
	}

	private func keepAfterCancel(_ message: String) {
		guard isConsuming else { return }
		cancelConsumer()
		status = message
	}

	private func finishQuickLook() {
		guard isConsuming else { return }
		finishConsumer(nil)
	}

	private func share() {
		guard beginConsumer() else { return }
		let controller = UIActivityViewController(activityItems: urls, applicationActivities: nil)
		controller.completionWithItemsHandler = { _, completed, _, error in
			Task { @MainActor in
				if let error { finishConsumer(error.localizedDescription) }
				else if !completed { keepAfterCancel(L10n.t("已取消分享。", "Sharing was cancelled.")) }
				else { finishConsumer(nil) }
			}
		}
		let presented = SharePresenter.present(controller)
		if !presented { finishConsumer(L10n.t("无法打开系统分享面板。", "Could not open the system share sheet.")) }
	}

	private func printFiles() {
		guard beginConsumer() else { return }
		ScanPrinter.print(urls: urls) { success in
			Task { @MainActor in
				if success { finishConsumer(L10n.t("打印任务已完成。", "Print job completed.")) }
				else { keepAfterCancel(L10n.t("打印已取消或失败。", "Printing was cancelled or failed.")) }
			}
		}
	}

	private func saveToPhotos() {
		guard beginConsumer() else { return }
		ScanPhotoLibrary.save(urls, canCommit: validateAll) { success in
			Task { @MainActor in finishConsumer(success ? L10n.t("已保存图片到相册。", "Images saved to Photos.") : L10n.t("没能保存到相册；文件或访问授权可能已变化。", "Could not save the images; files or access may have changed.")) }
		}
	}

	private func requestFolderSave() {
		guard beginConsumer() else { return }
		guard ScanFolderStore.resolvedURL() != nil else { cancelConsumer(); status = L10n.t("还没选定文件夹，去设置里选一个。", "Choose a folder in Settings first."); return }
		guard let existing = ScanFolderStore.existingDestinations(for: urls) else { cancelConsumer(); status = L10n.t("无法访问目标文件夹。", "The destination folder is unavailable."); return }
		if existing.isEmpty { saveToFolder(replacing: false) } else { showOverwriteConfirmation = true }
	}

	private func saveToFolder(replacing: Bool) {
		guard isConsuming, validateAll(), let existing = ScanFolderStore.existingDestinations(for: urls) else { cancelConsumer(); return }
		guard replacing || existing.isEmpty else { showOverwriteConfirmation = true; return }
		var succeeded: [URL] = []; var failed: [URL] = []
		for url in urls {
			if validateAll(), ScanFolderStore.save(url, replacingExisting: replacing) { succeeded.append(url) } else { failed.append(url) }
		}
		let folder = ScanFolderStore.resolvedURL()?.lastPathComponent ?? ""
		let message = failed.isEmpty
			? L10n.t("已保存到「\(folder)」。", "Saved to “\(folder)”.")
			: L10n.t("已保存 \(succeeded.count)/\(urls.count) 个文件；失败：\(failed.map(\.lastPathComponent).joined(separator: "、"))。", "Saved \(succeeded.count)/\(urls.count) files; failed: \(failed.map(\.lastPathComponent).joined(separator: ", ")).")
		finishConsumer(message)
	}
}

private struct ScanExportVisibleFrameKey: PreferenceKey {
	static let defaultValue = CGRect.zero
	static func reduce(value: inout CGRect, nextValue: () -> CGRect) { value = nextValue() }
}

enum ScanExportThumbnail {
	static func image(at url: URL, maxPixelSize: Int) -> UIImage? {
		guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
		      let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, [
			kCGImageSourceCreateThumbnailFromImageAlways: true,
			kCGImageSourceCreateThumbnailWithTransform: true,
			kCGImageSourceThumbnailMaxPixelSize: max(1, maxPixelSize),
			kCGImageSourceShouldCacheImmediately: true
		      ] as CFDictionary) else { return nil }
		return UIImage(cgImage: thumbnail)
	}
}

private struct ScanExportPagePreview: View {
	let url: URL
	var onRendered: (() -> Void)?
	@State private var image: UIImage?
	@State private var aspectRatio: CGFloat = 210.0 / 297.0
	@State private var isNear = false
	@State private var isVisible = false

	var body: some View {
		ZStack {
			if let image { Image(uiImage: image).resizable().scaledToFit() }
			else { Color.clear.aspectRatio(aspectRatio, contentMode: .fit) }
		}
		.background(GeometryReader { proxy in
			Color.clear.preference(key: ScanExportVisibleFrameKey.self, value: proxy.frame(in: .global))
		})
		.onPreferenceChange(ScanExportVisibleFrameKey.self) { frame in
			let screen = UIScreen.main.bounds
			let sized = frame.width > 0 && frame.height > 0
			let visible = sized && frame.intersects(screen)
			isVisible = visible
			isNear = sized && frame.intersects(screen.insetBy(dx: 0, dy: -screen.height))
			if visible, image != nil { onRendered?() }
		}
		.task(id: isNear) {
			guard isNear else { image = nil; return }
			guard image == nil else { return }
			let source = url
			let limit = Int(min(UIScreen.main.bounds.width, 800) * UIScreen.main.scale * 1.5)
			let loaded = await Task.detached(priority: .userInitiated) { ScanExportThumbnail.image(at: source, maxPixelSize: limit) }.value
			guard !Task.isCancelled, let loaded else { return }
			if loaded.size.width > 0, loaded.size.height > 0 { aspectRatio = loaded.size.width / loaded.size.height }
			image = loaded
			if isVisible { onRendered?() }
		}
		.accessibilityElement(children: .ignore)
		.accessibilityLabel(url.lastPathComponent)
		.accessibilityAddTraits(.isImage)
	}
}

private struct ScanExportVisibleRenderProbe: ViewModifier {
	let onReadinessChanged: (Bool) -> Void

	func body(content: Content) -> some View {
		content
			.background(GeometryReader { proxy in
				Color.clear.preference(key: ScanExportVisibleFrameKey.self, value: proxy.frame(in: .global))
			})
			.onPreferenceChange(ScanExportVisibleFrameKey.self) { frame in
				let visible = frame.width > 0 && frame.height > 0 && frame.intersects(UIScreen.main.bounds)
				if visible { onReadinessChanged(true) }
			}
	}
}
