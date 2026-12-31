import XCTest
@testable import QLaunchpad
@testable import QLaunchpadCore

final class HalfScreenIntegrationTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "HalfScreenIntegrationTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        defaults.removePersistentDomain(forName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        suiteName = nil
        super.tearDown()
    }

    func testHalfScreenModeResolvesHalfScreenGridPreset() {
        let preset = GridLayoutPreset.resolved(panelMode: .halfScreen, defaults: defaults)
        XCTAssertEqual(preset, .halfScreen)
        XCTAssertFalse(preset.isInfiniteCanvas)
        XCTAssertEqual(preset.infiniteCanvasMaximumScale, 1, accuracy: 0.0001)
    }

    func testHalfScreenCanvasDoesNotChangeFullscreenGrid() {
        defaults.set(true, forKey: HalfScreenPreferences.canvasKey)
        defaults.set(GridLayoutPreset.sevenByFive.rawValue, forKey: GridLayoutPreset.defaultsKey)
        XCTAssertEqual(GridLayoutPreset.resolved(panelMode: .halfScreen, defaults: defaults), .infiniteCanvas)
        XCTAssertEqual(GridLayoutPreset.resolved(panelMode: .fullscreen, defaults: defaults), .sevenByFive)
    }

    func testFullscreenModeKeepsStoredGridPreset() {
        defaults.set(GridLayoutPreset.sevenByFive.rawValue, forKey: GridLayoutPreset.defaultsKey)
        let preset = GridLayoutPreset.resolved(panelMode: .fullscreen, defaults: defaults)
        XCTAssertEqual(preset, .sevenByFive)
    }

    func testFullscreenModeFallsBackWhenStoredPresetIsHalfScreen() {
        defaults.set(GridLayoutPreset.halfScreen.rawValue, forKey: GridLayoutPreset.defaultsKey)
        let preset = GridLayoutPreset.resolved(panelMode: .fullscreen, defaults: defaults)
        XCTAssertEqual(preset, GridLayoutPreset.defaultPreset)
    }

    func testFullscreenModeFallsBackWhenNoPresetStored() {
        let preset = GridLayoutPreset.resolved(panelMode: .fullscreen, defaults: defaults)
        XCTAssertEqual(preset, GridLayoutPreset.defaultPreset)
    }

    func testHalfScreenGridDefaultsMatchSpecification() {
        let configuration = HalfScreenGridConfiguration.default
        XCTAssertEqual(configuration.columns, 7)
        XCTAssertEqual(configuration.rows, 3)
        XCTAssertEqual(configuration.iconPointSize, 80)
        XCTAssertEqual(configuration.pageCapacity, 21)
    }

    func testHalfScreenPanelModeRawValueIsStable() {
        XCTAssertEqual(LaunchpadPanelMode.fullscreen.rawValue, "fullscreen")
        XCTAssertEqual(LaunchpadPanelMode.halfScreen.rawValue, "half-screen")
        XCTAssertEqual(LaunchpadPanelMode.defaultMode, .fullscreen)
    }
}
