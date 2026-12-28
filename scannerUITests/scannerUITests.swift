import XCTest
import UIKit

final class scannerUITests: XCTestCase {
	private var app: XCUIApplication!

	override func setUpWithError() throws {
		continueAfterFailure = false
		#if !DEBUG || !targetEnvironment(simulator)
		throw XCTSkip("UI fixtures require a Debug build in an isolated iOS Simulator container.")
		#endif
	}

	private func launch(fixture: String, largeText: Bool = false, expectsLibrary: Bool = true) -> UUID {
		app = XCUIApplication()
		let id = UUID()
		app.launchArguments += [
			"--scanner-ui-test-run", id.uuidString,
			"--scanner-ui-test-fixture", fixture,
			"-AppleLanguages", "(zh-Hans)"
		]
		if largeText {
			app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
		}
		app.launch()
		let consent = app.buttons["library.consent.agree"]
		XCTAssertTrue(consent.waitForExistence(timeout: 60), "The isolated fixture must reach the normal privacy-consent screen.")
		let diagnostics = consent.value as? String ?? ""
		let root = "/com.yunxin.scanner.ui-test-runs/\(id.uuidString)"
		XCTAssertTrue(diagnostics.hasPrefix("run=\(id.uuidString);sqlite=") &&
			diagnostics.contains("\(root)/Scanner.sqlite;tasks=") &&
			diagnostics.hasSuffix("\(root)/ImportTasks;defaults=com.yunxin.scanner.uitest.\(id.uuidString);cloudKitDisabled=true;setupError=none"),
			"Isolation diagnostic missing: \(diagnostics)")
		consent.tap()
		guard expectsLibrary else { return id }
		if fixture == "empty" {
			XCTAssertTrue(app.staticTexts["library.empty.title"].waitForExistence(timeout: 10), "Consent must lead to the empty-library entry screen.")
		} else {
			XCTAssertTrue(app.textFields["library.search"].waitForExistence(timeout: 10), "Consent must lead to the populated fixture library.")
		}
		return id
	}

	private var detailPageCount: XCUIElement {
		app.scrollViews.containing(.button, identifier: "pages.edit").firstMatch.staticTexts["scan.pageCount"]
	}

	private func openScan(_ id: String) {
		let row = app.buttons["library.scan.\(id.lowercased())"]
		XCTAssertTrue(row.waitForExistence(timeout: 10))
		attachScreenshot(named: "Task12 Fixture in Library")
		row.tap()
		XCTAssertTrue(app.staticTexts["scan.pageCount"].waitForExistence(timeout: 10), "Opening a scan must reach real detail content before using any toolbar action.")
		XCTAssertTrue(app.buttons["pages.edit"].waitForExistence(timeout: 10), "The opened scan detail must expose its page-management entry.")
		attachScreenshot(named: "Task12 Opened Scan Detail")
	}

	private func openExportFromDetail() {
		let export = app.buttons["library.export.open"]
		if !export.isHittable {
			let overflow = app.buttons["OverflowBarButtonItem"]
			XCTAssertTrue(overflow.waitForExistence(timeout: 5), "The export action may be in the native toolbar overflow; expose it through the real menu.")
			overflow.tap()
		}
		XCTAssertTrue(export.isHittable, "The export action must be visibly exposed before tap, not merely exist in the hidden toolbar tree.")
		export.tap()
	}

	private func revealBySwipingUp(_ control: XCUIElement, in scroll: XCUIElement, limit: Int) {
		for _ in 0..<limit {
			if control.isHittable { return }
			scroll.swipeUp()
		}
	}

	private func openPageEditorFromDetail() {
		let pageTools = app.buttons["pages.edit"]
		XCTAssertTrue(pageTools.waitForExistence(timeout: 5), "The page editor must remain available beside the visible Pages heading.")
		XCTAssertTrue(pageTools.isHittable)
		pageTools.tap()
		XCTAssertTrue(app.navigationBars["页面整理"].waitForExistence(timeout: 10) || app.navigationBars["Pages"].waitForExistence(timeout: 3))
	}

	private func replaceText(in field: XCUIElement, with value: String) {
		clearText(in: field, fromEnd: false)
		field.typeText(value)
	}

	private func replaceTextAtFieldEnd(in field: XCUIElement, with value: String) {
		clearText(in: field, fromEnd: true)
		field.typeText(value)
	}

	private func clearText(in field: XCUIElement, fromEnd: Bool) {
		field.tap()
		let placeholder = field.placeholderValue
		var remaining = field.value as? String ?? ""
		for attempt in 0..<3 {
			guard !remaining.isEmpty, remaining != placeholder else { break }
			if fromEnd || attempt > 0 {
				field.coordinate(withNormalizedOffset: CGVector(dx: 0.97, dy: 0.5)).tap()
			}
			field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: remaining.count))
			remaining = field.value as? String ?? ""
		}
		XCTAssertTrue(remaining.isEmpty || remaining == placeholder,
			"The native delete-key replacement must clear the prior draft before typing; actual value: \(remaining)")
	}

	private func dismissKeyboardIfPossible() {
		let keyboard = app.keyboards.firstMatch
		guard !keyboard.waitForNonExistence(timeout: 2) else { return }
		let viewport = app.frame
		let candidates = keyboard.buttons.allElementsBoundByIndex.filter { ["完成", "Done", "换行"].contains($0.label) }
		let visibleAction = candidates.first { $0.isHittable }
		let evidence = XCTAttachment(string: "viewport=\(viewport)\nkeyboardFrame=\(keyboard.frame)\nkeyboardHittable=\(keyboard.isHittable)\nvisibleAction=\(visibleAction?.label ?? "none")\n" + candidates.map { "\($0.label): exists=\($0.exists), hittable=\($0.isHittable), frame=\($0.frame)" }.joined(separator: "\n"))
		evidence.name = "Task12 Identity Keyboard Visibility"
		evidence.lifetime = .keepAlways
		add(evidence)
		if let visibleAction {
			visibleAction.tap()
			let dismissed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
				!keyboard.exists || !keyboard.isHittable || !keyboard.frame.intersects(viewport)
			}, object: nil)
			XCTAssertEqual(XCTWaiter.wait(for: [dismissed], timeout: 5), .completed, "The visible native keyboard action must dismiss the keyboard before the form scrolls.")
			return
		}
		XCTAssertFalse(keyboard.isHittable && keyboard.frame.intersects(viewport), "AX listed keyboard keys, but none is hittable while the keyboard is onscreen. keyboardFrame=\(keyboard.frame), viewport=\(viewport)")
	}

	private func swipeUpInExposedScrollArea(_ scrollView: XCUIElement, horizontalFraction: CGFloat = 0.97) {
		let frame = scrollView.frame
		let keyboard = app.keyboards.firstMatch
		let visibleBottom = keyboard.exists ? min(frame.maxY, keyboard.frame.minY) : frame.maxY
		let startY = visibleBottom - 28
		let endY = max(frame.minY + 32, startY - 260)
		guard startY > endY, app.frame.height > 0 else { return }
		let start = app.coordinate(withNormalizedOffset: CGVector(dx: horizontalFraction, dy: startY / app.frame.height))
		let end = app.coordinate(withNormalizedOffset: CGVector(dx: horizontalFraction, dy: endY / app.frame.height))
		start.press(forDuration: 0.05, thenDragTo: end)
	}

	private func swipeDownInExposedScrollArea(_ scrollView: XCUIElement, horizontalFraction: CGFloat = 0.97) {
		let frame = scrollView.frame
		let startY = frame.minY + min(200, frame.height * 0.3)
		let endY = min(frame.maxY - 32, startY + 260)
		guard endY > startY, app.frame.height > 0 else { return }
		let start = app.coordinate(withNormalizedOffset: CGVector(dx: horizontalFraction, dy: startY / app.frame.height))
		let end = app.coordinate(withNormalizedOffset: CGVector(dx: horizontalFraction, dy: endY / app.frame.height))
		start.press(forDuration: 0.05, thenDragTo: end)
	}

	private func dismissPackageResultSheet() {
		let delivery = app.navigationBars["材料包交付"]
		XCTAssertTrue(delivery.waitForExistence(timeout: 5), "The package result must still be presented before attempting dismissal.")
		let start = delivery.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25))
		let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.88))
		start.press(forDuration: 0.08, thenDragTo: end)
		let dismissed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in !delivery.exists }, object: nil)
		XCTAssertEqual(XCTWaiter.wait(for: [dismissed], timeout: 5), .completed, "The result sheet must really be gone before starting the next package export.")
		XCTAssertTrue(app.scrollViews["packages.detail"].isHittable, "Dismissal must reveal the underlying package detail again.")
	}

	func testExportFixtureOpensRealExportFlow() {
		let id = launch(fixture: "export")
		openScan(id.uuidString)
		openExportFromDetail()
		XCTAssertTrue(app.navigationBars["预览与导出"].waitForExistence(timeout: 5) || app.navigationBars["Preview and export"].waitForExistence(timeout: 2))
		let size = app.staticTexts["export.actualSize"]
		XCTAssertTrue(size.waitForExistence(timeout: 30), "The export screen must show the generated artifact's actual size.")
		XCTAssertGreaterThan(size.label.count, 0)
		XCTAssertTrue(app.staticTexts["export.filename"].label.contains("fixture-export-scan"))
		let pagePreview = app.descendants(matching: .any).matching(identifier: "export.pagePreview").firstMatch
		XCTAssertTrue(pagePreview.waitForExistence(timeout: 5))
		XCTAssertEqual(pagePreview.value as? String, "1")
		XCTAssertEqual(app.staticTexts["export.formatAndPages"].label, "PDF · 1 页", "The actual output format and page count must be visible text, not accessibility-only metadata.")
		for _ in 0..<8 where size.frame.maxY > app.frame.maxY - 40 { app.scrollViews.firstMatch.swipeUp() }
		XCTAssertLessThan(size.frame.maxY, app.frame.maxY, "The actual generated filename and size must be in the visible viewport.")
		XCTAssertTrue(pagePreview.isHittable, "The actual one-page PDF preview must be visible, not merely present below the fold.")
		attachScreenshot(named: "Task12 Actual Export Preview")
		app.buttons["export.close"].tap()
		XCTAssertTrue(app.buttons["library.export.open"].waitForExistence(timeout: 5), "Closing export must return to the same scan detail.")
	}

	private func dismissSharePanel(_ panel: XCUIElement) {
		let dismissRegion = app.otherElements["PopoverDismissRegion"].firstMatch
		if dismissRegion.exists, panel.exists {
			let regionFrame = dismissRegion.frame
			let panelFrame = panel.frame
			let safeHeight = panelFrame.minY - regionFrame.minY
			if !regionFrame.isEmpty, !panelFrame.isEmpty, safeHeight > 24, safeHeight <= regionFrame.height {
				let targetY = safeHeight * 0.5 / regionFrame.height
				dismissRegion.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: targetY)).tap()
				return
			}
		}
		let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.72))
		let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.99))
		start.press(forDuration: 0.05, thenDragTo: end)
	}

	func testExportShareAndPrintCancellationPreserveArtifact() {
		let id = launch(fixture: "export")
		openScan(id.uuidString)
		openExportFromDetail()
		let filename = app.staticTexts["export.filename"]
		let size = app.staticTexts["export.actualSize"]
		XCTAssertTrue(filename.waitForExistence(timeout: 30))
		XCTAssertTrue(size.waitForExistence(timeout: 10))
		let expectedFilename = filename.label
		let expectedSize = size.label
		let share = app.buttons["export.share"]
		revealBySwipingUp(share, in: app.scrollViews.firstMatch, limit: 10)
		XCTAssertTrue(share.isHittable && share.isEnabled)
		share.tap()
		attachScreenshot(named: "Task12 Native Share Presentation After Tap")
		let shareTree = XCTAttachment(string: app.debugDescription)
		shareTree.name = "Task12 Native Share Presentation Tree After Tap"
		shareTree.lifetime = .keepAlways
		add(shareTree)
		let nativeSharePanel = app.descendants(matching: .any).matching(identifier: "ShareSheet.RemoteContainerView").firstMatch
		XCTAssertTrue(nativeSharePanel.waitForExistence(timeout: 30), "The real system share panel must be visible before cancellation.")
		XCTAssertTrue(app.navigationBars["UIActivityContentView"].waitForExistence(timeout: 30), "The UIActivityViewController's own content view must be in the accessibility tree.")
		let shareEvidence = XCTAttachment(string: app.debugDescription)
		shareEvidence.name = "Task12 Native Share Sheet Accessibility"
		shareEvidence.lifetime = .keepAlways
		add(shareEvidence)
		attachScreenshot(named: "Task12 Native Share Panel Open")
		dismissSharePanel(nativeSharePanel)
		XCTAssertTrue(nativeSharePanel.waitForNonExistence(timeout: 30), "The real native share panel must dismiss without choosing a recipient or action.")
		XCTAssertTrue(filename.waitForExistence(timeout: 10), "Canceling system share must return to the same export result.")
		XCTAssertEqual(filename.label, expectedFilename)
		XCTAssertEqual(size.label, expectedSize)
		let print = app.buttons["export.print"]
		revealBySwipingUp(print, in: app.scrollViews.firstMatch, limit: 10)
		XCTAssertTrue(print.isHittable)
		print.tap()
		let printerChooser = app.staticTexts.matching(NSPredicate(format: "label IN %@", ["未选择打印机", "No Printer Selected"])).firstMatch
		XCTAssertTrue(printerChooser.waitForExistence(timeout: 30), "The real AirPrint printer chooser must open, without selecting a printer or starting a print job.")
		attachScreenshot(named: "Task12 AirPrint Panel Open")
		let printNavBar = app.navigationBars.matching(NSPredicate(format: "identifier IN %@", ["选项", "Options"])).firstMatch
		let printClose = printNavBar.buttons.matching(NSPredicate(format: "label IN %@ AND identifier != %@", ["关闭", "Close"], "export.close")).firstMatch
		if printNavBar.waitForExistence(timeout: 2), printClose.waitForExistence(timeout: 2) {
			printClose.tap()
		} else {
			let printCancel = app.buttons.matching(NSPredicate(format: "label IN %@", ["Cancel", "取消"])).firstMatch
			if printCancel.waitForExistence(timeout: 2) { printCancel.tap() } else { app.swipeDown() }
		}
		XCTAssertTrue(printerChooser.waitForNonExistence(timeout: 30), "Canceling AirPrint must dismiss its native printer chooser.")
		XCTAssertTrue(filename.waitForExistence(timeout: 10), "Canceling AirPrint must return to the same export result.")
		XCTAssertEqual(filename.label, expectedFilename)
		XCTAssertEqual(size.label, expectedSize)
		let saveFolder = app.buttons["export.saveFolder"]
		revealBySwipingUp(saveFolder, in: app.scrollViews.firstMatch, limit: 10)
		XCTAssertTrue(saveFolder.isHittable)
		saveFolder.tap()
		let noFolderMessage = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "还没选定文件夹")).firstMatch
		XCTAssertTrue(noFolderMessage.waitForExistence(timeout: 5), "An unconfigured destination must show the real settings prompt rather than pretending to save.")
		XCTAssertEqual(filename.label, expectedFilename, "The empty-folder prompt must not consume the generated artifact.")
		XCTAssertEqual(size.label, expectedSize)
		attachScreenshot(named: "Task12 Export Artifact After Consumer Cancel")
	}

	func testQuickPDFShareReturnsToScan() {
		let id = launch(fixture: "export")
		openScan(id.uuidString)
		let quickShare = app.buttons["library.export.quickShare"]
		XCTAssertTrue(quickShare.isHittable, "The standard PDF share must be reachable from scan details.")
		quickShare.tap()
		let sharePanel = app.descendants(matching: .any).matching(identifier: "ShareSheet.RemoteContainerView").firstMatch
		XCTAssertTrue(sharePanel.waitForExistence(timeout: 15), "Quick sharing must present the native share sheet.")
		let header = app.navigationBars["UIActivityContentView"]
		XCTAssertTrue(header.waitForExistence(timeout: 10))
		attachScreenshot(named: "Quick PDF Native Share")
		dismissSharePanel(sharePanel)
		XCTAssertTrue(sharePanel.waitForNonExistence(timeout: 30))
		let pageCount = app.staticTexts["scan.pageCount"]
		let returned = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in pageCount.isHittable }, object: nil)
		XCTAssertEqual(XCTWaiter.wait(for: [returned], timeout: 30), .completed, "Dismissing sharing must return to the same scan.")
		XCTAssertTrue(app.buttons["library.export.open"].isHittable, "Advanced export must remain available.")
		app.navigationBars.buttons["BackButton"].tap()
		XCTAssertTrue(app.textFields["library.search"].waitForExistence(timeout: 5))
		XCTAssertFalse(app.buttons["library.task.export.resume"].exists, "Quick sharing must leave no unfinished export.")
	}

	func testClosingReadyExportDoesNotCreateRecoveryCard() {
		let id = launch(fixture: "export")
		openScan(id.uuidString)
		openExportFromDetail()
		XCTAssertTrue(app.staticTexts["export.filename"].waitForExistence(timeout: 15))
		attachScreenshot(named: "Prepared PDF Before Closing")
		app.buttons["export.close"].tap()
		app.navigationBars.buttons["BackButton"].tap()
		XCTAssertTrue(app.textFields["library.search"].waitForExistence(timeout: 5))
		XCTAssertFalse(app.buttons["library.task.export.resume"].exists)
		XCTAssertFalse(app.buttons["library.task.export.discard"].exists)
	}

	func testCorruptTaskShowsNoticeAndPreservesHealthyRecovery() {
		let scanID = launch(fixture: "corruptTaskRecovery")
		let notice = app.staticTexts["library.task.quarantine.notice"]
		let discard = app.buttons["library.task.quarantine.discard"]
		let confirm = app.buttons["library.task.quarantine.discard.confirm"].firstMatch
		let healthyTask = app.buttons["library.task.export.resume"]
		XCTAssertTrue(notice.waitForExistence(timeout: 10))
		XCTAssertTrue(healthyTask.waitForExistence(timeout: 5))
		attachScreenshot(named: "Corrupt Task Isolated")
		discard.tap()
		XCTAssertTrue(confirm.waitForExistence(timeout: 5))
		let cancel = app.buttons["library.task.quarantine.discard.cancel"].firstMatch
		if cancel.exists { cancel.tap() }
		else { app.otherElements["PopoverDismissRegion"].coordinate(withNormalizedOffset: CGVector(dx: 0.02, dy: 0.5)).tap() }
		XCTAssertTrue(notice.exists)
		app.terminate()
		app.launch()
		XCTAssertTrue(notice.waitForExistence(timeout: 10), "Quarantined files must remain manageable after relaunch.")
		discard.tap()
		XCTAssertTrue(confirm.waitForExistence(timeout: 5))
		confirm.tap()
		let dismissed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: notice)
		XCTAssertEqual(XCTWaiter.wait(for: [dismissed], timeout: 5), .completed)
		XCTAssertTrue(healthyTask.exists)
		let row = app.buttons["library.scan.\(scanID.uuidString.lowercased())"]
		for _ in 0..<5 where !row.isHittable { app.swipeUp() }
		openScan(scanID.uuidString)
		XCTAssertTrue(app.buttons["pages.edit"].waitForExistence(timeout: 5))
		XCTAssertEqual(app.staticTexts["scan.pageCount"].label, "1 页")
	}

	func testDiscardingExportRecoveryPreservesTheScan() {
		let id = launch(fixture: "taskRecovery")
		let scroll = app.scrollViews.firstMatch
		let discard = app.buttons["library.task.export.discard"]
		for _ in 0..<6 where !discard.isHittable { scroll.swipeUp() }
		XCTAssertTrue(discard.isHittable)
		discard.tap()
		let confirm = app.buttons["library.task.export.discard.confirm"].firstMatch
		XCTAssertTrue(confirm.waitForExistence(timeout: 5))
		confirm.tap()
		let dismissed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: discard)
		XCTAssertEqual(XCTWaiter.wait(for: [dismissed], timeout: 5), .completed)
		XCTAssertFalse(app.buttons["library.task.export.resume"].exists)
		let scan = app.buttons["library.scan.\(id.uuidString.lowercased())"]
		for _ in 0..<6 where !scan.isHittable { scroll.swipeUp() }
		XCTAssertTrue(scan.isHittable)
		scan.tap()
		XCTAssertTrue(app.buttons["pages.edit"].waitForExistence(timeout: 5))
		XCTAssertTrue(app.staticTexts["scan.pageCount"].waitForExistence(timeout: 5))
		XCTAssertEqual(app.staticTexts["scan.pageCount"].label, "1 页")
	}

	private func sendAppToBackground() -> XCTWaiter.Result {
		XCUIDevice.shared.press(.home)
		let background = XCTNSPredicateExpectation(predicate: NSPredicate { [weak self] _, _ in
			guard let state = self?.app.state else { return false }
			return state == .runningBackground || state == .runningBackgroundSuspended
		}, object: nil)
		return XCTWaiter.wait(for: [background], timeout: 30)
	}

	func testAppLockGateCoversLibraryAtLaunchAfterBackgroundAndOnDeepLink() {
		let id = launch(fixture: "appLock", expectsLibrary: false)
		let gate = app.staticTexts["资料库已锁定"]
		let library = app.descendants(matching: .any).matching(NSPredicate(format: "identifier IN %@", ["library.search", "library.scan.start", "library.scan.\(id.uuidString.lowercased())"]))
		XCTAssertTrue(gate.waitForExistence(timeout: 10), "With App Lock on, accepting the privacy notice must lead to the lock screen.")
		XCTAssertEqual(library.count, 0, "The locked library must not be in the view tree at launch.")
		attachScreenshot(named: "App Lock Gate At Launch")

		XCTAssertEqual(sendAppToBackground(), .completed)
		app.activate()
		XCTAssertTrue(gate.waitForExistence(timeout: 10), "Returning from the background must show the lock screen again.")
		XCTAssertEqual(library.count, 0, "Returning from the background must not reveal the library.")

		app.terminate()
		app.launch()
		XCTAssertTrue(gate.waitForExistence(timeout: 10), "A relaunch with App Lock on must start locked.")
		XCTAssertEqual(library.count, 0, "A relaunch must not reveal the library.")

		if #available(iOS 16.4, *) {
			app.open(URL(string: "yunxinscanner://scan/classic")!)
			XCTAssertTrue(gate.waitForExistence(timeout: 10), "A scan deep link must stay behind the lock screen.")
			XCTAssertEqual(library.count, 0, "A scan deep link must not reveal the library or open the camera while locked.")
			attachScreenshot(named: "App Lock Gate After Deep Link")
		}
		app.terminate()
		XCTAssertTrue(app.wait(for: .notRunning, timeout: 30))
	}

	func testQuickPDFShareRequiresStandardScan() {
		let identity = launch(fixture: "identity")
		openScan(identity.uuidString)
		XCTAssertFalse(app.buttons["library.export.quickShare"].exists, "Identity scans must go through the protected export preview.")
		openExportFromDetail()
		XCTAssertTrue(app.textFields["identity.purpose"].waitForExistence(timeout: 5))
		app.buttons["identity.close"].tap()
		XCTAssertTrue(app.staticTexts["scan.pageCount"].isHittable)
	}

	func testPageFixtureOpensEditorAndExposesPages() throws {
		let id = launch(fixture: "pages")
		openScan(id.uuidString)
		openPageEditorFromDetail()
		XCTAssertTrue(app.buttons["pages.rotate"].exists)
		let firstPage = app.buttons["pages.page.1"]
		XCTAssertTrue(firstPage.exists)
		let originalRotation = firstPage.value as? String
		firstPage.tap()
		let rotate = app.buttons["pages.rotate"]
		if !rotate.exists { app.buttons["OverflowBarButtonItem"].tap() }
		let visibleRotate = app.buttons["pages.rotate"]
		XCTAssertTrue(visibleRotate.waitForExistence(timeout: 5))
		visibleRotate.tap()
		let rotated = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
			firstPage.value as? String != originalRotation
		}, object: nil)
		XCTAssertEqual(XCTWaiter.wait(for: [rotated], timeout: 20), .completed)
		let firstRotation = try XCTUnwrap(firstPage.value as? String)
		let secondPage = app.buttons["pages.page.2"]
		let secondRotation = try XCTUnwrap(secondPage.value as? String)
		XCTAssertNotEqual(firstRotation, originalRotation)
		XCTAssertNotEqual(firstRotation, secondRotation)
		app.buttons["pages.delete.1"].tap()
		let undo = app.buttons["pages.undo"]
		XCTAssertTrue(undo.waitForExistence(timeout: 5))
		undo.tap()
		XCTAssertTrue(firstPage.waitForExistence(timeout: 10))
		XCTAssertTrue(secondPage.waitForExistence(timeout: 10))
		XCTAssertEqual(firstPage.value as? String, firstRotation)
		XCTAssertEqual(secondPage.value as? String, secondRotation)
		let editMode = app.buttons["pages.reorder"]
		editMode.tap()
		let firstRow = app.cells.containing(.button, identifier: "pages.page.1").firstMatch
		let secondRow = app.cells.containing(.button, identifier: "pages.page.2").firstMatch
		XCTAssertTrue(firstRow.waitForExistence(timeout: 5))
		XCTAssertTrue(secondRow.exists)
		let reorder = NSPredicate(format: "label CONTAINS %@ OR label CONTAINS[c] %@", "重新排序", "Reorder")
		let handle = firstRow.buttons.matching(reorder).firstMatch
		let destination = secondRow.buttons.matching(reorder).firstMatch
		XCTAssertTrue(handle.waitForExistence(timeout: 15))
		XCTAssertTrue(destination.waitForExistence(timeout: 15))
		XCTAssertTrue(handle.isHittable)
		XCTAssertTrue(destination.isHittable)
		XCTAssertLessThan(handle.frame.maxY, destination.frame.minY)
		handle.press(forDuration: 1, thenDragTo: destination, withVelocity: XCUIGestureVelocity(rawValue: 100), thenHoldForDuration: 1.5)
		let swapped = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
			firstPage.value as? String == secondRotation && secondPage.value as? String == firstRotation
		}, object: nil)
		XCTAssertEqual(XCTWaiter.wait(for: [swapped], timeout: 30), .completed, "The rotated page must move to the second slot before leaving edit mode.")
		editMode.tap()
		attachScreenshot(named: "Task12 Reordered Page Editor")
		app.navigationBars.buttons["BackButton"].tap()
		XCTAssertTrue(app.buttons["library.export.open"].waitForExistence(timeout: 5), "Returning from page editor must preserve the detail screen.")
		let firstContent = app.staticTexts["Second synthetic page"]
		let secondContent = app.staticTexts["First synthetic page"]
		XCTAssertTrue(firstContent.waitForExistence(timeout: 5))
		XCTAssertTrue(secondContent.waitForExistence(timeout: 10))
		XCTAssertLessThan(firstContent.frame.minY, secondContent.frame.minY, "Reordered page order must persist after leaving page tools.")
	}

	func testDetailPageDeletionCanBeUndone() {
		let id = launch(fixture: "pages")
		openScan(id.uuidString)
		let count = app.staticTexts["scan.pageCount"]
		XCTAssertEqual(count.label, "2 页")
		let menu = app.buttons["library.page.menu.1"]
		XCTAssertTrue(menu.waitForExistence(timeout: 5))
		menu.tap()
		let delete = app.buttons["library.page.delete.1"].firstMatch
		XCTAssertTrue(delete.waitForExistence(timeout: 5))
		delete.tap()
		let undo = app.buttons["library.page.undo"]
		XCTAssertTrue(undo.waitForExistence(timeout: 5))
		XCTAssertEqual(count.label, "1 页")
		undo.tap()
		let restored = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", "2 页"), object: count)
		XCTAssertEqual(XCTWaiter.wait(for: [restored], timeout: 5), .completed)
		let first = app.staticTexts["First synthetic page"]
		let second = app.staticTexts["Second synthetic page"]
		XCTAssertTrue(first.waitForExistence(timeout: 5))
		XCTAssertTrue(second.exists)
		XCTAssertLessThan(first.frame.minY, second.frame.minY)
	}

	func testPageSplitAndCrossScanMergePreserveBothSources() {
		let id = launch(fixture: "pages")
		openScan(id.uuidString)
		XCTAssertEqual(app.staticTexts["scan.pageCount"].label, "2 页")
		openPageEditorFromDetail()
		let pageOne = app.buttons["pages.page.1"]
		pageOne.tap()
		XCTAssertTrue(pageOne.isSelected, "Page selection must be exposed as an accessibility trait without replacing its rotation value.")
		app.buttons["pages.copy.open"].tap()
		XCTAssertTrue(app.alerts["另存为扫描件"].waitForExistence(timeout: 5))
		let splitTitle = "fixture-pages-split-A"
		let splitName = app.alerts.textFields.firstMatch
		replaceTextAtFieldEnd(in: splitName, with: splitTitle)
		XCTAssertEqual(splitName.value as? String, splitTitle)
		splitName.typeText("\n")
		let splitKeyboardHidden = XCTNSPredicateExpectation(predicate: NSPredicate { [weak self] _, _ in !(self?.app.keyboards.firstMatch.exists ?? false) }, object: nil)
		XCTAssertEqual(XCTWaiter.wait(for: [splitKeyboardHidden], timeout: 5), .completed, "Commit the exact scan title through the native Return key before confirming Save.")
		let splitSaved = XCTNSPredicateExpectation(predicate: NSPredicate { [weak self] _, _ in
			guard let self else { return false }
			return !self.app.alerts["另存为扫描件"].exists && !self.app.buttons["pages.page.1"].isSelected
		}, object: nil)
		XCTAssertEqual(XCTWaiter.wait(for: [splitSaved], timeout: 10), .completed, "The native Return/default Save action must complete the real copy and clear selection.")
		attachScreenshot(named: "Task12 Page Copy Title Committed")
		app.navigationBars.buttons["BackButton"].tap()
		XCTAssertEqual(app.staticTexts["scan.pageCount"].label, "2 页", "The original source must remain intact after split-copy.")
		app.navigationBars.buttons["BackButton"].tap()
		let splitRow = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", splitTitle)).firstMatch
		XCTAssertTrue(splitRow.waitForExistence(timeout: 10))
		splitRow.tap()
		XCTAssertEqual(app.staticTexts["scan.pageCount"].label, "1 页")
		openPageEditorFromDetail()
		app.buttons["pages.page.1"].tap()
		let originalSourceID = id.uuidString.lowercased()
		let sourceGroup = app.staticTexts["fixture-pages-scan"]
		XCTAssertTrue(sourceGroup.waitForExistence(timeout: 5))
		sourceGroup.tap()
		let originalPageB = app.buttons["pages.merge.page.\(originalSourceID).2"]
		XCTAssertTrue(originalPageB.waitForExistence(timeout: 5))
		originalPageB.tap()
		XCTAssertEqual(originalPageB.value as? String, "selected")
		app.buttons["pages.copy.open"].tap()
		let mergeTitle = "fixture-pages-merged-A-B"
		let mergeName = app.alerts.textFields.firstMatch
		replaceTextAtFieldEnd(in: mergeName, with: mergeTitle)
		XCTAssertEqual(mergeName.value as? String, mergeTitle)
		mergeName.typeText("\n")
		let mergeKeyboardHidden = XCTNSPredicateExpectation(predicate: NSPredicate { [weak self] _, _ in !(self?.app.keyboards.firstMatch.exists ?? false) }, object: nil)
		XCTAssertEqual(XCTWaiter.wait(for: [mergeKeyboardHidden], timeout: 5), .completed)
		let mergeSaved = XCTNSPredicateExpectation(predicate: NSPredicate { [weak self] _, _ in
			guard let self else { return false }
			return !self.app.alerts["另存为扫描件"].exists && !self.app.buttons["pages.page.1"].isSelected
		}, object: nil)
		XCTAssertEqual(XCTWaiter.wait(for: [mergeSaved], timeout: 10), .completed, "The native Return/default Save action must finish cross-scan copy and clear selection.")
		app.navigationBars.buttons["BackButton"].tap()
		XCTAssertEqual(app.staticTexts["scan.pageCount"].label, "1 页", "Merge-copy must not consume the split source.")
		app.navigationBars.buttons["BackButton"].tap()
		XCTAssertEqual(app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "fixture-pages-scan")).firstMatch.label.contains("2 页"), true)
		let mergedRow = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", mergeTitle)).firstMatch
		XCTAssertTrue(mergedRow.waitForExistence(timeout: 10))
		mergedRow.tap()
		XCTAssertEqual(app.staticTexts["scan.pageCount"].label, "2 页")
		XCTAssertTrue(app.staticTexts["Second synthetic page"].waitForExistence(timeout: 5))
		XCTAssertTrue(app.staticTexts["First synthetic page"].exists)
	}

	func testQualityReminderIgnoreReturnsToOriginalScan() {
		let id = launch(fixture: "quality")
		openScan(id.uuidString)
		openPageEditorFromDetail()
		let rescan = app.buttons["pages.quality.rescan.1"]
		let ignore = app.buttons["pages.quality.ignore.1"]
		XCTAssertTrue(rescan.waitForExistence(timeout: 15), "The deliberately blurred test page must show the local quality warning and rescan path.")
		XCTAssertTrue(ignore.isHittable)
		attachScreenshot(named: "Task12 Quality Warning")
		ignore.tap()
		XCTAssertFalse(ignore.exists, "Ignore dismisses only the reminder; the source page remains.")
		XCTAssertTrue(app.buttons["pages.page.1"].exists)
		app.navigationBars.buttons["BackButton"].tap()
		XCTAssertTrue(app.staticTexts["scan.pageCount"].waitForExistence(timeout: 5))
		XCTAssertEqual(app.staticTexts["scan.pageCount"].label, "1 页")
	}

	func testIdentityFixtureOpensPurposeWatermarkFlow() {
		let id = launch(fixture: "identity")
		openScan(id.uuidString)
		openExportFromDetail()
		XCTAssertTrue(app.buttons["identity.prepare"].waitForExistence(timeout: 10))
		let purpose = app.textFields["identity.purpose"]
		let recipient = app.textFields["identity.recipient"]
		let copyTitle = app.textFields["identity.title"]
		XCTAssertTrue(purpose.exists && recipient.exists && copyTitle.exists)
		replaceText(in: purpose, with: "UI acceptance only")
		replaceText(in: recipient, with: "Test recipient")
		replaceText(in: copyTitle, with: "Test identity copy")
		app.buttons["identity.close"].tap()
		XCTAssertTrue(app.buttons["library.export.open"].waitForExistence(timeout: 5))
		openExportFromDetail()
		XCTAssertTrue(app.textFields["identity.purpose"].waitForExistence(timeout: 5))
		XCTAssertEqual(app.textFields["identity.purpose"].value as? String, app.textFields["identity.purpose"].placeholderValue)
		XCTAssertTrue((app.textFields["identity.recipient"].value as? String ?? "").contains("本人办理"))
		XCTAssertTrue((app.textFields["identity.title"].value as? String ?? "").contains("证件用途副本"))
		let prepare = app.buttons["identity.prepare"]
		replaceText(in: app.textFields["identity.purpose"], with: "UI acceptance only")
		replaceTextAtFieldEnd(in: app.textFields["identity.title"], with: "Test identity copy")
		XCTAssertEqual(app.textFields["identity.title"].value as? String, "Test identity copy")
		app.textFields["identity.title"].typeText("\n")
		dismissKeyboardIfPossible()
		app.buttons["identity.confirmWatermark"].tap()
		let reviewAll = app.buttons["identity.reviewAll"]
		attachScreenshot(named: "Task12 Identity Before Review Scroll")
		let reviewFrameBeforeScroll = reviewAll.frame
		let identityScroll = app.scrollViews.containing(.button, identifier: "identity.reviewAll").firstMatch
		XCTAssertTrue(identityScroll.exists, "The review button must be reached through its containing identity form scroll view.")
		let identityScrollFrame = identityScroll.frame
		for _ in 0..<4 where !reviewAll.isHittable { swipeUpInExposedScrollArea(identityScroll) }
		let identityScrollEvidence = XCTAttachment(string: "scrollFrame=\(identityScrollFrame)\nreviewBefore=\(reviewFrameBeforeScroll)\nreviewAfter=\(reviewAll.frame)\nkeyboardVisible=\(app.keyboards.firstMatch.exists)\nhittable=\(reviewAll.isHittable)")
		identityScrollEvidence.name = "Task12 Identity Actual Scroll View Geometry"
		identityScrollEvidence.lifetime = .keepAlways
		add(identityScrollEvidence)
		XCTAssertLessThan(reviewAll.frame.minY, reviewFrameBeforeScroll.minY, "A swipe within the visible ScrollView region must move the review control into view.")
		attachScreenshot(named: "Task12 Identity Review Actions")
		let maskCanvas = app.descendants(matching: .any).matching(identifier: "identity.maskCanvas.1").firstMatch
		XCTAssertTrue(maskCanvas.waitForExistence(timeout: 5))
		let maskCanvasFrameBefore = maskCanvas.frame
		for _ in 0..<4 where maskCanvas.frame.minY < identityScroll.frame.minY + 20 {
			swipeDownInExposedScrollArea(identityScroll)
		}
		let maskCanvasFrameAfter = maskCanvas.frame
		let maskCanvasEvidence = XCTAttachment(string: "scrollFrame=\(identityScroll.frame)\ncanvasBefore=\(maskCanvasFrameBefore)\ncanvasAfter=\(maskCanvasFrameAfter)\ncanvasHittable=\(maskCanvas.isHittable)")
		maskCanvasEvidence.name = "Task12 Identity Manual Mask Canvas Viewport"
		maskCanvasEvidence.lifetime = .keepAlways
		add(maskCanvasEvidence)
		XCTAssertGreaterThanOrEqual(maskCanvasFrameAfter.minY, identityScroll.frame.minY, "The mask canvas must be within the actual visible identity form viewport before drawing.")
		XCTAssertTrue(maskCanvas.isHittable)
		attachScreenshot(named: "Task12 Identity Manual Mask Before Draw")
		let maskStart = maskCanvas.coordinate(withNormalizedOffset: CGVector(dx: 0.16, dy: 0.17))
		let maskEnd = maskCanvas.coordinate(withNormalizedOffset: CGVector(dx: 0.84, dy: 0.34))
		maskStart.press(forDuration: 0.05, thenDragTo: maskEnd)
		let manualMask = app.buttons["identity.removeMask.1.1"]
		XCTAssertTrue(manualMask.waitForExistence(timeout: 5), "A real drag on the first page must add a manual privacy mask.")
		attachScreenshot(named: "Task12 Identity Manual Mask Added")
		let maskMoveStart = maskCanvas.coordinate(withNormalizedOffset: CGVector(dx: 0.50, dy: 0.255))
		let maskMoveEnd = maskCanvas.coordinate(withNormalizedOffset: CGVector(dx: 0.54, dy: 0.285))
		maskMoveStart.press(forDuration: 0.05, thenDragTo: maskMoveEnd)
		XCTAssertTrue(manualMask.exists, "Adjusting the mask box must keep the same manual mask in the review.")
		attachScreenshot(named: "Task12 Identity Manual Mask Adjusted")
		let secondMaskCanvas = app.descendants(matching: .any).matching(identifier: "identity.maskCanvas.2").firstMatch
		XCTAssertTrue(secondMaskCanvas.waitForExistence(timeout: 5))
		for _ in 0..<4 where secondMaskCanvas.frame.maxY > identityScroll.frame.maxY - 12 {
			swipeUpInExposedScrollArea(identityScroll)
		}
		let secondCanvasFrame = secondMaskCanvas.frame
		let secondCanvasEvidence = XCTAttachment(string: "scrollFrame=\(identityScroll.frame)\npage2Canvas=\(secondCanvasFrame)\nhittable=\(secondMaskCanvas.isHittable)")
		secondCanvasEvidence.name = "Task12 Identity Page Two Mask Canvas Viewport"
		secondCanvasEvidence.lifetime = .keepAlways
		add(secondCanvasEvidence)
		XCTAssertGreaterThanOrEqual(secondCanvasFrame.minY, identityScroll.frame.minY, "The second page number line must be visible before adding its manual mask.")
		XCTAssertLessThanOrEqual(secondCanvasFrame.maxY, identityScroll.frame.maxY)
		let secondMaskStart = secondMaskCanvas.coordinate(withNormalizedOffset: CGVector(dx: 0.16, dy: 0.17))
		let secondMaskEnd = secondMaskCanvas.coordinate(withNormalizedOffset: CGVector(dx: 0.84, dy: 0.34))
		secondMaskStart.press(forDuration: 0.05, thenDragTo: secondMaskEnd)
		let secondManualMask = app.buttons["identity.removeMask.2.1"]
		XCTAssertTrue(secondManualMask.waitForExistence(timeout: 5), "A real drag must cover the second synthetic number line too.")
		attachScreenshot(named: "Task12 Identity Page Two Manual Mask Added")
		let secondMaskMoveStart = secondMaskCanvas.coordinate(withNormalizedOffset: CGVector(dx: 0.50, dy: 0.255))
		let secondMaskMoveEnd = secondMaskCanvas.coordinate(withNormalizedOffset: CGVector(dx: 0.54, dy: 0.285))
		secondMaskMoveStart.press(forDuration: 0.05, thenDragTo: secondMaskMoveEnd)
		XCTAssertTrue(secondManualMask.exists)
		attachScreenshot(named: "Task12 Identity Page Two Manual Mask Adjusted")
		let confirmWatermark = app.buttons["identity.confirmWatermark"]
		let formTop = app.navigationBars["证件用途副本"].frame.maxY
		for _ in 0..<6 {
			if confirmWatermark.isHittable && confirmWatermark.frame.minY >= formTop { break }
			swipeDownInExposedScrollArea(identityScroll)
		}
		XCTAssertTrue(confirmWatermark.isHittable, "Any changes to masks must return to the explicit purpose confirmation.")
		confirmWatermark.tap()
		let confirmed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label CONTAINS %@", "已确认"), object: confirmWatermark)
		XCTAssertEqual(XCTWaiter.wait(for: [confirmed], timeout: 30), .completed)
		XCTAssertTrue(confirmWatermark.label.contains("已确认"), "Confirm purpose again after editing the manual mask.")
		let reviewFrameBeforeReturning = reviewAll.frame
		for _ in 0..<4 where !reviewAll.isHittable { swipeUpInExposedScrollArea(identityScroll) }
		XCTAssertLessThan(reviewAll.frame.minY, reviewFrameBeforeReturning.minY, "The form must return to the all-pages review after mask editing.")
		XCTAssertTrue(reviewAll.isHittable, "The selected identity pages and review action must be reachable after dismissing the keyboard.")
		reviewAll.tap()
		let prepareFrameBeforeScroll = prepare.frame
		for _ in 0..<5 where !prepare.isHittable { swipeUpInExposedScrollArea(identityScroll) }
		XCTAssertLessThan(prepare.frame.minY, prepareFrameBeforeScroll.minY, "After reviewing the selected pages, the same identity form scroll view must reveal the actual prepare action.")
		let prepareEvidence = XCTAttachment(string: "prepareFrame=\(prepare.frame)\nenabled=\(prepare.isEnabled)\nhittable=\(prepare.isHittable)\nkeyboardVisible=\(app.keyboards.firstMatch.exists)\nvisibleStatus=\(app.staticTexts.allElementsBoundByIndex.map(\.label).joined(separator: " | "))")
		prepareEvidence.name = "Task12 Identity Prepare State"
		prepareEvidence.lifetime = .keepAlways
		add(prepareEvidence)
		XCTAssertTrue(prepare.isHittable && prepare.isEnabled, "Only tap Prepare when the identity review requirements actually enable it.")
		prepare.tap()
		XCTAssertTrue(app.navigationBars["预览与导出"].waitForExistence(timeout: 10) || app.navigationBars["Preview and export"].waitForExistence(timeout: 3), "The enabled Prepare button must present the real export review sheet.")
		let actualSize = app.staticTexts["export.actualSize"]
		XCTAssertTrue(actualSize.waitForExistence(timeout: 30), "The identity flow must prepare a real artifact preview.")
		attachScreenshot(named: "Task12 Identity Artifact Preview")
		let savedImagesHeading = app.staticTexts["将保存到扫描件库的图片"]
		revealBySwipingUp(savedImagesHeading, in: app.scrollViews.firstMatch, limit: 10)
		XCTAssertTrue(savedImagesHeading.isHittable, "The actual safety-copy image previews must be reachable in the generated result, not inferred from the editing canvas.")
		let imagePreviews = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH %@", "identity.saved.image."))
		XCTAssertEqual(imagePreviews.count, 2, "Both original synthetic pages must be shown as the images that will be saved to the library.")
		let secondOutputPage = app.descendants(matching: .any).matching(identifier: "identity.saved.image.2").firstMatch
		let outputScroll = app.scrollViews.firstMatch
		let outputNavigation = app.navigationBars["预览与导出"]
		func secondPageFullyVisible() -> Bool {
			let frame = secondOutputPage.frame
			return secondOutputPage.isHittable && frame.minY >= outputNavigation.frame.maxY && frame.maxY <= outputScroll.frame.maxY
		}
		for _ in 0..<12 {
			if secondPageFullyVisible() { break }
			let frame = secondOutputPage.frame
			let viewport = outputScroll.frame
			let targetY = (outputNavigation.frame.maxY + viewport.maxY) / 2
			let delta = max(-180, min(180, targetY - frame.midY))
			let start = outputScroll.coordinate(withNormalizedOffset: CGVector(dx: 0.05, dy: 0.55))
			let end = outputScroll.coordinate(withNormalizedOffset: CGVector(dx: 0.05, dy: 0.55 + delta / viewport.height))
			start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.3)
		}
		let pageTwoViewport = XCTAttachment(string: "image2=\(secondOutputPage.frame)\nscroll=\(outputScroll.frame)\nnavigation=\(outputNavigation.frame)\nfullyVisible=\(secondPageFullyVisible())")
		pageTwoViewport.name = "Task12 Identity Output Page Two Full Viewport"
		pageTwoViewport.lifetime = .keepAlways
		add(pageTwoViewport)
		XCTAssertTrue(secondPageFullyVisible(), "The whole second output image, not just its heading or a hittable edge, must fit between the navigation bar and scroll viewport bottom.")
		let loaded = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "图片已加载"), object: secondOutputPage)
		XCTAssertEqual(XCTWaiter.wait(for: [loaded], timeout: 60), .completed, "The second image must finish decoding before the preview is accepted.")
		XCTAssertTrue(secondPageFullyVisible(), "The decoded image must still fit entirely in the visible viewport.")
		attachScreenshot(named: "Task12 Identity Final Safety Copy Page Two")
		let confirmExport = app.buttons["export.privacy.confirm"]
		let exportForm = app.scrollViews.containing(.button, identifier: "export.privacy.confirm").firstMatch
		for _ in 0..<8 where !confirmExport.isHittable {
			if confirmExport.frame.midY > exportForm.frame.midY { swipeUpInExposedScrollArea(exportForm, horizontalFraction: 0.05) }
			else { swipeDownInExposedScrollArea(exportForm, horizontalFraction: 0.05) }
		}
		XCTAssertTrue(confirmExport.isHittable && confirmExport.isEnabled, "The identity artifact requires its separate one-time privacy confirmation before saving. hittable=\(confirmExport.isHittable), enabled=\(confirmExport.isEnabled), buttonFrame=\(confirmExport.frame), scrollFrame=\(exportForm.frame)")
		confirmExport.tap()
		let saveCopy = app.buttons["identity.saveCopy"]
		revealBySwipingUp(saveCopy, in: app.scrollViews.firstMatch, limit: 8)
		XCTAssertTrue(saveCopy.isHittable && saveCopy.isEnabled, "Saving the reviewed, manually masked copy must be an actual enabled user action.")
		saveCopy.tap()
		let savedCopyStatus = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "用途副本已保存到扫描件库")).firstMatch
		XCTAssertTrue(savedCopyStatus.waitForExistence(timeout: 10), "The safety copy must be persisted separately in Scans.")
		attachScreenshot(named: "Task12 Saved Identity Safety Copy")
		app.buttons["export.close"].tap()
		XCTAssertTrue(app.buttons["identity.close"].waitForExistence(timeout: 5), "Closing the artifact preview must return to identity review.")
		app.buttons["identity.close"].tap()
		XCTAssertTrue(app.buttons["library.export.open"].waitForExistence(timeout: 5), "Closing identity review must return to the scan detail.")
		app.navigationBars.buttons["BackButton"].tap()
		let search = app.textFields["library.search"]
		XCTAssertTrue(search.waitForExistence(timeout: 5))
		replaceText(in: search, with: "Test identity copy")
		let savedCopy = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Test identity copy")).firstMatch
		XCTAssertTrue(savedCopy.waitForExistence(timeout: 10), "The saved safety copy must appear as a distinct library scan.")
		let savedCopyIdentifier = savedCopy.identifier
		XCTAssertTrue(savedCopyIdentifier.hasPrefix("library.scan."))
		let savedCopyID = String(savedCopyIdentifier.dropFirst("library.scan.".count))
		savedCopy.tap()
		XCTAssertEqual(app.staticTexts["scan.pageCount"].label, "2 页", "The saved safety copy must contain the two reviewed pages.")
		openExportFromDetail()
		XCTAssertTrue(app.textFields["identity.purpose"].waitForExistence(timeout: 10), "The saved copy's identity review must be reopenable as a fresh flow.")
		XCTAssertEqual(app.textFields["identity.purpose"].value as? String, app.textFields["identity.purpose"].placeholderValue, "A prior purpose confirmation must not carry into a reopened identity flow.")
		app.buttons["identity.close"].tap()
		app.navigationBars.buttons["BackButton"].tap()
		let originalSource = app.buttons["library.scan.\(id.uuidString.lowercased())"]
		let savedCopyRow = app.buttons["library.scan.\(savedCopyID)"]
		replaceTextAtFieldEnd(in: search, with: "1234 5678 9012 3456")
		XCTAssertTrue(originalSource.waitForExistence(timeout: 10), "The source with the fictional test number must remain searchable.")
		XCTAssertFalse(savedCopyRow.exists, "The manually masked safety copy must not retain the first source number in searchable OCR.")
		let firstMaskSearch = XCTAttachment(string: "query=1234 5678 9012 3456\nsourceUUIDVisible=\(originalSource.exists)\nsavedCopyUUIDVisible=\(savedCopyRow.exists)")
		firstMaskSearch.name = "Task12 Masked Copy First Number Search"
		firstMaskSearch.lifetime = .keepAlways
		add(firstMaskSearch)
		replaceTextAtFieldEnd(in: search, with: "0987 6543 2109 8765")
		XCTAssertTrue(originalSource.waitForExistence(timeout: 10), "The source with the second fictional test number must remain searchable too.")
		XCTAssertFalse(savedCopyRow.exists, "The manually masked safety copy must not retain the second source number in searchable OCR.")
		let secondMaskSearch = XCTAttachment(string: "query=0987 6543 2109 8765\nsourceUUIDVisible=\(originalSource.exists)\nsavedCopyUUIDVisible=\(savedCopyRow.exists)")
		secondMaskSearch.name = "Task12 Masked Copy Second Number Search"
		secondMaskSearch.lifetime = .keepAlways
		add(secondMaskSearch)
	}

	func testSearchRevealsLastPageOfLargeScan() {
		let id = launch(fixture: "exportCancellation")
		let search = app.textFields["library.search"]
		let text = "EXPORT PAGE 400"
		search.tap()
		search.typeText(text)
		let row = app.buttons["library.scan.\(id.uuidString.lowercased())"]
		XCTAssertTrue(row.waitForExistence(timeout: 30))
		let matched = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
			search.value as? String == text && row.exists && row.label.contains(text)
		}, object: nil)
		XCTAssertEqual(XCTWaiter.wait(for: [matched], timeout: 30), .completed)
		row.tap()
		let lastLine = app.staticTexts[text]
		let visible = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
			lastLine.exists && lastLine.isHittable
		}, object: nil)
		XCTAssertEqual(XCTWaiter.wait(for: [visible], timeout: 30), .completed)
		let lineFrame = lastLine.frame
		XCTAssertGreaterThanOrEqual(lineFrame.minY, app.navigationBars.firstMatch.frame.maxY)
		XCTAssertLessThanOrEqual(lineFrame.maxY, app.frame.maxY)
		let lastPage = app.buttons["library.match.page.400"]
		XCTAssertTrue(lastPage.waitForExistence(timeout: 10))
		XCTAssertEqual(lastPage.value as? String, text)
		let bounds = lastPage.frame
		XCTAssertFalse(bounds.isEmpty)
		XCTAssertTrue((app.frame.minX...app.frame.maxX).contains(bounds.midX))
		attachScreenshot(named: "Large scan last page match")
		app.navigationBars.buttons["BackButton"].tap()
		XCTAssertTrue(search.waitForExistence(timeout: 10))
		XCTAssertEqual(search.value as? String, text)
	}

	func testSearchFixtureFindsOCRMatchAndOpensPage() {
		let id = launch(fixture: "search")
		let search = app.textFields["library.search"]
		XCTAssertTrue(search.waitForExistence(timeout: 5))
		search.tap()
		search.typeText("QUIRKYTESTMATCHZX91")
		let row = app.buttons["library.scan.\(id.uuidString.lowercased())"]
		XCTAssertTrue(row.waitForExistence(timeout: 10))
		row.tap()
		let matchedPage = app.buttons["library.match.page.2"]
		XCTAssertTrue(matchedPage.waitForExistence(timeout: 10))
		XCTAssertEqual(matchedPage.value as? String, "QUIRKYTESTMATCHZX91")
		XCTAssertTrue(app.staticTexts["QUIRKYTESTMATCHZX91"].isHittable, "The detail route must reveal the OCR match it was opened for.")
		attachScreenshot(named: "Task12 OCR Search Result")
		app.navigationBars.buttons["BackButton"].tap()
		XCTAssertTrue(search.waitForExistence(timeout: 5), "Back must return to the filtered library result.")
		row.tap()
		openPageEditorFromDetail()
		let editOCR = app.buttons["pages.ocr.edit.2"]
		XCTAssertTrue(editOCR.waitForExistence(timeout: 5))
		editOCR.tap()
		let correctedText = "LONG-CORRECTED-OCR-LINE-0123456789-ABCDEFGHIJ-0123456789-ABCDEFGHIJ-0123456789-ABCDEFGHIJ-0123456789-ABCDEFGHIJ-0123456789-ABCDEFGHIJ"
		let correctedFields = app.textFields.matching(NSPredicate(format: "identifier BEGINSWITH %@", "pages.ocr.corrected.2."))
		XCTAssertEqual(correctedFields.count, 2, "The synthetic page intentionally has two editable OCR lines for a same-app paste probe.")
		let correctedField = correctedFields.element(boundBy: 0)
		let pasteProbe = correctedFields.element(boundBy: 1)
		let originalProbeValue = pasteProbe.value as? String ?? ""
		XCTAssertTrue(correctedField.waitForExistence(timeout: 10))
		replaceText(in: correctedField, with: correctedText)
		let typed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", correctedText), object: correctedField)
		XCTAssertEqual(XCTWaiter.wait(for: [typed], timeout: 30), .completed)
		correctedField.typeText("\n")
		XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 15))
		let copyMenu = app.navigationBars.buttons.matching(NSPredicate(format: "label CONTAINS %@", "复制")).firstMatch
		XCTAssertTrue(copyMenu.waitForExistence(timeout: 5))
		copyMenu.tap()
		let copyWithLines = app.buttons["pages.ocr.copy.lines"]
		XCTAssertTrue(copyWithLines.waitForExistence(timeout: 30))
		copyWithLines.tap()
		XCTAssertTrue(copyWithLines.waitForNonExistence(timeout: 5))
		pasteProbe.tap()
		if !app.keyboards.firstMatch.waitForExistence(timeout: 2) { pasteProbe.tap() }
		XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
		pasteProbe.typeKey("v", modifierFlags: .command)
		let pasted = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value CONTAINS %@", correctedText), object: pasteProbe)
		XCTAssertEqual(XCTWaiter.wait(for: [pasted], timeout: 30), .completed)
		attachScreenshot(named: "Task12 Same-App OCR Command-V Paste")
		let pastedDraft = pasteProbe.value as? String ?? ""
		let pastedContent = XCTAttachment(string: "targetContainsCorrectedLine=\(pastedDraft.contains(correctedText))\ntargetContainsSecondFixtureLine=\(pastedDraft.contains("QUIRKYTESTMATCHZX91"))\ntextFieldPreservedLineBreak=\(pastedDraft.contains("\n"))")
		pastedContent.name = "Task12 Native OCR Paste Result"
		pastedContent.lifetime = .keepAlways
		add(pastedContent)
		XCTAssertTrue(pastedDraft.contains(correctedText), "The same-app native Paste action must place the corrected synthetic text into an actual editable field.")
		replaceTextAtFieldEnd(in: pasteProbe, with: originalProbeValue)
		let restored = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", originalProbeValue), object: pasteProbe)
		XCTAssertEqual(XCTWaiter.wait(for: [restored], timeout: 30), .completed)
		XCTAssertEqual(pasteProbe.value as? String, originalProbeValue, "Restore the uncommitted probe field so only the intended OCR correction is saved.")
		let save = app.buttons["pages.ocr.save"]
		XCTAssertTrue(save.isHittable, "Save must remain tappable with the OCR text field focused.")
		attachScreenshot(named: "OCR Save with Keyboard Open")
		save.tap()
		let editorDismissed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: save)
		XCTAssertEqual(XCTWaiter.wait(for: [editorDismissed], timeout: 5), .completed)
		XCTAssertTrue(app.buttons["pages.ocr.edit.2"].waitForExistence(timeout: 5), "Saving OCR edits must return to the same page tools.")
		let pageToolsNavigation = app.navigationBars["页面整理"].exists ? app.navigationBars["页面整理"] : app.navigationBars["Pages"]
		let pageToolsBack = pageToolsNavigation.buttons["BackButton"]
		XCTAssertTrue(pageToolsBack.waitForExistence(timeout: 5))
		pageToolsBack.tap()
		XCTAssertTrue(app.staticTexts["scan.pageCount"].waitForExistence(timeout: 5), "Back from OCR tools must return to the scan's actual detail screen.")
		app.navigationBars.buttons["BackButton"].tap()
		XCTAssertTrue(search.waitForExistence(timeout: 5))
		replaceText(in: search, with: correctedText)
		XCTAssertTrue(row.waitForExistence(timeout: 10), "Saved OCR corrections must feed the real library search index.")
		row.tap()
		XCTAssertTrue(app.buttons["library.match.page.2"].waitForExistence(timeout: 10))
		XCTAssertEqual(app.buttons["library.match.page.2"].value as? String, correctedText)
		attachScreenshot(named: "Task12 OCR Correction Search Match")
	}

	func testOCRSaveRemainsTappableWithKeyboardOpen() {
		let id = launch(fixture: "search")
		openScan(id.uuidString)
		openPageEditorFromDetail()
		app.buttons["pages.ocr.edit.2"].tap()
		let field = app.textFields.matching(NSPredicate(format: "identifier BEGINSWITH %@", "pages.ocr.corrected.2.")).firstMatch
		XCTAssertTrue(field.waitForExistence(timeout: 5))
		field.tap()
		field.typeText(" QAEDITED")
		XCTAssertTrue((field.value as? String)?.contains("QAEDITED") == true)
		XCTAssertTrue(app.keyboards.firstMatch.exists, "Keep the keyboard open through the Save tap.")
		let save = app.buttons["pages.ocr.save"]
		XCTAssertTrue(save.isHittable)
		attachScreenshot(named: "OCR Save and Keyboard")
		save.tap()
		let dismissed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: save)
		XCTAssertEqual(XCTWaiter.wait(for: [dismissed], timeout: 5), .completed)
		let pageTools = app.navigationBars["页面整理"].exists ? app.navigationBars["页面整理"] : app.navigationBars["Pages"]
		pageTools.buttons["BackButton"].tap()
		XCTAssertTrue(app.staticTexts["scan.pageCount"].waitForExistence(timeout: 5))
		app.navigationBars.buttons["BackButton"].tap()
		let search = app.textFields["library.search"]
		XCTAssertTrue(search.waitForExistence(timeout: 5))
		search.tap()
		search.typeText("QAEDITED")
		let row = app.buttons["library.scan.\(id.uuidString.lowercased())"]
		XCTAssertTrue(row.waitForExistence(timeout: 5), "Saved OCR corrections must be searchable.")
		row.tap()
		let match = app.buttons["library.match.page.2"]
		XCTAssertTrue(match.waitForExistence(timeout: 5))
		XCTAssertTrue((match.value as? String)?.contains("QAEDITED") == true)
	}

	func testPackageFixtureShowsMissingRequiredItemPath() {
		let id = launch(fixture: "packages")
		let packages = app.buttons["办事材料包"]
		XCTAssertTrue(packages.waitForExistence(timeout: 5))
		packages.tap()
		let row = app.buttons["packages.open.\(id.uuidString.lowercased())"]
		XCTAssertTrue(row.waitForExistence(timeout: 10))
		row.tap()
		XCTAssertTrue(app.scrollViews["packages.detail"].waitForExistence(timeout: 10))
		app.buttons["packages.purpose.confirm"].tap()
		let pdf = app.buttons["packages.output.pdf"]
		for _ in 0..<6 where !pdf.isHittable { app.scrollViews["packages.detail"].swipeUp() }
		XCTAssertTrue(pdf.isEnabled)
		XCTAssertTrue(pdf.isHittable)
		pdf.tap()
		let cancelIncomplete = app.buttons["packages.missing.cancel"]
		XCTAssertTrue(app.otherElements["PopoverDismissRegion"].waitForExistence(timeout: 5), "The native confirmation popover must expose its system dismissal region.")
		app.otherElements["PopoverDismissRegion"].coordinate(withNormalizedOffset: CGVector(dx: 0.02, dy: 0.5)).tap()
		XCTAssertTrue(app.scrollViews["packages.detail"].exists, "Cancelling incomplete delivery must keep the package detail and sources.")
		attachScreenshot(named: "Task12 Package Missing Item Cancelled")
		for _ in 0..<6 where !pdf.isHittable { app.scrollViews["packages.detail"].swipeUp() }
		pdf.tap()
		let incompleteContinue = app.buttons.matching(identifier: "packages.missing.continue").firstMatch
		XCTAssertTrue(incompleteContinue.waitForExistence(timeout: 5))
		incompleteContinue.tap()
		let summary = app.staticTexts["packages.incomplete.summary"]
		XCTAssertTrue(summary.waitForExistence(timeout: 30))
		XCTAssertTrue(summary.label.contains("Required missing proof"))
		XCTAssertTrue(app.staticTexts["export.filename"].label.contains("未齐全"))
		XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "export.pagePreview").firstMatch.exists)
		attachScreenshot(named: "Task12 Incomplete PDF Result")
		dismissPackageResultSheet()
		for _ in 0..<6 where !app.buttons["packages.output.zip"].isHittable { app.scrollViews["packages.detail"].swipeUp() }
		app.buttons["packages.output.zip"].tap()
		app.buttons.matching(identifier: "packages.missing.continue").firstMatch.tap()
		XCTAssertTrue(app.staticTexts["packages.incomplete.summary"].waitForExistence(timeout: 30))
		XCTAssertTrue(app.staticTexts["export.filename"].label.contains("未齐全"))
		attachScreenshot(named: "Task12 Incomplete ZIP Result")
		dismissPackageResultSheet()
		let packageBack = app.navigationBars.buttons["BackButton"]
		XCTAssertTrue(packageBack.waitForExistence(timeout: 5))
		packageBack.tap()
		let packageRow = app.buttons["packages.open.\(id.uuidString.lowercased())"]
		XCTAssertTrue(packageRow.waitForExistence(timeout: 5), "Back must return to the package list with the same fixture package.")
	}

	func testClosingZIPQuickLookReturnsToPackageDetail() {
		let id = launch(fixture: "packages")
		app.buttons["办事材料包"].tap()
		let row = app.buttons["packages.open.\(id.uuidString.lowercased())"]
		XCTAssertTrue(row.waitForExistence(timeout: 5))
		row.tap()
		let detail = app.scrollViews["packages.detail"]
		XCTAssertTrue(detail.waitForExistence(timeout: 5))
		app.buttons["packages.purpose.confirm"].tap()
		let zip = app.buttons["packages.output.zip"]
		for _ in 0..<6 where !zip.isHittable { detail.swipeUp() }
		zip.tap()
		let proceed = app.buttons["packages.missing.continue"].firstMatch
		XCTAssertTrue(proceed.waitForExistence(timeout: 5))
		proceed.tap()
		let open = app.buttons["打开 ZIP 文件"]
		XCTAssertTrue(open.waitForExistence(timeout: 30))
		let sheet = app.navigationBars["材料包交付"]
		XCTAssertTrue(sheet.isHittable)
		open.tap()
		let loaded = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in !sheet.isHittable }, object: nil)
		XCTAssertEqual(XCTWaiter.wait(for: [loaded], timeout: 5), .completed)
		let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.16))
		let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.96))
		start.press(forDuration: 0.15, thenDragTo: end)
		let returned = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in !sheet.exists && detail.isHittable }, object: nil)
		XCTAssertEqual(XCTWaiter.wait(for: [returned], timeout: 5), .completed)
		app.navigationBars.buttons["BackButton"].tap()
		XCTAssertTrue(row.waitForExistence(timeout: 5))
	}

	func testIdentityPackagePDFAndZIPRequireRenderedArtifactConfirmation() {
		let id = launch(fixture: "identity")
		app.buttons["办事材料包"].tap()
		replaceText(in: app.textFields["packages.name"], with: "Identity privacy package")
		app.buttons["packages.create"].tap()
		app.buttons["packages.create.blank"].tap()
		let row = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Identity privacy package")).firstMatch
		XCTAssertTrue(row.waitForExistence(timeout: 5))
		row.tap()
		let detail = app.scrollViews["packages.detail"]
		XCTAssertTrue(detail.waitForExistence(timeout: 5))
		let title = app.textFields["packages.item.new.title"]
		replaceText(in: title, with: "Identity document")
		title.typeText("\n")
		app.buttons["packages.item.add"].tap()
		let source = app.buttons["packages.item.0.chooseSource"]
		for _ in 0..<6 where !source.isHittable { swipeUpInExposedScrollArea(detail) }
		XCTAssertTrue(source.isHittable)
		source.tap()
		let select = app.buttons["packages.source.select.\(id.uuidString.lowercased())"]
		XCTAssertTrue(select.waitForExistence(timeout: 5))
		select.tap()
		let purpose = app.textFields["packages.purpose"]
		XCTAssertTrue(detail.waitForExistence(timeout: 5))
		detail.swipeDown()
		for _ in 0..<6 where !purpose.isHittable { detail.swipeUp() }
		XCTAssertTrue(purpose.isHittable)
		replaceTextAtFieldEnd(in: purpose, with: "Synthetic acceptance only")
		purpose.typeText("\n")
		dismissKeyboardIfPossible()
		app.buttons["packages.purpose.confirm"].tap()
		for format in ["pdf", "zip"] {
			let output = app.buttons["packages.output.\(format)"]
			for _ in 0..<6 where !output.isHittable { swipeUpInExposedScrollArea(detail) }
			XCTAssertTrue(output.isHittable && output.isEnabled)
			output.tap()
			let watermark = app.buttons["identity.confirmWatermark"]
			XCTAssertTrue(watermark.waitForExistence(timeout: 10), "Package identity material must enter the real identity reviewer.")
			watermark.tap()
			let review = app.buttons["identity.reviewAll"]
			let identityForm = app.scrollViews.containing(.button, identifier: "identity.reviewAll").firstMatch
			for _ in 0..<10 where !review.isHittable { swipeUpInExposedScrollArea(identityForm) }
			XCTAssertTrue(review.isHittable)
			review.tap()
			let prepare = app.buttons["identity.prepare"]
			for _ in 0..<6 where !prepare.isHittable { swipeUpInExposedScrollArea(identityForm) }
			XCTAssertTrue(prepare.isHittable && prepare.isEnabled)
			prepare.tap()
			XCTAssertTrue(app.navigationBars["材料包交付"].waitForExistence(timeout: 30))
			XCTAssertTrue(app.staticTexts["export.actualSize"].waitForExistence(timeout: 10))
			XCTAssertTrue(app.staticTexts["export.filename"].label.lowercased().hasSuffix(".\(format)"), "The actual generated filename must match the requested delivery format.")
			let share = app.buttons["export.share"]
			XCTAssertFalse(share.isEnabled, "A reviewed identity request must not bypass confirmation of the actual generated \(format) artifact.")
			let confirm = app.buttons["export.privacy.confirm"]
			let result = app.scrollViews.containing(.button, identifier: "export.privacy.confirm").firstMatch
			let preview = app.descendants(matching: .any).matching(identifier: "export.pagePreview").firstMatch
			XCTAssertTrue(preview.waitForExistence(timeout: 5), "Both PDF and ZIP must expose the real identity PDF preview before confirmation.")
			let navigation = app.navigationBars["材料包交付"]
			func previewFullyVisible() -> Bool {
				preview.isHittable && preview.frame.minY >= navigation.frame.maxY && preview.frame.maxY <= result.frame.maxY
			}
			for _ in 0..<12 where !previewFullyVisible() {
				let targetY = (navigation.frame.maxY + result.frame.maxY - preview.frame.height) / 2
				let delta = max(-180, min(180, targetY - preview.frame.minY))
				let start = result.coordinate(withNormalizedOffset: CGVector(dx: 0.05, dy: 0.55))
				let end = result.coordinate(withNormalizedOffset: CGVector(dx: 0.05, dy: 0.55 + delta / result.frame.height))
				start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.3)
			}
			XCTAssertTrue(previewFullyVisible(), "The actual identity PDF preview must be onscreen, independently of whether the confirmation button is enabled.")
			XCTAssertGreaterThan(Int(preview.value as? String ?? "") ?? 0, 0, "The native PDF preview must contain actual pages, not an empty failed document.")
			attachScreenshot(named: "Package \(format) Rendered Identity PDF Viewport")
			for _ in 0..<12 where !confirm.isHittable { swipeUpInExposedScrollArea(result, horizontalFraction: 0.05) }
			XCTAssertTrue(confirm.isHittable && confirm.isEnabled, "Only successful rendered file previews can enable confirmation for \(format).")
			attachScreenshot(named: "Package \(format) Actual Preview Before Privacy Confirmation")
			confirm.tap()
			for _ in 0..<5 where !share.isHittable { swipeUpInExposedScrollArea(result, horizontalFraction: 0.05) }
			XCTAssertTrue(share.isHittable && share.isEnabled)
			attachScreenshot(named: "Package \(format) Confirmed Delivery Actions")
			dismissPackageResultSheet()
		}
		app.navigationBars.buttons["BackButton"].tap()
		XCTAssertTrue(row.waitForExistence(timeout: 5), "Closing both results must preserve the package and return to its list.")
	}

	func testPackagePhotosSelectionBindsToChecklistItemAndPickerCanBeCancelledOnReentry() {
		let allowLabels = ["允许", "好", "Allow", "OK"]
		let photosPermission = addUIInterruptionMonitor(withDescription: "Photos add permission") { alert in
			let allow = alert.buttons.matching(NSPredicate(format: "label IN %@", allowLabels)).firstMatch
			guard allow.exists else { return false }
			allow.tap()
			return true
		}
		defer { removeUIInterruptionMonitor(photosPermission) }
		let id = launch(fixture: "packagePhotos")
		let systemAllow = XCUIApplication(bundleIdentifier: "com.apple.springboard").buttons.matching(NSPredicate(format: "label IN %@", allowLabels)).firstMatch
		if systemAllow.waitForExistence(timeout: 3) { systemAllow.tap() }
		app.buttons["办事材料包"].tap()
		app.buttons["packages.open.\(id.uuidString.lowercased())"].tap()
		XCTAssertTrue(app.scrollViews["packages.detail"].waitForExistence(timeout: 10))
		app.buttons["packages.purpose.confirm"].tap()

		let importMenu = app.buttons.matching(identifier: "扫描或导入材料").firstMatch
		func openPhotosPicker() {
			revealBySwipingUp(importMenu, in: app.scrollViews["packages.detail"], limit: 5)
			XCTAssertTrue(importMenu.isHittable)
			importMenu.tap()
			let photosQuery = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "从相册导入"))
			let photos = photosQuery.allElementsBoundByIndex.first(where: { $0.isHittable }) ?? photosQuery.firstMatch
			XCTAssertTrue(photos.waitForExistence(timeout: 5))
			XCTAssertTrue(photos.isHittable, "Choose a visible category action in the native package menu.")
			photos.tap()
		}

		openPhotosPicker()
		let newestPhoto = app.images.matching(identifier: "PXGGridLayout-Info").firstMatch
		let pickerBounds = app.frame
		let photoReady = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
			guard newestPhoto.exists, let frame = try? newestPhoto.snapshot().frame, !frame.isEmpty else { return false }
			return pickerBounds.contains(CGPoint(x: frame.midX, y: frame.midY))
		}, object: nil)
		let hasPhoto = XCTWaiter.wait(for: [photoReady], timeout: 90) == .completed
		let pickerTree = XCTAttachment(string: app.debugDescription)
		pickerTree.name = "Package Photos Picker Accessibility Tree"
		pickerTree.lifetime = .keepAlways
		add(pickerTree)
		attachScreenshot(named: "Package Photos Picker Synthetic Selection")
		XCTAssertTrue(hasPhoto, "The packagePhotos fixture must have saved its synthetic image into the simulator's Photos library before the picker opens.")
		newestPhoto.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
		let done = app.buttons.matching(NSPredicate(format: "label IN %@", ["Done", "完成"])).firstMatch
		XCTAssertTrue(done.waitForExistence(timeout: 5), "Selecting the synthetic image must expose the native Done action.")
		done.tap()

		let detail = app.scrollViews["packages.detail"]
		XCTAssertTrue(detail.waitForExistence(timeout: 10), "The actual Photos selection must return to package detail.")
		let pdf = app.buttons["packages.output.pdf"]
		revealBySwipingUp(pdf, in: detail, limit: 8)
		let importedSource = app.staticTexts["SYNTHETIC PACKAGE PROOF"]
		XCTAssertTrue(importedSource.waitForExistence(timeout: 60), "The selected image must appear as a source inside its required checklist entry.")
		attachScreenshot(named: "Package Photos Import Returned to Checklist")
		pdf.tap()
		XCTAssertFalse(app.buttons["packages.missing.continue"].waitForExistence(timeout: 3), "The newly required row must be satisfied by the selected photo before package delivery.")
		XCTAssertTrue(app.staticTexts["export.filename"].waitForExistence(timeout: 30), "The complete package must reach its generated result view.")
		XCTAssertFalse(app.staticTexts["packages.incomplete.summary"].exists)
		dismissPackageResultSheet()

		openPhotosPicker()
		cancelPhotosPicker()
		XCTAssertTrue(detail.waitForExistence(timeout: 10), "Cancelling the re-opened picker must return to the same checklist.")
		let ready = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
			importMenu.exists && importMenu.isEnabled && importMenu.isHittable
		}, object: nil)
		XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 30), .completed, "The import menu must be usable again after cancellation.")
		XCTAssertTrue(pdf.isEnabled, "Picker cancellation must release the operation so the package remains usable.")
		attachScreenshot(named: "Package Photos Picker Cancelled After Successful Import")
	}

	func testPackageItemDeleteRequiresExplicitConfirmationAndPreservesSource() {
		let id = launch(fixture: "packages")
		app.buttons["办事材料包"].tap()
		app.buttons["packages.open.\(id.uuidString.lowercased())"].tap()
		XCTAssertTrue(app.scrollViews["packages.detail"].waitForExistence(timeout: 10))
		let source = app.staticTexts["fixture-package-source"]
		XCTAssertTrue(source.waitForExistence(timeout: 5), "The linked source must be displayed before item removal.")
		let delete = app.buttons["packages.item.delete.request.1"]
		for _ in 0..<5 where !delete.isHittable { app.scrollViews["packages.detail"].swipeUp() }
		XCTAssertTrue(delete.isHittable)
		delete.tap()
		let removeDialog = app.otherElements["PopoverDismissRegion"]
		XCTAssertTrue(removeDialog.waitForExistence(timeout: 5), "The native destructive confirmation must be open before cancellation.")
		removeDialog.coordinate(withNormalizedOffset: CGVector(dx: 0.02, dy: 0.5)).tap()
		XCTAssertTrue(source.exists, "Cancel must leave the checklist item and linked source visible.")
		app.buttons["packages.item.delete.request.1"].tap()
		let confirmation = app.buttons.matching(identifier: "packages.item.delete.confirm").firstMatch
		XCTAssertTrue(confirmation.waitForExistence(timeout: 5))
		confirmation.tap()
		let sourceAssociationRemoved = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in !source.exists }, object: nil)
		XCTAssertEqual(XCTWaiter.wait(for: [sourceAssociationRemoved], timeout: 5), .completed, "Confirm must remove the item-to-source association from this checklist.")
		XCTAssertEqual(app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "packages.item.delete.request.")).count, 1, "Only the other checklist row should remain after deleting the linked row.")
		app.navigationBars.buttons["BackButton"].tap()
		app.navigationBars.buttons["BackButton"].tap()
		let scan = app.buttons["library.scan.\(id.uuidString.lowercased())"]
		XCTAssertTrue(scan.waitForExistence(timeout: 5))
		scan.tap()
		XCTAssertTrue(detailPageCount.waitForExistence(timeout: 30))
		XCTAssertEqual(detailPageCount.label, "1 页")
	}

	func testPackageCreateEditReorderAndDeletePreservesLinkedScan() {
		let id = launch(fixture: "packages")
		app.buttons["办事材料包"].tap()
		let draftName = "Task12 CRUD draft"
		replaceText(in: app.textFields["packages.name"], with: draftName)
		app.buttons["packages.create"].tap()
		app.buttons["packages.create.blank"].tap()
		let packageRow = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", draftName)).firstMatch
		XCTAssertTrue(packageRow.waitForExistence(timeout: 5), "Creating the blank checklist must produce a real package row.")
		packageRow.tap()
		XCTAssertTrue(app.scrollViews["packages.detail"].waitForExistence(timeout: 10))
		let editedName = "Task12 CRUD renamed"
		replaceTextAtFieldEnd(in: app.textFields["packages.name.edit"], with: editedName)
		app.buttons["packages.name.save"].tap()
		XCTAssertTrue(app.navigationBars[editedName].waitForExistence(timeout: 5), "Rename must update the actual package title.")
		let newItem = app.textFields["packages.item.new.title"]
		for title in ["Alpha item", "Beta item"] {
			replaceText(in: newItem, with: title)
			app.buttons["packages.item.add"].tap()
			XCTAssertTrue(app.textFields["packages.item.\(title == "Alpha item" ? 0 : 1).title"].waitForExistence(timeout: 5))
		}
		let beta = app.textFields["packages.item.1.title"]
		replaceTextAtFieldEnd(in: beta, with: "Beta revised")
		beta.typeText("\n")
		let moveAlphaDown = app.buttons["packages.item.0.moveDown"]
		XCTAssertTrue(moveAlphaDown.waitForExistence(timeout: 5))
		moveAlphaDown.tap()
		let firstItem = app.textFields["packages.item.0.title"]
		XCTAssertTrue(firstItem.waitForExistence(timeout: 5))
		XCTAssertEqual(firstItem.value as? String, "Beta revised", "Reordering must persist by displayed row position.")
		let sourceID = id.uuidString.lowercased()
		let chooseSource = app.buttons["packages.item.0.chooseSource"]
		for _ in 0..<5 where !chooseSource.isHittable { app.scrollViews["packages.detail"].swipeUp() }
		XCTAssertTrue(chooseSource.isHittable)
		chooseSource.tap()
		XCTAssertTrue(app.navigationBars["选择扫描件"].waitForExistence(timeout: 5))
		app.buttons["packages.source.select.\(sourceID)"].tap()
		let sourceTitle = app.staticTexts["fixture-package-source"]
		for _ in 0..<5 where !sourceTitle.exists { app.scrollViews["packages.detail"].swipeUp() }
		XCTAssertTrue(sourceTitle.waitForExistence(timeout: 5), "The existing scan must link to the newly created checklist item.")
		let deleteLinkedItem = app.buttons["packages.item.delete.request.0"]
		XCTAssertTrue(deleteLinkedItem.isHittable)
		deleteLinkedItem.tap()
		let itemConfirm = app.buttons.matching(identifier: "packages.item.delete.confirm").firstMatch
		XCTAssertTrue(itemConfirm.waitForExistence(timeout: 5))
		itemConfirm.tap()
		let associationRemoved = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in !sourceTitle.exists }, object: nil)
		XCTAssertEqual(XCTWaiter.wait(for: [associationRemoved], timeout: 5), .completed)
		XCTAssertEqual(app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "packages.item.delete.request.")).count, 1)
		let deletePackage = app.buttons["packages.delete.request"]
		if !deletePackage.isHittable { app.buttons["OverflowBarButtonItem"].tap() }
		XCTAssertTrue(deletePackage.isHittable)
		deletePackage.tap()
		let packageConfirm = app.buttons.matching(identifier: "packages.delete.confirm").firstMatch
		XCTAssertTrue(packageConfirm.waitForExistence(timeout: 5))
		packageConfirm.tap()
		XCTAssertFalse(app.buttons.matching(NSPredicate(format: "label CONTAINS %@", editedName)).firstMatch.waitForExistence(timeout: 3))
		app.navigationBars.buttons["BackButton"].tap()
		let sourceRow = app.buttons["library.scan.\(sourceID)"]
		XCTAssertTrue(sourceRow.waitForExistence(timeout: 5), "Deleting the checklist must leave its source scan in the library.")
		sourceRow.tap()
		XCTAssertTrue(detailPageCount.waitForExistence(timeout: 30))
		XCTAssertEqual(detailPageCount.label, "1 页", "Deleting checklist rows and the package must never delete its source scan.")
	}

	func testPackageTemplateIncludesUnsavedItemTitle() {
		let id = launch(fixture: "packages")
		app.buttons["办事材料包"].tap()
		let source = app.buttons["packages.open.\(id.uuidString.lowercased())"]
		XCTAssertTrue(source.waitForExistence(timeout: 5))
		source.tap()
		let template = app.textFields["packages.template.name"]
		XCTAssertTrue(template.waitForExistence(timeout: 5))
		replaceText(in: template, with: "QA Saved")
		let item = app.textFields["packages.item.0.title"]
		item.tap()
		item.typeText("XYZ")
		let draft = item.value as? String
		XCTAssertTrue(draft?.contains("XYZ") == true)
		app.buttons["packages.template.save"].tap()
		app.navigationBars.buttons["BackButton"].tap()
		replaceText(in: app.textFields["packages.name"], with: "Fresh package")
		app.buttons["packages.create"].tap()
		let saved = app.buttons["packages.template.saved.QA Saved"]
		XCTAssertTrue(saved.waitForExistence(timeout: 5))
		saved.tap()
		let row = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Fresh package")).firstMatch
		XCTAssertTrue(row.waitForExistence(timeout: 5))
		row.tap()
		XCTAssertTrue(item.waitForExistence(timeout: 5))
		XCTAssertEqual(item.value as? String, draft)
	}

	func testSavedPackageTemplateSurvivesAppRestartAndCreatesFreshChecklist() {
		_ = launch(fixture: "packages")
		app.buttons["办事材料包"].tap()
		replaceText(in: app.textFields["packages.name"], with: "Template source package")
		app.buttons["packages.create"].tap()
		app.buttons["packages.create.blank"].tap()
		app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Template source package")).firstMatch.tap()
		let newItem = app.textFields["packages.item.new.title"]
		for (title, index) in [("驾照", 0), ("验车照片", 1)] {
			replaceText(in: newItem, with: title)
			app.buttons["packages.item.add"].tap()
			XCTAssertTrue(app.textFields["packages.item.\(index).title"].waitForExistence(timeout: 5))
		}
		let detail = app.scrollViews["packages.detail"]
		for _ in 0..<6 where !app.textFields["packages.template.name"].isHittable { detail.swipeDown() }
		replaceText(in: app.textFields["packages.template.name"], with: "交接模板")
		app.buttons["packages.template.save"].tap()
		XCTAssertTrue(app.buttons["packages.template.save"].exists, "Saving stores structure only and leaves the source package open.")
		app.navigationBars.buttons["BackButton"].tap()
		app.terminate()
		app.launch()
		XCTAssertTrue(app.buttons["办事材料包"].waitForExistence(timeout: 10))
		app.buttons["办事材料包"].tap()
		replaceText(in: app.textFields["packages.name"], with: "Fresh package")
		app.buttons["packages.create"].tap()
		let savedTemplate = app.buttons["packages.template.saved.交接模板"]
		XCTAssertTrue(savedTemplate.waitForExistence(timeout: 5), "Saved custom templates must remain available after relaunch.")
		savedTemplate.tap()
		let row = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Fresh package")).firstMatch
		XCTAssertTrue(row.waitForExistence(timeout: 5))
		row.tap()
		XCTAssertTrue(app.textFields["packages.item.0.title"].waitForExistence(timeout: 5))
		XCTAssertEqual(app.textFields["packages.item.0.title"].value as? String, "驾照")
		XCTAssertEqual(app.textFields["packages.item.1.title"].value as? String, "验车照片")
		XCTAssertFalse(app.staticTexts["fixture-package-source"].exists, "Reusing structure never copies a source association.")
		attachScreenshot(named: "Task12 Saved Template Reused After Restart")
	}

	func testOCRPausePreservesCommittedPagesAndResumesRemainingPages() throws {
		let id = launch(fixture: "ocrCancellation")
		openScan(id.uuidString)
		let recognize = app.buttons["ocr.start"]
		XCTAssertTrue(recognize.waitForExistence(timeout: 5))
		recognize.tap()
		let committedProgress = app.staticTexts.matching(NSPredicate(format: "identifier == %@ AND label MATCHES %@", "ocr.progress.count", ".*成功保存 [1-9][0-9]* 页.*")).firstMatch
		XCTAssertTrue(committedProgress.waitForExistence(timeout: 45), "The ocrCancellation fixture holds recognition after its first committed page, so the pause window must always be reached.")
		let cancel = app.buttons["ocr.progress.cancel"]
		XCTAssertTrue(cancel.isHittable, "Pause is offered while actual multi-page recognition is running.")
		let progressBeforeCancel = committedProgress.label
		let observedCounts = progressBeforeCancel.split { !$0.isNumber }.compactMap { Int($0) }
		XCTAssertEqual(observedCounts.count, 3, "The progress label must contain processed, total, and committed counts: \(progressBeforeCancel)")
		XCTAssertEqual(observedCounts[1], 30)
		XCTAssertGreaterThan(observedCounts[2], 0, "Pause must follow a durable page commit.")
		XCTAssertLessThan(observedCounts[0], observedCounts[1], "Pause must occur before OCR completes all pages.")
		XCTAssertLessThan(observedCounts[2], observedCounts[1], "Pause must occur before all pages are committed.")
		cancel.tap()
		app.navigationBars.buttons["BackButton"].tap()
		let resume = app.buttons["library.task.ocr.resume"]
		XCTAssertTrue(resume.waitForExistence(timeout: 10), "User pause must leave the OCR checkpoint resumable.")
		let savedStatus = app.staticTexts["library.task.ocr.status"]
		XCTAssertTrue(savedStatus.waitForExistence(timeout: 5))
		let pausedCounts = savedStatus.label.split { !$0.isNumber }.compactMap { Int($0) }
		guard pausedCounts.count == 2 else {
			XCTFail("The paused card must report its authoritative committed prefix and total: \(savedStatus.label)")
			return
		}
		XCTAssertGreaterThanOrEqual(pausedCounts[0], observedCounts[2], "A commit already beyond the durable save boundary may finish while Pause reaches the queue; the checkpoint must not lose a commit already observed before tapping.")
		XCTAssertEqual(pausedCounts[1], 30)
		XCTAssertLessThan(pausedCounts[0], pausedCounts[1], "The user pause must remain distinguishable from natural completion.")
		XCTAssertTrue(progressBeforeCancel.contains("成功保存"))
		let pausedStatus = savedStatus.label
		app.terminate()
		app.launch()
		XCTAssertTrue(app.staticTexts["library.task.ocr.status"].waitForExistence(timeout: 15), "A process restart must restore the paused OCR checkpoint.")
		XCTAssertEqual(app.staticTexts["library.task.ocr.status"].label, pausedStatus, "Restart must preserve exactly the same completed-page checkpoint.")
		resume.tap()
		openScan(id.uuidString)
		let completed = app.staticTexts["ocr.progress.completed"]
		XCTAssertTrue(completed.waitForExistence(timeout: 600), "Wait for the resumed recognition to report its final count.")
		XCTAssertTrue(completed.label.contains("成功保存 30/30") || completed.label.contains("saved 30/30"), "The resumed OCR task must process and durably commit every source page: \(completed.label)")
		let lastLine = app.staticTexts["OCR PAGE 30"]
		for _ in 0..<12 {
			if lastLine.exists { break }
			app.swipeUp()
		}
		XCTAssertTrue(lastLine.waitForExistence(timeout: 30), "Completion must include freshly recognized text from the last page, not only a terminal counter.")
	}

	func testExportPreparationCanBeCanceledWithoutShareableArtifact() throws {
		let id = launch(fixture: "exportCancellation")
		openScan(id.uuidString)
		openExportFromDetail()
		XCTAssertTrue(app.navigationBars["预览与导出"].waitForExistence(timeout: 10) || app.navigationBars["Preview and Export"].waitForExistence(timeout: 3), "The real export sheet must open before measuring progress.")
		let cancel = app.buttons["export.progress.cancel"]
		XCTAssertTrue(cancel.waitForExistence(timeout: 15), "The exportCancellation fixture holds preparation after its first page, so the in-flight cancel control must always appear.")
		revealBySwipingUp(cancel, in: app.scrollViews.firstMatch, limit: 8)
		XCTAssertTrue(cancel.isHittable, "Cancel is available during actual multi-page preparation.")
		attachScreenshot(named: "Task12 Export Preparation In Flight")
		cancel.tap()
		attachScreenshot(named: "Task12 Export Preparation Canceled")
		let canceledStatus = app.staticTexts.matching(identifier: "export.status").firstMatch
		XCTAssertTrue(canceledStatus.waitForExistence(timeout: 10))
		XCTAssertTrue(canceledStatus.label.contains("已取消"))
		XCTAssertFalse(app.staticTexts["export.actualSize"].exists, "Canceled work must not publish a shareable artifact.")
		XCTAssertFalse(app.descendants(matching: .any).matching(identifier: "export.pagePreview").firstMatch.exists)
		app.buttons["export.close"].tap()
		XCTAssertTrue(app.navigationBars.buttons["BackButton"].waitForExistence(timeout: 10), "Closing export returns to the original scan detail.")
		app.navigationBars.buttons["BackButton"].tap()
		let resume = app.buttons["library.task.export.resume"]
		revealBySwipingUp(resume, in: app.scrollViews.firstMatch, limit: 8)
		XCTAssertTrue(resume.waitForExistence(timeout: 10) && resume.isHittable, "Canceled export parameters remain available from the library for recovery.")
	}

	func testReceiptsFixtureOpensLedgerAndEditor() {
		let id = launch(fixture: "receipts")
		let receipts = app.buttons["library.receipts"]
		XCTAssertTrue(receipts.waitForExistence(timeout: 5))
		receipts.tap()
		XCTAssertTrue(app.navigationBars["收据台账"].waitForExistence(timeout: 10) || app.navigationBars["Receipt ledger"].waitForExistence(timeout: 3))
		let edit = app.buttons["receipts.edit.\(id.uuidString.lowercased())"]
		XCTAssertTrue(edit.waitForExistence(timeout: 10))
		edit.firstMatch.tap()
		XCTAssertTrue(app.textFields["receipts.editor.merchant"].waitForExistence(timeout: 5))
		XCTAssertTrue(app.buttons["receipts.editor.cancel"].exists)
		replaceText(in: app.textFields["receipts.editor.merchant"], with: "Draft merchant")
		app.buttons["receipts.editor.original"].tap()
		let previewBack = app.buttons["scan.preview.back"]
		XCTAssertTrue(previewBack.waitForExistence(timeout: 10) || app.staticTexts["receipts.editor.original.unavailable"].waitForExistence(timeout: 1), "The original preview must either show a protected page or report an explicit access/revision failure.")
		attachScreenshot(named: "Task12 Receipt Original Compared")
		XCTAssertTrue(previewBack.exists, "The real original source page must be visible, not an empty or unavailable sheet.")
		XCTAssertTrue(app.images["scan.preview.original.image"].waitForExistence(timeout: 5), "The actual receipt image must be visible in read-only mode.")
		let originalScroll = app.scrollViews["scan.preview.original.scroll"]
		XCTAssertTrue(originalScroll.exists, "The long original receipt must remain scrollable at the phone viewport size.")
		for _ in 0..<4 { originalScroll.swipeUp() }
		attachScreenshot(named: "Task12 Receipt Original Scrolled Through Footer")
		previewBack.tap()
		XCTAssertEqual(app.textFields["receipts.editor.merchant"].value as? String, "Draft merchant", "Opening and closing the original image must preserve the uncommitted draft.")
		attachScreenshot(named: "Task12 Receipt Editor")
		app.buttons["receipts.confirm.\(id.uuidString.lowercased())"].tap()
		XCTAssertTrue(app.navigationBars["收据台账"].exists || app.navigationBars["Receipt ledger"].exists)
		XCTAssertTrue(app.staticTexts["receipts.row.merchant.\(id.uuidString.lowercased())"].exists)
		let receiptAmount = app.staticTexts["receipts.row.details.\(id.uuidString.lowercased())"]
		XCTAssertTrue(receiptAmount.waitForExistence(timeout: 5), "The confirmed ledger row must expose its displayed test amount.")
		XCTAssertEqual(Decimal(string: receiptAmount.label), Decimal(string: "12.30"), "The visible amount may normalize trailing zeroes but must retain the same decimal value.")
		let calendar = Calendar.current
		let currentMonthStart = calendar.dateInterval(of: .month, for: Date())?.start ?? Date()
		let previousMonthStart = calendar.date(byAdding: .month, value: -1, to: currentMonthStart) ?? currentMonthStart
		let previousMonthFixtureDate = calendar.date(byAdding: .day, value: 1, to: previousMonthStart) ?? previousMonthStart
		let currentMonthFixtureDate = calendar.date(byAdding: .day, value: 1, to: currentMonthStart) ?? currentMonthStart
		let dateFormatter = DateFormatter()
		dateFormatter.locale = Locale(identifier: "zh_CN")
		dateFormatter.calendar = calendar
		dateFormatter.timeZone = calendar.timeZone
		dateFormatter.dateFormat = "M月d日"
		let previousMonthDayLabel = dateFormatter.string(from: previousMonthFixtureDate)
		let currentMonthDayLabel = dateFormatter.string(from: currentMonthFixtureDate)
		dateFormatter.dateFormat = "yyyy年M月"
		let currentMonthHeader = dateFormatter.string(from: currentMonthStart)
		let monthPicker = app.datePickers["receipts.month"]
		XCTAssertTrue(monthPicker.waitForExistence(timeout: 5))
		monthPicker.tap()
		let previousMonth = app.buttons["DatePicker.PreviousMonth"]
		XCTAssertTrue(previousMonth.waitForExistence(timeout: 5))
		previousMonth.tap()
		let previousMonthDay = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] %@", previousMonthDayLabel)).firstMatch
		XCTAssertTrue(previousMonthDay.waitForExistence(timeout: 5), "Choose a real day in the previous calendar month to commit the DatePicker selection.")
		previousMonthDay.tap()
		let previousID = "00000000-0000-0000-0000-000000000005"
		XCTAssertTrue(app.staticTexts["receipts.row.merchant.\(previousID)"].waitForExistence(timeout: 5))
		XCTAssertFalse(app.staticTexts["receipts.row.merchant.\(id.uuidString.lowercased())"].exists)
		let selectedPreviousMonth = XCTAttachment(data: XCUIScreen.main.screenshot().pngRepresentation, uniformTypeIdentifier: "public.png")
		selectedPreviousMonth.name = "Task12 Receipt Previous Month Selected"
		add(selectedPreviousMonth)
		let pickerTree = XCTAttachment(string: app.debugDescription)
		pickerTree.name = "Task12 Receipt DatePicker After Selection"
		add(pickerTree)
		if app.datePickers.count == 1 {
			XCTAssertTrue(monthPicker.isHittable, "A collapsed month filter must remain directly reachable.")
			monthPicker.tap()
		}
		let nextMonth = app.buttons["DatePicker.NextMonth"]
		XCTAssertTrue(nextMonth.waitForExistence(timeout: 5))
		nextMonth.tap()
		let currentMonth = app.buttons["DatePicker.Show"]
		XCTAssertTrue((currentMonth.value as? String ?? "").contains(currentMonthHeader), "The expanded DatePicker must navigate to the current calendar month before selection.")
		let currentMonthDay = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] %@", currentMonthDayLabel)).firstMatch
		XCTAssertTrue(currentMonthDay.waitForExistence(timeout: 5), "Return the filter by selecting a real day in the current calendar month.")
		currentMonthDay.tap()
		let exportReceipts = app.buttons["receipts.export"]
		let ledgerTitle = app.navigationBars["收据台账"].staticTexts["收据台账"]
		let englishLedgerTitle = app.navigationBars["Receipt ledger"].staticTexts["Receipt ledger"]
		if ledgerTitle.exists { ledgerTitle.tap() } else { englishLedgerTitle.tap() }
		let calendarDismissed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in exportReceipts.isHittable }, object: nil)
		XCTAssertEqual(XCTWaiter.wait(for: [calendarDismissed], timeout: 5), .completed, "Tapping the neutral ledger title must dismiss the native calendar before receipt export.")
		XCTAssertTrue(exportReceipts.isHittable)
		exportReceipts.tap()
		XCTAssertTrue(app.staticTexts["export.actualSize"].firstMatch.waitForExistence(timeout: 30))
		XCTAssertGreaterThanOrEqual(app.staticTexts.matching(identifier: "export.actualSize").count, 2, "CSV and ZIP must both have actual files.")
		attachScreenshot(named: "Task12 Receipt CSV And ZIP Preview")
		app.buttons["receipts.result.close"].tap()
		XCTAssertTrue(app.navigationBars["收据台账"].exists || app.navigationBars["Receipt ledger"].exists)
		let ledgerBack = app.navigationBars.buttons["BackButton"]
		XCTAssertTrue(ledgerBack.waitForExistence(timeout: 5))
		ledgerBack.tap()
		XCTAssertTrue(app.buttons["library.receipts"].waitForExistence(timeout: 5), "Back must return to the same library home.")
	}

	func testReceiptEditPreservesExportExclusion() {
		let id = launch(fixture: "receipts").uuidString.lowercased()
		app.buttons["library.receipts"].tap()
		let edit = app.buttons["receipts.edit.\(id)"].firstMatch
		XCTAssertTrue(edit.waitForExistence(timeout: 8))
		edit.tap()
		let confirm = app.buttons["receipts.confirm.\(id)"]
		XCTAssertTrue(confirm.waitForExistence(timeout: 5))
		confirm.tap()
		let exclude = app.buttons["从导出清单排除"].firstMatch
		XCTAssertTrue(exclude.waitForExistence(timeout: 5))
		exclude.tap()
		let include = app.buttons["加入导出清单"].firstMatch
		XCTAssertTrue(include.waitForExistence(timeout: 5))
		let export = app.buttons["receipts.export"]
		XCTAssertFalse(export.isEnabled)
		edit.tap()
		XCTAssertTrue(confirm.waitForExistence(timeout: 5))
		replaceTextAtFieldEnd(in: app.textFields["receipts.editor.merchant"], with: "Updated merchant")
		confirm.tap()
		XCTAssertTrue(edit.waitForExistence(timeout: 5))
		XCTAssertEqual(app.staticTexts["receipts.row.merchant.\(id)"].label, "Updated merchant")
		XCTAssertTrue(include.waitForExistence(timeout: 5))
		XCTAssertFalse(export.isEnabled)
		include.tap()
		XCTAssertTrue(export.isEnabled)
	}

	func testTaskRecoveryFixtureShowsUnavailableAndResumableChoices() {
		let id = launch(fixture: "taskRecovery", largeText: true)
		XCTAssertTrue(app.staticTexts["library.task.unavailable"].waitForExistence(timeout: 10))
		XCTAssertTrue(app.textFields["library.search"].isHittable, "The recovery card must not cover search at accessibility text size.")
		XCTAssertTrue(app.buttons["办事材料包"].isHittable, "The recovery card must not cover the document-package entry.")
		XCTAssertTrue(app.buttons["library.task.next"].exists)
		app.buttons["library.task.next"].tap()
		XCTAssertTrue(app.buttons["library.task.resume"].waitForExistence(timeout: 5))
		XCTAssertTrue(app.staticTexts["library.task.counter"].label.contains("2 / 3"))
		XCTAssertTrue(app.staticTexts["library.task.status"].label.contains("2 个来源"), "The staged source and two missing slots must be clearly counted.")
		XCTAssertFalse(app.buttons["library.task.resume"].isEnabled, "Missing source slots must not enter an import that immediately pauses.")
		XCTAssertTrue(app.staticTexts["library.task.needsSources"].exists, "Home must explain how to enable import by supplying the missing sources.")
		attachScreenshot(named: "Missing Sources Explain Disabled Resume")
		let partialFinish = app.buttons["library.task.partialFinish"]
		XCTAssertTrue(partialFinish.waitForExistence(timeout: 5))
		partialFinish.tap()
		attachScreenshot(named: "Task12 Partial Import Confirmation")
		let popoverDismissRegion = app.otherElements["PopoverDismissRegion"]
		XCTAssertTrue(popoverDismissRegion.waitForExistence(timeout: 5), "The native confirmation popover must provide its system dismissal region at accessibility text size.")
		popoverDismissRegion.coordinate(withNormalizedOffset: CGVector(dx: 0.02, dy: 0.5)).tap()
		XCTAssertTrue(app.buttons["library.task.resume"].waitForExistence(timeout: 5), "Cancel must leave the partially acquired import resumable.")
		XCTAssertTrue(app.buttons["library.task.partialFinish"].exists, "Cancel must preserve the acquired source and missing-slot choice.")
		XCTAssertTrue(app.staticTexts["library.task.status"].label.contains("2 个来源"), "Dismiss must leave both unacquired source slots unchanged.")
		XCTAssertFalse(app.buttons["library.task.resume"].isEnabled, "Cancelling partial completion must preserve the missing-source guard.")
		app.buttons["library.task.next"].tap()
		XCTAssertTrue(app.staticTexts["library.task.counter"].label.contains("3 / 3"))
		XCTAssertTrue(app.staticTexts["library.task.status"].label.contains("0 页"), "The staged PDF should remain an uncommitted source until the user continues.")
		XCTAssertTrue(app.buttons["library.task.resume"].isHittable, "The staged PDF must still be resumable.")
		XCTAssertTrue(app.buttons["library.task.resume"].isEnabled, "A fully acquired task must remain resumable.")
		app.buttons["library.task.previous"].tap()
		app.buttons["library.task.previous"].tap()
		XCTAssertTrue(app.staticTexts["library.task.counter"].label.contains("1 / 3"))
		let exportResume = app.buttons["library.task.export.resume"]
		for _ in 0..<6 where !exportResume.isHittable { app.scrollViews.firstMatch.swipeUp() }
		XCTAssertTrue(exportResume.isHittable, "An existing import task must not hide a distinct pending export task.")
		attachScreenshot(named: "Task12 Import And Export Recovery")
		let ocrResume = app.buttons["library.task.ocr.resume"]
		for _ in 0..<6 where !ocrResume.isHittable { app.scrollViews.firstMatch.swipeUp() }
		XCTAssertTrue(ocrResume.isHittable, "An existing import task must not hide a distinct pending OCR task.")
		attachScreenshot(named: "Task12 OCR Recovery Beside Import")
		app.scrollViews.firstMatch.swipeDown()
		app.terminate()
		app.launch()
		let consent = app.buttons["library.consent.agree"]
		if consent.waitForExistence(timeout: 3) { consent.tap() }
		XCTAssertTrue(app.staticTexts["library.task.unavailable"].waitForExistence(timeout: 10) || app.buttons["library.task.resume"].waitForExistence(timeout: 3))
		let libraryScroll = app.scrollViews.firstMatch
		let restoredScan = app.buttons["library.scan.\(id.uuidString.lowercased())"]
		for _ in 0..<8 where !restoredScan.isHittable { libraryScroll.swipeUp() }
		XCTAssertTrue(restoredScan.isHittable, "A same-run relaunch must reuse the isolated seeded scan.")
		for _ in 0..<8 where !app.staticTexts["library.task.counter"].isHittable { libraryScroll.swipeDown() }
		let resumedExport = app.buttons["library.task.export.resume"]
		for _ in 0..<6 where !resumedExport.isHittable { app.scrollViews.firstMatch.swipeUp() }
		XCTAssertTrue(resumedExport.isHittable, "The other task kind must remain reachable after same-run restart.")
		let resumedOCR = app.buttons["library.task.ocr.resume"]
		for _ in 0..<6 where !resumedOCR.isHittable { libraryScroll.swipeDown() }
		XCTAssertTrue(resumedOCR.isHittable, "The OCR task kind must remain reachable after same-run restart.")
		let recoveredImportCounter = app.staticTexts["library.task.counter"]
		XCTAssertTrue(recoveredImportCounter.exists, "All three import checkpoints must survive a same-run restart.")
		attachScreenshot(named: "Task12 Mixed Recovery Same Run Restart")
		let recoveryExportButton = app.buttons["library.task.export.resume"]
		for _ in 0..<10 where !recoveryExportButton.isHittable { app.scrollViews.firstMatch.swipeUp() }
		XCTAssertTrue(recoveryExportButton.isHittable)
		recoveryExportButton.tap()
		XCTAssertTrue(app.staticTexts["export.actualSize"].firstMatch.waitForExistence(timeout: 30), "Opening the export checkpoint must reach the real generated artifact.")
		attachScreenshot(named: "Task12 Resumed Export Result")
		app.buttons["export.close"].tap()
		XCTAssertTrue(app.navigationBars["扫描件"].exists || app.navigationBars["Scan"].exists, "Closing resumed export must return to its scan detail.")
		XCTAssertEqual(app.staticTexts["scan.pageCount"].label, "1 页", "The resumed export keeps the original fixture scan intact.")
		let detailBack = app.buttons["返回扫描件列表"]
		XCTAssertTrue(detailBack.waitForExistence(timeout: 5))
		detailBack.tap()
		XCTAssertTrue(app.textFields["library.search"].waitForExistence(timeout: 5), "Back from resumed export must return to the library.")
		let freshConfirmationOCR = app.buttons["library.task.ocr.resume"]
		for _ in 0..<8 where !freshConfirmationOCR.isHittable { app.scrollViews.firstMatch.swipeUp() }
		XCTAssertTrue(freshConfirmationOCR.isHittable)
		freshConfirmationOCR.tap()
		XCTAssertTrue(app.navigationBars["页面整理"].waitForExistence(timeout: 10) || app.navigationBars["Pages"].waitForExistence(timeout: 3), "The recovery action must reach page tools through the real scan-detail route.")
		let rescanConfirmation = app.alerts["重新识别文字？"]
		XCTAssertTrue(rescanConfirmation.waitForExistence(timeout: 10), "The fixture's manual OCR correction must require a fresh replacement confirmation.")
		attachScreenshot(named: "Task12 Rescan Confirmation From OCR Recovery")
		rescanConfirmation.buttons["取消"].firstMatch.tap()
		XCTAssertFalse(rescanConfirmation.exists, "Cancel must close the rescan confirmation without queuing OCR.")
		XCTAssertTrue(app.buttons["pages.page.1"].exists, "Cancel must leave the same destination page editor open.")
		app.navigationBars.buttons["BackButton"].tap()
		XCTAssertEqual(app.staticTexts["scan.pageCount"].label, "1 页", "Back after cancel returns to the same destination scan detail.")
		app.buttons["返回扫描件列表"].tap()
		XCTAssertTrue(freshConfirmationOCR.waitForExistence(timeout: 5), "Cancel plus Back must preserve the pending OCR checkpoint for an explicit later action.")
	}

	func testOCREditorDiscardsDraftOnBackgroundAndReopensPersistedText() {
		let id = launch(fixture: "pages")
		openScan(id.uuidString)
		openPageEditorFromDetail()
		let edit = app.buttons["pages.ocr.edit.1"]
		XCTAssertTrue(edit.waitForExistence(timeout: 5))
		edit.tap()
		let field = app.textFields.matching(NSPredicate(format: "identifier BEGINSWITH %@", "pages.ocr.corrected.1.")).firstMatch
		XCTAssertTrue(field.waitForExistence(timeout: 5))
		let persisted = field.value as? String
		replaceText(in: field, with: "UNSAVED PRIVATE DRAFT")
		attachScreenshot(named: "OCR Editor Unsaved Draft Before Background")
		XCTAssertEqual(sendAppToBackground(), .completed, "Exercise a real background transition before returning; current state: \(app.state.rawValue).")
		app.activate()
		let dismissed = XCTNSPredicateExpectation(predicate: NSPredicate { [weak self] _, _ in
			guard let self else { return false }
			return !self.app.navigationBars["OCR 纠错"].exists && !self.app.navigationBars["Edit OCR"].exists
		}, object: nil)
		let didDismiss = XCTWaiter.wait(for: [dismissed], timeout: 5) == .completed
		attachScreenshot(named: "OCR Editor State After Background")
		XCTAssertTrue(didDismiss, "The stale editor must close after the scene transition settles.")
		XCTAssertFalse(app.textFields.matching(NSPredicate(format: "value == %@", "UNSAVED PRIVATE DRAFT")).firstMatch.exists)
		if !edit.exists {
			if app.buttons["library.scan.\(id.uuidString.lowercased())"].exists { openScan(id.uuidString) }
			openPageEditorFromDetail()
		}
		XCTAssertTrue(edit.waitForExistence(timeout: 5))
		edit.tap()
		XCTAssertTrue(field.waitForExistence(timeout: 5))
		XCTAssertEqual(field.value as? String, persisted)
		attachScreenshot(named: "OCR Editor Reopened Persisted Text")
		app.navigationBars.buttons["取消"].firstMatch.tap()
		XCTAssertTrue(edit.waitForExistence(timeout: 5))
	}

	func testControlCenterKeepsUnsavedOCRCorrection() {
		let id = launch(fixture: "pages")
		openScan(id.uuidString)
		openPageEditorFromDetail()
		let edit = app.buttons["pages.ocr.edit.1"]
		edit.tap()
		let field = app.textFields.matching(NSPredicate(format: "identifier BEGINSWITH %@", "pages.ocr.corrected.1.")).firstMatch
		XCTAssertTrue(field.waitForExistence(timeout: 5))
		replaceText(in: field, with: "CONTROL CENTER DRAFT")
		XCTAssertEqual(field.value as? String, "CONTROL CENTER DRAFT")
		toggleControlCenter()
		XCTAssertTrue(field.waitForExistence(timeout: 10))
		XCTAssertEqual(field.value as? String, "CONTROL CENTER DRAFT")
		attachScreenshot(named: "OCR Draft After Control Center")
		app.buttons["pages.ocr.save"].tap()
		XCTAssertTrue(edit.waitForExistence(timeout: 5), "Saving the restored draft must return to the same page tools.")
		edit.tap()
		XCTAssertTrue(field.waitForExistence(timeout: 5))
		XCTAssertEqual(field.value as? String, "CONTROL CENTER DRAFT")
	}

	func testControlCenterKeepsUnsavedReceipt() {
		let id = launch(fixture: "receipts")
		app.buttons["library.receipts"].tap()
		let edit = app.buttons["receipts.edit.\(id.uuidString.lowercased())"].firstMatch
		XCTAssertTrue(edit.waitForExistence(timeout: 10))
		edit.tap()
		let merchant = app.textFields["receipts.editor.merchant"]
		XCTAssertTrue(merchant.waitForExistence(timeout: 5))
		replaceText(in: merchant, with: "Control Center Merchant")
		XCTAssertEqual(merchant.value as? String, "Control Center Merchant")
		toggleControlCenter()
		XCTAssertTrue(merchant.waitForExistence(timeout: 10))
		XCTAssertEqual(merchant.value as? String, "Control Center Merchant")
		attachScreenshot(named: "Receipt Draft After Control Center")
		app.buttons["receipts.editor.cancel"].tap()
		XCTAssertTrue(app.navigationBars["收据台账"].waitForExistence(timeout: 5))
	}

	private func toggleControlCenter() {
		let top = app.coordinate(withNormalizedOffset: CGVector(dx: 0.96, dy: 0.006))
		let middle = app.coordinate(withNormalizedOffset: CGVector(dx: 0.96, dy: 0.56))
		top.press(forDuration: 0.05, thenDragTo: middle)
		let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
		let systemOverlay = springboard.buttons.matching(NSPredicate(format: "label IN %@", ["添加控制", "Add Controls"])).firstMatch
		XCTAssertTrue(systemOverlay.waitForExistence(timeout: 5), "Control Center must actually appear.")
		let bottom = springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.994))
		let destination = springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.47))
		bottom.press(forDuration: 0.05, thenDragTo: destination)
	}

	func testOCRRevisionDuringOpenEditorDismissesOnlyTheStaleDraft() throws {
		launch(fixture: "ocrRevisionRace")
		let resumeOCR = app.buttons["library.task.ocr.resume"]
		XCTAssertTrue(resumeOCR.waitForExistence(timeout: 10))
		resumeOCR.tap()
		let confirmation = app.alerts["重新识别文字？"]
		XCTAssertTrue(confirmation.waitForExistence(timeout: 10))
		confirmation.buttons["重新识别"].tap()
		let editOCR = app.buttons["pages.ocr.edit.1"]
		XCTAssertTrue(editOCR.waitForExistence(timeout: 5), "The confirmed recognition runs from the real recovery action and leaves page tools available.")
		editOCR.tap()
		let editorNavigation = app.navigationBars["OCR 纠错"]
		XCTAssertTrue(editorNavigation.waitForExistence(timeout: 5) || app.navigationBars["Edit OCR"].waitForExistence(timeout: 3))
		let manualCorrection = app.textFields.matching(NSPredicate(format: "identifier BEGINSWITH %@", "pages.ocr.corrected.1.")).firstMatch
		XCTAssertTrue(manualCorrection.waitForExistence(timeout: 5))
		let releaseOCR = app.buttons["ocr.revisionRace.release"]
		XCTAssertTrue(releaseOCR.waitForExistence(timeout: 10), "The real Vision request must reach its fixture gate while the editor draft is open.")
		XCTAssertEqual(manualCorrection.value as? String, "Recovery fixture manual correction")
		XCTAssertTrue(manualCorrection.isEnabled, "The persisted draft must remain editable before OCR commits.")
		attachScreenshot(named: "Task12 OCR Editor During Confirmed Recognition")
		releaseOCR.tap()
		let staleEditorDismissed = XCTNSPredicateExpectation(predicate: NSPredicate { [weak self] _, _ in
			guard let self else { return false }
			return !self.app.navigationBars["OCR 纠错"].exists && !self.app.navigationBars["Edit OCR"].exists
		}, object: nil)
		XCTAssertEqual(XCTWaiter.wait(for: [staleEditorDismissed], timeout: 120), .completed, "A confirmed contentRevision change must dismiss the stale draft sheet.")
		XCTAssertTrue(app.buttons["pages.page.1"].waitForExistence(timeout: 30), "The replacement result returns to the same page tools without discarding the scan.")
		attachScreenshot(named: "Task12 OCR Stale Draft Dismissed")
	}

	func testLibraryToolsMoveAndRemoveFolderWithoutDeletingScan() {
		let id = launch(fixture: "libraryTools")
		let tools = app.buttons["library.tools.open"]
		for _ in 0..<6 where !tools.isHittable { app.scrollViews.firstMatch.swipeUp() }
		XCTAssertTrue(tools.isHittable)
		tools.tap()
		XCTAssertTrue(app.navigationBars["资料夹与标签"].waitForExistence(timeout: 10) || app.navigationBars["Folders & tags"].waitForExistence(timeout: 3))
		let newFolderName = app.textFields["library.folder.newName"]
		XCTAssertTrue(newFolderName.waitForExistence(timeout: 5))
		replaceText(in: newFolderName, with: "Task12 working folder")
		let doneKey = app.keyboards.buttons["完成"]
		let englishDoneKey = app.keyboards.buttons["Done"]
		if doneKey.exists { doneKey.tap() }
		else if englishDoneKey.exists { englishDoneKey.tap() }
		app.buttons["library.folder.add"].tap()
		let folderDraft = app.textFields.matching(NSPredicate(format: "identifier BEGINSWITH %@", "library.folder.name.")).firstMatch
		XCTAssertTrue(folderDraft.waitForExistence(timeout: 5))
		replaceTextAtFieldEnd(in: folderDraft, with: "Task12 renamed folder")
		XCTAssertEqual(folderDraft.value as? String, "Task12 renamed folder", "Do not save a partially replaced TextField value.")
		let folderID = folderDraft.identifier.replacingOccurrences(of: "library.folder.name.", with: "")
		let saveFolderName = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "library.folder.saveName.")).firstMatch
		XCTAssertTrue(saveFolderName.waitForExistence(timeout: 5))
		saveFolderName.tap()
		let savedFolderName = app.textFields["library.folder.name.\(folderID)"]
		XCTAssertTrue(savedFolderName.waitForExistence(timeout: 5), "Saving the renamed folder must not remove its row or change the Form's current selection.")
		XCTAssertEqual(savedFolderName.value as? String, "Task12 renamed folder")
		replaceTextAtFieldEnd(in: savedFolderName, with: "")
		XCTAssertTrue((savedFolderName.value as? String ?? "").isEmpty || savedFolderName.value as? String == savedFolderName.placeholderValue)
		app.buttons["library.folder.saveName.\(folderID)"].tap()
		let saveValidation = app.alerts["保存失败"]
		XCTAssertTrue(saveValidation.waitForExistence(timeout: 5), "An invalid folder-name save must report the failure without discarding the draft.")
		attachScreenshot(named: "Task12 Folder Invalid Save Draft Preserved")
		saveValidation.buttons["好"].tap()
		XCTAssertTrue((savedFolderName.value as? String ?? "").isEmpty || savedFolderName.value as? String == savedFolderName.placeholderValue,
			"Dismissing the validation error must preserve the user's empty invalid draft for correction.")
		replaceTextAtFieldEnd(in: savedFolderName, with: "Task12 renamed folder")
		savedFolderName.typeText("\n")
		XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 15))
		app.buttons["library.folder.saveName.\(folderID)"].tap()
		XCTAssertEqual(savedFolderName.value as? String, "Task12 renamed folder", "The user must be able to correct and save the preserved draft.")
		XCTAssertEqual(app.buttons["library.folder.filter.\(folderID)"].value as? String, "unselected", "Saving a name must not silently activate the folder filter.")
		XCTAssertEqual(app.buttons["library.folder.pin.\(folderID)"].value as? String, "unpinned", "Saving a name must not silently pin the folder.")
		let folderFilter = app.buttons["library.folder.filter.\(folderID)"]
		folderFilter.tap()
		XCTAssertEqual(folderFilter.value as? String, "selected")
		folderFilter.tap()
		XCTAssertEqual(folderFilter.value as? String, "unselected")
		let folderPin = app.buttons["library.folder.pin.\(folderID)"]
		folderPin.tap()
		XCTAssertEqual(folderPin.value as? String, "pinned", "Folder pinning must be an independent, persisted action.")
		let scanID = id.uuidString.lowercased()
		let folderAssignment = app.buttons["library.folder.assignment.\(scanID)"]
		XCTAssertTrue(folderAssignment.waitForExistence(timeout: 5))
		revealBySwipingUp(folderAssignment, in: app, limit: 4)
		XCTAssertTrue(folderAssignment.isHittable)
		folderAssignment.tap()
		let assignFolder = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "library.folder.assign.\(scanID).")).firstMatch
		XCTAssertTrue(assignFolder.waitForExistence(timeout: 5))
		assignFolder.tap()
		XCTAssertTrue(folderAssignment.label.contains("Task12 renamed folder"), "Assignment must show the saved folder name.")
		folderAssignment.tap()
		let removeFolder = app.buttons["library.folder.remove.\(scanID)"]
		XCTAssertTrue(removeFolder.waitForExistence(timeout: 5))
		removeFolder.tap()
		XCTAssertFalse(folderAssignment.label.contains("Task12 renamed folder"), "Removing the folder assignment must not delete the source scan.")
		attachScreenshot(named: "Task12 Scan Unassigned But Preserved")
		let tags = app.textFields["library.tags.editor"]
		for _ in 0..<5 where !tags.isHittable { app.scrollViews.firstMatch.swipeUp() }
		XCTAssertTrue(tags.isHittable, "The real tag editor must remain reachable in the library-tools form.")
		replaceTextAtFieldEnd(in: tags, with: "Task12 tag")
		XCTAssertEqual(tags.value as? String, "Task12 tag")
		app.buttons["library.tags.save"].tap()
		XCTAssertEqual(tags.value as? String, "Task12 tag", "Tag save must preserve the exact edited value.")
		folderAssignment.tap()
		let assignFolderAgain = app.buttons["library.folder.assign.\(scanID).\(folderID)"]
		XCTAssertTrue(assignFolderAgain.waitForExistence(timeout: 5))
		assignFolderAgain.tap()
		XCTAssertTrue(folderAssignment.waitForExistence(timeout: 5))
		XCTAssertTrue(folderAssignment.label.contains("Task12 renamed folder"), "Reassign before folder deletion to prove delete removes only the folder, not the source scan.")
		let deleteFolder = app.buttons["library.folder.delete.\(folderID)"]
		XCTAssertTrue(deleteFolder.waitForExistence(timeout: 5))
		deleteFolder.tap()
		let folderRowRemoved = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in !savedFolderName.exists }, object: nil)
		XCTAssertEqual(XCTWaiter.wait(for: [folderRowRemoved], timeout: 5), .completed, "Deleting the folder must remove its own row.")
		app.buttons["library.tools.done"].tap()
		let scanRow = app.buttons["library.scan.\(scanID)"]
		XCTAssertTrue(scanRow.waitForExistence(timeout: 5))
		XCTAssertTrue(scanRow.label.contains("fixture-library-tools"))
		scanRow.tap()
		XCTAssertTrue(detailPageCount.waitForExistence(timeout: 30))
		XCTAssertEqual(detailPageCount.label, "1 页", "Deleting a folder must preserve the one-page source scan.")
		attachScreenshot(named: "Task12 Deleted Folder But Source Scan Preserved")
		app.navigationBars.buttons["BackButton"].tap()
		tools.tap()
		XCTAssertTrue(app.textFields["library.tags.editor"].waitForExistence(timeout: 5))
		XCTAssertEqual(app.textFields["library.tags.editor"].value as? String, "Task12 tag", "Saved tags must persist after closing and reopening the organization tools.")
	}

	func testBulkArchiveMovesAndTagsTwoScans() {
		_ = launch(fixture: "bulkArchive")
		let begin = app.buttons["library.bulk.begin"]
		XCTAssertTrue(begin.waitForExistence(timeout: 5))
		begin.tap()
		for title in ["QA Archive Alpha", "QA Archive Beta"] {
			let row = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@ AND label CONTAINS %@", "library.bulk.select.", title)).firstMatch
			for _ in 0..<4 where !row.isHittable { app.swipeUp() }
			XCTAssertTrue(row.isHittable, "The fixture must expose \(title) for selection.")
			row.tap()
		}
		let archive = app.buttons["library.bulk.archive"]
		for _ in 0..<4 where !archive.isHittable { app.swipeDown() }
		XCTAssertTrue(archive.isHittable && archive.isEnabled)
		archive.tap()
		let folder = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "library.bulk.folder.")).firstMatch
		XCTAssertTrue(folder.waitForExistence(timeout: 8))
		folder.tap()
		let tag = app.textFields["library.bulk.tag"]
		tag.tap()
		tag.typeText("QA Batch")
		attachScreenshot(named: "Batch Archive Folder and Tag")
		app.buttons["library.bulk.apply"].tap()
		XCTAssertTrue(begin.waitForExistence(timeout: 8), "Successful archive must leave selection mode.")
		let tools = app.buttons["library.tools.open"]
		for _ in 0..<4 where !tools.isHittable { app.swipeDown() }
		XCTAssertTrue(tools.isHittable)
		tools.tap()
		let folderFilter = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "library.folder.filter.")).firstMatch
		XCTAssertTrue(folderFilter.waitForExistence(timeout: 5))
		folderFilter.tap()
		XCTAssertEqual(folderFilter.value as? String, "selected")
		let batchTag = app.buttons["QA Batch"]
		for _ in 0..<3 where !batchTag.isHittable { app.swipeUp() }
		XCTAssertTrue(batchTag.isHittable)
		XCTAssertTrue(app.buttons["Alpha Original"].exists && app.buttons["Beta Original"].exists, "Adding a tag must preserve both existing tags.")
		batchTag.tap()
		let done = app.buttons["library.tools.done"]
		done.tap()
		let toolsClosed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: done)
		XCTAssertEqual(XCTWaiter.wait(for: [toolsClosed], timeout: 5), .completed)
		let unselected = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@ AND label CONTAINS %@", "library.scan.", "QA Archive Unselected")).firstMatch
		let unselectedExcluded = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: unselected)
		XCTAssertEqual(XCTWaiter.wait(for: [unselectedExcluded], timeout: 5), .completed, "The unselected scan must stay outside the batch folder and tag.")
		for title in ["QA Archive Alpha", "QA Archive Beta"] {
			let row = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@ AND label CONTAINS %@", "library.scan.", title)).firstMatch
			XCTAssertTrue(row.waitForExistence(timeout: 5), "\(title) must match both the destination and new tag.")
		}
		attachScreenshot(named: "Batch Archive Filtered Result")
	}

	func testEmptyLibraryLanguageSettingAndBackNavigation() {
		launch(fixture: "empty")
		XCTAssertTrue(app.staticTexts["library.empty.title"].isHittable)
		XCTAssertTrue(app.buttons["library.quickActions"].isHittable, "An empty library must retain import and live-text entry points.")
		XCTAssertTrue(app.buttons["library.scan.start"].isHittable, "An empty library must retain its main scan action.")
		let settings = app.buttons["settings.open"]
		XCTAssertTrue(settings.isHittable)
		settings.tap()
		let language = app.buttons["settings.language.open"]
		XCTAssertTrue(language.waitForExistence(timeout: 10))
		language.tap()
		XCTAssertTrue(app.navigationBars["语言"].waitForExistence(timeout: 5) || app.navigationBars["Language"].waitForExistence(timeout: 3))
		app.buttons["settings.language.en"].tap()
		XCTAssertTrue(app.navigationBars["Language"].waitForExistence(timeout: 5))
		attachScreenshot(named: "Task12 Empty Library English")
		app.navigationBars.buttons["BackButton"].tap()
		XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5))
		app.buttons["settings.close"].tap()
		XCTAssertTrue(app.staticTexts["No scans yet"].waitForExistence(timeout: 5), "The empty-library page remains available after returning from language settings.")
		XCTAssertEqual(app.buttons["library.scan.start"].label, "Start Scan")
	}

	private func cancelPhotosPicker() {
		let cancelButtons = app.buttons.matching(NSPredicate(format: "label IN %@", ["Cancel", "取消"]))
		XCTAssertTrue(cancelButtons.firstMatch.waitForExistence(timeout: 60), "The real Photos picker must present its native cancel control.")
		attachScreenshot(named: "Task12 Photos Picker Open")
		let loadingText = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS[c] %@ OR label CONTAINS[c] %@", "loading", "加载")).firstMatch
		var previousCancelFrame: CGRect?
		var stableCancelSamples = 0
		let cancelSettled = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
			let current = cancelButtons.firstMatch
			guard !self.app.activityIndicators.firstMatch.exists, !loadingText.exists,
				current.exists, current.isHittable, let frame = try? current.snapshot().frame, !frame.isEmpty else {
				previousCancelFrame = nil
				stableCancelSamples = 0
				return false
			}
			stableCancelSamples = frame == previousCancelFrame ? stableCancelSamples + 1 : 1
			previousCancelFrame = frame
			return stableCancelSamples >= 3
		}, object: nil)
		XCTAssertEqual(XCTWaiter.wait(for: [cancelSettled], timeout: 120), .completed, "Wait until the native Photos loading indication is gone and its current Cancel control stays in one hittable frame.")
		cancelButtons.firstMatch.tap()
		XCTAssertTrue(cancelButtons.firstMatch.waitForNonExistence(timeout: 30), "The native Photos picker must actually dismiss before the next app action.")
	}

	func testPhotosAndFilesPickerCancelReturnToLibrary() {
		launch(fixture: "empty")
		let emptyHome = app.staticTexts["library.empty.title"]
		XCTAssertTrue(emptyHome.waitForExistence(timeout: 5))
		app.buttons["library.quickActions"].tap()
		app.buttons["library.import.photos"].tap()
		cancelPhotosPicker()
		XCTAssertTrue(app.buttons["library.quickActions"].waitForExistence(timeout: 30))
		XCTAssertTrue(app.buttons["library.quickActions"].isHittable, "The next import entry must be hittable after Photos dismisses.")
		app.buttons["library.quickActions"].tap()
		XCTAssertTrue(app.buttons["library.import.files"].waitForExistence(timeout: 5))
		XCTAssertTrue(app.buttons["library.import.files"].isHittable)
		app.buttons["library.import.files"].tap()
		let fileCancel = app.buttons.matching(NSPredicate(format: "label == %@ OR label == %@", "Cancel", "取消")).firstMatch
		XCTAssertTrue(fileCancel.waitForExistence(timeout: 90), "The real Files importer must present its native cancel control.")
		attachScreenshot(named: "Task12 Files Importer Open")
		fileCancel.tap()
		XCTAssertTrue(fileCancel.waitForNonExistence(timeout: 30), "The native Files importer must actually dismiss.")
		XCTAssertTrue(emptyHome.waitForExistence(timeout: 30), "Canceling Files must return to the same empty library without creating a scan.")
		XCTAssertTrue(app.buttons["library.scan.start"].isHittable, "The scan entry remains available after both picker cancellations.")
	}

	func testExportCustomTargetPresetJPEGAndTextResults() {
		let id = launch(fixture: "exportVariants")
		openScan(id.uuidString)
		openExportFromDetail()
		let actualSize = app.staticTexts["export.actualSize"]
		XCTAssertTrue(actualSize.waitForExistence(timeout: 30))
		let customTarget = app.buttons["export.target.custom"]
		for _ in 0..<10 where !customTarget.isHittable { app.scrollViews.firstMatch.swipeUp() }
		XCTAssertTrue(customTarget.isHittable)
		customTarget.tap()
		let targetField = app.textFields["export.target.customMB"]
		XCTAssertTrue(targetField.waitForExistence(timeout: 5))
		replaceText(in: targetField, with: "0")
		app.buttons["export.target.apply"].tap()
		XCTAssertTrue(app.staticTexts["export.status"].firstMatch.label.contains("大于 0"), "Zero MB must stay invalid and show a validation message.")
		let amountKeyboard = app.keyboards.firstMatch
		XCTAssertTrue(amountKeyboard.exists, "The custom MB field must expose its native numeric keyboard while its draft is invalid.")
		let amountKeyboardFrame = amountKeyboard.frame
		attachScreenshot(named: "Task12 Invalid Custom Target Numeric Keyboard")
		let presetName = app.textFields["export.preset.name"]
		let presetFrameBeforeScroll = presetName.frame
		let allScrollFrames = app.scrollViews.allElementsBoundByIndex.enumerated().map { "\($0.offset):\($0.element.frame)" }.joined(separator: "\n")
		let presetScroll = app.scrollViews.containing(.textField, identifier: "export.preset.name").firstMatch
		XCTAssertTrue(presetScroll.exists, "The preset-name field must be routed through its actual containing export scroll view.")
		let scrollFrame = presetScroll.frame
		presetScroll.swipeDown()
		let viewportEvidence = XCTAttachment(string: "allScrollFrames:\n\(allScrollFrames)\nselectedPresetScrollFrame=\(scrollFrame)\ndecimalKeyboardFrame=\(amountKeyboardFrame)\npresetFrameBefore=\(presetFrameBeforeScroll)\npresetFrameAfter=\(presetName.frame)\nkeyboardFrameAfterScroll=\(app.keyboards.firstMatch.frame)\nhittable=\(presetName.isHittable)")
		viewportEvidence.name = "Task12 Invalid Target Keyboard Exposed Viewport"
		add(viewportEvidence)
		attachScreenshot(named: "Task12 Invalid Target Preset Name Viewport")
		XCTAssertGreaterThan(presetName.frame.minY, scrollFrame.minY + 54, "The field must be below the active sheet's navigation bar, not merely reported as hittable behind it.")
		XCTAssertTrue(presetName.isHittable)
		replaceText(in: presetName, with: "unappliedpreset")
		let doneKey = app.keyboards.buttons["完成"]
		let englishDoneKey = app.keyboards.buttons["Done"]
		XCTAssertTrue(doneKey.exists || englishDoneKey.exists, "The preset text field's Done/Return action must be available for this onSubmit regression.")
		if doneKey.exists { doneKey.tap() } else { englishDoneKey.tap() }
		XCTAssertFalse(app.buttons["export.preset.use.unappliedpreset"].exists, "The preset-name Submit action must not bypass an invalid, unapplied custom target.")
		XCTAssertEqual(presetName.value as? String, "unappliedpreset", "Rejected Submit must preserve the user's draft name for correction.")
		replaceText(in: targetField, with: "0.2")
		let applyTarget = app.buttons["export.target.apply"]
		let targetScroll = app.scrollViews.containing(.textField, identifier: "export.target.customMB").firstMatch
		XCTAssertTrue(targetScroll.exists)
		let applyFrameBeforeScroll = applyTarget.frame
		for _ in 0..<4 where !applyTarget.isHittable {
			if applyTarget.frame.minY < targetScroll.frame.minY + 64 { swipeDownInExposedScrollArea(targetScroll) }
			else { swipeUpInExposedScrollArea(targetScroll) }
		}
		let applyViewportEvidence = XCTAttachment(string: "targetScrollFrame=\(targetScroll.frame)\napplyFrameBefore=\(applyFrameBeforeScroll)\napplyFrameAfter=\(applyTarget.frame)\nkeyboardFrame=\(app.keyboards.firstMatch.frame)\nhittable=\(applyTarget.isHittable)")
		applyViewportEvidence.name = "Task12 Applied Custom Target Visible Above Keyboard"
		add(applyViewportEvidence)
		attachScreenshot(named: "Task12 Custom Target Apply Above Keyboard")
		XCTAssertTrue(applyTarget.isHittable)
		if app.keyboards.firstMatch.exists {
			XCTAssertLessThan(applyTarget.frame.maxY, app.keyboards.firstMatch.frame.minY, "The Apply button must be above the active keyboard, not hidden beneath it.")
		}
		applyTarget.tap()
		XCTAssertTrue(actualSize.waitForExistence(timeout: 30), "Applying a positive custom target must regenerate a real preview.")
		for _ in 0..<10 where !presetName.isHittable { presetScroll.swipeDown() }
		XCTAssertTrue(presetName.isHittable)
		presetScroll.swipeDown()
		XCTAssertGreaterThan(presetName.frame.minY, scrollFrame.minY + 54)
		replaceTextAtFieldEnd(in: presetName, with: "task12preset")
		app.buttons["export.preset.save"].tap()
		XCTAssertTrue(app.buttons["export.preset.use.task12preset"].exists, "A named preset must be saved in the isolated run settings.")
		app.buttons["export.close"].tap()
		XCTAssertTrue(app.buttons["library.export.open"].waitForExistence(timeout: 5))
		openExportFromDetail()
		let savedPreset = app.buttons["export.preset.use.task12preset"]
		XCTAssertTrue(savedPreset.waitForExistence(timeout: 10), "The preset must reappear when the export flow is reopened.")
		savedPreset.tap()
		XCTAssertTrue(actualSize.waitForExistence(timeout: 30))
		let jpeg = app.buttons["export.option.jpeg"]
		for _ in 0..<10 where !jpeg.isHittable { app.scrollViews.firstMatch.swipeUp() }
		XCTAssertTrue(jpeg.isHittable)
		jpeg.tap()
		let filename = app.staticTexts["export.filename"]
		XCTAssertTrue(filename.waitForExistence(timeout: 30))
		XCTAssertTrue(filename.label.localizedCaseInsensitiveContains(".jpg"), "JPEG must produce a real named JPEG artifact.")
		XCTAssertGreaterThan(actualSize.label.count, 0)
		attachScreenshot(named: "Task12 JPEG Export Result")
		let text = app.buttons["export.option.text"]
		for _ in 0..<6 where !text.isHittable { app.scrollViews.firstMatch.swipeUp() }
		XCTAssertTrue(text.isHittable)
		text.tap()
		XCTAssertTrue(filename.waitForExistence(timeout: 30))
		XCTAssertTrue(filename.label.localizedCaseInsensitiveContains(".txt"), "Text export must produce a real TXT artifact.")
		XCTAssertGreaterThan(actualSize.label.count, 0)
		attachScreenshot(named: "Task12 Text Export Result")
		app.buttons["export.close"].tap()
		XCTAssertTrue(app.buttons["library.export.open"].waitForExistence(timeout: 5))
	}

	func testTaskCancelAndResumePreservesCommittedPages() {
		let id = launch(fixture: "taskRecovery")
		app.buttons["library.task.next"].tap()
		app.buttons["library.task.next"].tap()
		let resume = app.buttons["library.task.resume"]
		XCTAssertTrue(resume.waitForExistence(timeout: 5))
		resume.tap()
		let progress = app.staticTexts["library.task.progress"]
		XCTAssertTrue(progress.exists || progress.waitForExistence(timeout: 10))
		let firstCommit = app.staticTexts.matching(NSPredicate(format: "identifier == %@ AND label MATCHES %@", "library.task.progress", ".*已保存 [1-9][0-9]* 页.*")).firstMatch
		XCTAssertTrue(firstCommit.exists || firstCommit.waitForExistence(timeout: 60), "Wait for a durable page commit before cancelling so the retry can prove preservation.")
		let cancel = app.buttons["library.task.cancel"]
		cancel.tap()
		XCTAssertTrue(resume.waitForExistence(timeout: 30), "Cancel must pause the checkpoint and return to the resumable Home card.")
		let status = app.staticTexts["library.task.status"]
		let savedText = status.label
		XCTAssertTrue(savedText.contains("已保存"), "The paused card must report committed pages: \(savedText)")
		let savedTextCount = savedText.components(separatedBy: "已保存 ").last?.components(separatedBy: " 页").first
		let savedCount = Int(savedTextCount ?? "")
		XCTAssertGreaterThanOrEqual(savedCount ?? 0, 1, "At least one committed page must remain after cancellation.")
		XCTAssertLessThan(savedCount ?? 30, 30, "Cancellation must interrupt before all 30 imported PDF pages are committed.")
		XCTAssertEqual(savedCount, 1, "The fixture must hold the import immediately after its first durable page commit.")
		let checkpointAttachment = XCTAttachment(string: "Committed PDF pages retained at pause: \(savedCount ?? -1) / 30")
		checkpointAttachment.name = "Task12 Paused Import Committed Page Count"
		checkpointAttachment.lifetime = .keepAlways
		add(checkpointAttachment)
		app.terminate()
		app.launch()
		let consent = app.buttons["library.consent.agree"]
		if consent.waitForExistence(timeout: 3) { consent.tap() }
		app.buttons["library.task.next"].tap()
		app.buttons["library.task.next"].tap()
		XCTAssertTrue(app.staticTexts["library.task.counter"].label.contains("3 / 3"), "The paused task must remain reachable behind the unavailable older import.")
		let relaunchedResume = app.buttons["library.task.resume"]
		XCTAssertTrue(relaunchedResume.waitForExistence(timeout: 15), "The same run must restore the paused import.")
		XCTAssertEqual(app.staticTexts["library.task.status"].label, savedText, "Restart must preserve the durable imported-page count.")
		relaunchedResume.tap()
		XCTAssertTrue(app.buttons["pages.edit"].waitForExistence(timeout: 120), "The resumed task must open the destination detail before checking its final page count.")
		let finalCount = app.staticTexts["scan.pageCount"]
		XCTAssertTrue(finalCount.waitForExistence(timeout: 120), "The resumed task must finish and open the destination scan.")
		XCTAssertEqual(finalCount.label, "31 页", "The original page plus 30 imported PDF pages must exist exactly once.")
		attachScreenshot(named: "Task12 Resume Completed Exactly 31 Pages")
		app.terminate()
		app.launch()
		let finalRow = app.buttons["library.scan.\(id.uuidString.lowercased())"]
		XCTAssertTrue(app.textFields["library.search"].waitForExistence(timeout: 10))
		for _ in 0..<6 where !finalRow.isHittable { app.scrollViews.firstMatch.swipeUp() }
		XCTAssertTrue(finalRow.waitForExistence(timeout: 15))
		XCTAssertTrue(finalRow.label.contains("31 页"), "A same-run restart must not duplicate any of the 30 committed PDF pages.")
	}

	func testCameraBusyRecoveryKeepsMissingSourceAvailable() {
		_ = launch(fixture: "cameraBusy")
		let recapture = app.buttons["补拍此页"]
		XCTAssertTrue(recapture.waitForExistence(timeout: 10))
		recapture.tap()
		let alert = app.alerts["相机当前正忙"]
		XCTAssertTrue(alert.waitForExistence(timeout: 5))
		XCTAssertTrue(alert.staticTexts["请完成当前扫描后，再补拍这一页。"].exists)
		alert.buttons["好的"].tap()
		XCTAssertFalse(alert.exists)
		XCTAssertTrue(recapture.waitForExistence(timeout: 5), "Dismissing the busy warning must keep the missing source available for a later retry.")
		XCTAssertTrue(app.staticTexts["library.task.status"].label.contains("1 个来源"))
	}

	private func attachScreenshot(named name: String) {
		let attachment = XCTAttachment(data: XCUIScreen.main.screenshot().pngRepresentation, uniformTypeIdentifier: "public.png")
		attachment.name = name
		attachment.lifetime = .keepAlways
		add(attachment)
	}
}
