//
//  scannerUITestsLaunchTests.swift
//  scannerUITests
//
//  Created by Slaven Radic on 2024-09-01.
//

import XCTest

final class scannerUITestsLaunchTests: XCTestCase {
	
	override class var runsForEachTargetApplicationUIConfiguration: Bool {
		true
	}
	
	override func setUpWithError() throws {
		continueAfterFailure = false
	}
	
	func testLaunch() throws {
		let app = XCUIApplication()
		let runID = UUID()
		app.launchArguments += ["--scanner-ui-test-run", runID.uuidString, "--scanner-ui-test-fixture", "export"]
		app.launch()
		let consent = app.buttons["library.consent.agree"]
		XCTAssertTrue(consent.waitForExistence(timeout: 10))
		let diagnostics = consent.value as? String ?? ""
		XCTAssertTrue(diagnostics.contains("run=\(runID.uuidString)")
			&& diagnostics.contains("sqlite=")
			&& diagnostics.contains("tasks=")
			&& diagnostics.contains("defaults=com.yunxin.scanner.uitest.\(runID.uuidString)"), "Isolation diagnostic missing: \(diagnostics)")
		consent.tap()
		XCTAssertTrue(app.textFields["library.search"].waitForExistence(timeout: 10))
		
		// Insert steps here to perform after app launch but before taking a screenshot,
		// such as logging into a test account or navigating somewhere in the app
		
		let attachment = XCTAttachment(data: XCUIScreen.main.screenshot().pngRepresentation, uniformTypeIdentifier: "public.png")
		attachment.name = "Launch Screen"
		attachment.lifetime = .keepAlways
		add(attachment)
	}
}
