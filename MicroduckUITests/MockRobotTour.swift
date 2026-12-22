import XCTest

/// Drives the app against the mock robot (`MockRobot/mock_robot.py` on 127.0.0.1:8091)
/// and saves a screenshot of every screen to `/tmp/mdshots` for review.
final class MockRobotTour: XCTestCase {
    private var app: XCUIApplication!
    private let shots = URL(fileURLWithPath: "/tmp/mdshots")

    override func setUp() {
        continueAfterFailure = true
        try? FileManager.default.createDirectory(at: shots, withIntermediateDirectories: true)
        app = XCUIApplication()
        app.launchArguments += ["-robotHost", "127.0.0.1", "-robotPort", "8091"]
        app.launch()
    }

    private func shot(_ name: String) {
        let png = XCUIScreen.main.screenshot().pngRepresentation
        try? png.write(to: shots.appending(path: "\(name).png"))
        let attachment = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testTour() throws {
        app.buttons["Connect"].tap()
        XCTAssertTrue(app.tabBars.buttons["Drive"].waitForExistence(timeout: 10), "Did not connect")
        sleep(2)
        shot("01-drive")

        app.buttons["Start camera"].tap()
        sleep(6)
        shot("02-camera")

        // The mock keeps its pose between runs: HOME, then enable walking, only when needed.
        if app.buttons["HOME"].firstMatch.exists {
            app.buttons["HOME"].firstMatch.tap()
            sleep(3)
        }
        if app.buttons["Walk"].firstMatch.exists {
            app.buttons["Walk"].firstMatch.tap()
            sleep(2)
        }
        let move = app.otherElements["Move"].firstMatch
        if move.exists {
            let start = move.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            start.press(forDuration: 0.1, thenDragTo: move.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.0)),
                        withVelocity: .slow, thenHoldForDuration: 1.5)
        }
        shot("03-walking")

        app.tabBars.buttons["Actions"].tap()
        sleep(1)
        shot("04-actions")
        app.buttons["Forward Roll"].firstMatch.tap()
        sleep(1)
        shot("05-performing")
        app.swipeUp()
        app.buttons["Curious"].firstMatch.tap()
        sleep(1)
        shot("06-expressions")

        app.tabBars.buttons["Behaviors"].tap()
        sleep(1)
        app.buttons["Start"].firstMatch.tap()
        sleep(4)
        shot("07-behaviors")
        app.swipeUp()
        shot("08-pickup")

        app.tabBars.buttons["AI"].tap()
        sleep(1)
        app.buttons["Start"].firstMatch.tap()
        sleep(14)
        shot("09-ai")
        app.buttons["Look and answer"].tap()
        sleep(8)
        shot("10-ai-vision")

        app.tabBars.buttons["Robot"].tap()
        sleep(2)
        shot("11-robot")
        app.swipeUp()
        sleep(1)
        shot("12-robot-lower")
        app.swipeUp()
        sleep(1)
        shot("13-robot-bottom")

        app.tabBars.buttons["Drive"].tap()
        app.buttons["Full-screen drive"].tap()
        sleep(4)
        shot("14-fullscreen")
    }
}
