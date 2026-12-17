//
//  VrrDemoUITests.swift
//  VrrDemoUITests
//
//  Created by 吳文元 on 2026/12/17.
//

import Testing
import XCUIAutomation

@MainActor
struct VrrDemoUITests {
    let app = XCUIApplication()

    init() {
        // UI tests must launch the application that they test.
        app.launch()
    }

    @Test func example() {
        // Use APIs like `#expect(...)` to check expected conditions.

        // XCUIAutomation Documentation
        // https://developer.apple.com/documentation/xcuiautomation

        // Swift Testing Documentation
        // https://developer.apple.com/documentation/testing
    }

}
