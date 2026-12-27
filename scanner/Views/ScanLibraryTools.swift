import SwiftUI
import CoreData

struct ScanLibraryTextDraft<Value: Equatable> {
	private let original: Value
	let text: String

	init?(_ text: String, saved: Value, displayed: String, previous: Self?) {
		guard text != displayed else { return nil }
		original = previous?.original ?? saved
		self.text = text
	}

	func validated(against saved: Value) -> String? {
		original == saved ? text : nil
	}
}

struct ScanLibraryToolsView: View {
	@Environment(\.managedObjectContext) private var context
	@FetchRequest(librarySort: [NSSortDescriptor(key: "pinned", ascending: false), NSSortDescriptor(key: "createdAt", ascending: true), NSSortDescriptor(key: "id", ascending: true)]) private var folders: FetchedResults<ScanFolder>
	@FetchRequest(librarySort: [NSSortDescriptor(key: "title", ascending: true)], predicate: NSPredicate(format: "deletedAt == nil")) private var scans: FetchedResults<Scan>
	@Environment(\.dismiss) private var dismiss
	@ObservedObject private var accessSession = ScanAccessSession.shared
	@Binding var selectedFolderID: UUID?
	@Binding var selectedTags: [String]
	@Binding var startDate: Date?
	@Binding var endDate: Date?
	@Binding var accessGrants: [UUID: ScanAccessGrant]
	@State private var folderName = ""
	@State private var folderNameDrafts: [NSManagedObjectID: ScanLibraryTextDraft<String>] = [:]
	@State private var alertMessage: String?

	private var allTags: [String] {
		ScanLibraryTools.tags(from: Array(scans)) { hasMetadataAccess(for: $0) }
	}

	var body: some View {
		NavigationView {
			Form {
				Section(L10n.t("日期范围", "Date range")) {
					DatePicker(L10n.t("开始", "From"), selection: dateBinding($startDate), displayedComponents: .date)
					DatePicker(L10n.t("结束", "Through"), selection: dateBinding($endDate), displayedComponents: .date)
					Button(L10n.t("清除日期", "Clear dates")) { startDate = nil; endDate = nil }
				}
				Section(L10n.t("资料夹", "Folders")) {
					HStack {
						TextField(L10n.t("新资料夹名称", "New folder name"), text: $folderName)
							.accessibilityIdentifier("library.folder.newName")
						Button(L10n.t("添加", "Add")) {
						if ScanLibraryTools.createAndSaveFolder(folderName, in: context) {
							folderName = ""
						} else {
							alertMessage = L10n.t("保存失败，名称已保留，请重试。", "Save failed. The name is still here; try again.")
						}
						}.disabled(folderName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
							.accessibilityIdentifier("library.folder.add")
					}
					ForEach(folders, id: \.objectID) { folder in
						HStack {
							TextField(L10n.t("资料夹名称", "Folder name"), text: folderNameBinding(folder))
								.accessibilityIdentifier("library.folder.name.\(folder.id?.uuidString.lowercased() ?? "missing")")
							Button(L10n.t("保存名称", "Save name")) {
								guard let draft = folderNameDrafts[folder.objectID] else { return }
								guard let name = draft.validated(against: folder.name ?? "") else {
									alertMessage = L10n.t("资料夹名称已在别处更新，未覆盖新名称。请保留需要的输入，重新打开后核对。", "The folder name changed elsewhere. Save a copy of your draft and reopen this screen to review the new name.")
									return
								}
								guard ScanLibraryTools.renameFolder(folder, to: name, in: context) else {
									alertMessage = L10n.t("名称不能为空，或保存失败；输入内容仍保留。", "The name cannot be empty or the save failed. Your draft is still here.")
									return
								}
								folderNameDrafts.removeValue(forKey: folder.objectID)
							}.accessibilityIdentifier("library.folder.saveName.\(folder.id?.uuidString.lowercased() ?? "missing")")
							Spacer()
							Button { selectedFolderID = selectedFolderID == folder.id ? nil : folder.id } label: {
								Image(systemName: selectedFolderID == folder.id ? "checkmark.circle.fill" : "folder")
							}.accessibilityLabel(L10n.t("筛选这个资料夹", "Filter this folder"))
								.accessibilityIdentifier("library.folder.filter.\(folder.id?.uuidString.lowercased() ?? "missing")")
								.accessibilityValue(selectedFolderID == folder.id ? "selected" : "unselected")
							Button {
								guard ScanLibraryTools.setPinned(!folder.pinned, for: folder, in: context) else {
									alertMessage = L10n.t("置顶未保存，已恢复原状态；其他未保存更改仍保留。", "Pin was not saved and its previous state was restored. Other pending changes are preserved.")
									return
								}
							} label: {
								Image(systemName: folder.pinned ? "pin.fill" : "pin")
							}.accessibilityLabel(L10n.t("切换置顶", "Toggle pin"))
								.accessibilityIdentifier("library.folder.pin.\(folder.id?.uuidString.lowercased() ?? "missing")")
								.accessibilityValue(folder.pinned ? "pinned" : "unpinned")
							Button(role: .destructive) {
								Task {
									do {
										let id = folder.id
										try await ScanLibraryTools.deleteFolder(folder, access: accessSession, in: context)
										if selectedFolderID == id { selectedFolderID = nil }
									} catch ScanFolderDeletionError.trashedMember {
										alertMessage = L10n.t("资料夹仍关联回收站中的扫描件。请先恢复并移出该资料夹；未删除任何内容。", "The folder still contains a scan in Recently Deleted. Restore and remove it from this folder first. Nothing was deleted.")
									} catch {
										alertMessage = L10n.t("验证失败、成员已变化或保存失败；资料夹及扫描件关联保持不变。", "Authorization failed, membership changed, or saving failed. The folder and scan associations remain unchanged.")
									}
								}
							} label: { Image(systemName: "trash") }
								.accessibilityIdentifier("library.folder.delete.\(folder.id?.uuidString.lowercased() ?? "missing")")
						}
						.buttonStyle(.borderless)
					}
				}
				Section(L10n.t("标签筛选", "Tags")) {
					ForEach(allTags, id: \.self) { tag in
						Button {
							if selectedTags.contains(tag) { selectedTags.removeAll { $0 == tag } }
							else { selectedTags.append(tag) }
						} label: {
							Label(tag, systemImage: selectedTags.contains(tag) ? "checkmark.circle.fill" : "tag")
								.foregroundColor(ScanTheme.ink)
						}
					}
					if !selectedTags.isEmpty { Button(L10n.t("清除标签筛选", "Clear tag filters")) { selectedTags = [] } }
				}
				Section(L10n.t("编辑标签", "Edit tags")) {
					ForEach(scans, id: \.objectID) { scan in organizationRow(scan) }
				}
			}
			.navigationTitle(L10n.t("资料夹与标签", "Folders & tags"))
			.navigationBarTitleDisplayMode(.inline)
			.toolbar {
				ToolbarItem(placement: .confirmationAction) {
					Button(L10n.t("完成", "Done")) { dismiss() }
						.accessibilityIdentifier("library.tools.done")
				}
			}
		}
		.alert(L10n.t("保存失败", "Could not save"), isPresented: Binding(get: { alertMessage != nil }, set: { if !$0 { alertMessage = nil } })) {
			Button(L10n.t("好", "OK")) { alertMessage = nil }
		} message: { Text(alertMessage ?? "") }
		.onChange(of: accessSession.generation) { _ in
			accessGrants.removeAll()
			selectedTags = ScanLibraryTools.tagFilter(selectedTags, retainingTagsOf: Array(scans))
		}
	}

	private func dateBinding(_ value: Binding<Date?>) -> Binding<Date> {
		Binding(get: { value.wrappedValue ?? Date() }, set: { value.wrappedValue = $0 })
	}

	private func folderNameBinding(_ folder: ScanFolder) -> Binding<String> {
		Binding(
			get: { folderNameDrafts[folder.objectID]?.text ?? folder.name ?? "" },
			set: { text in
				let name = folder.name ?? ""
				folderNameDrafts[folder.objectID] = ScanLibraryTextDraft(text, saved: name, displayed: name, previous: folderNameDrafts[folder.objectID])
			}
		)
	}

	@MainActor
	private func hasMetadataAccess(for scan: Scan) -> Bool {
		ScanLibraryTools.canReadProtectedMetadata(scan, access: accessSession, grant: scan.id.flatMap { accessGrants[$0] })
	}

	@ViewBuilder
	private func organizationRow(_ scan: Scan) -> some View {
		let canRead = hasMetadataAccess(for: scan)
		let title = canRead ? scan.title ?? "" : ""
		HStack(alignment: .top) {
			VStack(alignment: .leading, spacing: 6) {
				Text(title.isEmpty ? scan.libraryTitle : title)
					.font(.system(size: 15, weight: .medium))
				if canRead {
					ScanTagEditor(tags: scan.tags) { saveTags($0, for: scan) }
						.id(scan.locked ? accessSession.generation : nil)
				}
			}
			Spacer(minLength: 4)
			if canRead {
				Menu {
					Button(L10n.t("移出资料夹", "Remove from folder")) { updateFolder(nil, for: scan) }
						.accessibilityIdentifier("library.folder.remove.\(scan.id?.uuidString.lowercased() ?? "missing")")
					ForEach(folders, id: \.objectID) { folder in
						Button(folder.name ?? L10n.t("未命名", "Untitled")) { updateFolder(folder, for: scan) }
							.accessibilityIdentifier("library.folder.assign.\(scan.id?.uuidString.lowercased() ?? "missing").\(folder.id?.uuidString.lowercased() ?? "missing")")
					}
				} label: {
					Label(scan.folder?.name ?? L10n.t("归档", "Add to folder"), systemImage: "folder")
						.font(.system(size: 13, weight: .medium))
				}
				.accessibilityIdentifier("library.folder.assignment.\(scan.id?.uuidString.lowercased() ?? "missing")")
			} else {
				Button(L10n.t("验证后管理", "Unlock to manage")) { authorize(scan) }
					.font(.system(size: 13, weight: .medium))
			}
		}
	}

	private func authorize(_ scan: Scan) {
		Task {
			do {
				let grant = try await accessSession.authorize(scans: [scan], reason: L10n.t("编辑扫描件标签与资料夹", "Edit scan tags and folder"))
				guard let id = scan.id else { throw ScanAccessError.denied }
				accessGrants[id] = grant
			} catch {
				alertMessage = L10n.t("验证未完成，受限标签仍保持隐藏。", "Authentication failed. Protected tags remain hidden.")
			}
		}
	}

	private func saveTags(_ draft: ScanLibraryTextDraft<[String]>, for scan: Scan) -> Bool {
		guard hasMetadataAccess(for: scan) else {
			alertMessage = L10n.t("访问权限已失效，请重新验证。", "Access expired. Authenticate again.")
			return false
		}
		guard let value = draft.validated(against: scan.tags) else {
			alertMessage = L10n.t("标签已在别处更新，未覆盖新标签。请保留需要的输入，重新打开后核对。", "The tags changed elsewhere. Save a copy of your draft and reopen this screen to review the new tags.")
			return false
		}
		let tags = ScanLibraryTools.splitTags(value)
		let saved = ScanLibraryTools.setTags(tags, for: scan, access: accessSession, grant: scan.id.flatMap { accessGrants[$0] }, in: context)
		if !saved { alertMessage = L10n.t("标签未保存，输入内容已保留。", "Tags were not saved. Your input is still here.") }
		return saved
	}

	private func updateFolder(_ folder: ScanFolder?, for scan: Scan) {
		guard hasMetadataAccess(for: scan) else { return }
		let original = scan.folder?.objectID
		Task {
			do {
				let grant = try await accessSession.authorize(scans: [scan], reason: L10n.t("更改资料夹归档", "Change folder assignment"))
				guard scan.folder?.objectID == original else {
					alertMessage = L10n.t("归档已在别处更新，请核对后重新选择资料夹。", "The folder assignment changed elsewhere. Review it and choose a folder again.")
					return
				}
				if let id = scan.id { accessGrants[id] = grant }
				guard try ScanLibraryTools.setFolder(folder, for: scan, access: accessSession, grant: grant, in: context) else {
					alertMessage = L10n.t("资料夹更改未保存。", "Folder change was not saved.")
					return
				}
			} catch {
				alertMessage = L10n.t("验证失败或资料夹已失效，未更改归档。", "Access failed or the folder is unavailable. Assignment was not changed.")
			}
		}
	}
}

private struct ScanTagEditor: View {
	let tags: [String]
	let onSave: (ScanLibraryTextDraft<[String]>) -> Bool
	@State private var draft: ScanLibraryTextDraft<[String]>?

	var body: some View {
		let saved = tags.joined(separator: ", ")
		let value = Binding(get: { draft?.text ?? saved }, set: {
			draft = ScanLibraryTextDraft($0, saved: tags, displayed: saved, previous: draft)
		})
		HStack {
			TextField(L10n.t("逗号分隔标签", "Comma-separated tags"), text: value)
				.textInputAutocapitalization(.never)
				.accessibilityIdentifier("library.tags.editor")
			Button(L10n.t("保存标签", "Save tags")) {
				if let draft, onSave(draft) { self.draft = nil }
			}
			.accessibilityIdentifier("library.tags.save")
		}
	}
}
