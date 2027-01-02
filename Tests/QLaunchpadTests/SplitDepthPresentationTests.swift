import AppKit
import CoreImage
import Metal
import QuartzCore
import XCTest
@testable import QLaunchpad

@MainActor
final class SplitDepthPresentationTests: XCTestCase {
    func testSplitDepthIsOptInAndDefaultsToLegacy() {
        XCTAssertFalse(SplitDepthExperiment.isEnabled(environment: [:]))
        XCTAssertFalse(
            SplitDepthExperiment.isEnabled(
                environment: [SplitDepthExperiment.environmentKey: "0"]
            )
        )
        XCTAssertTrue(
            SplitDepthExperiment.isEnabled(
                environment: [SplitDepthExperiment.environmentKey: "1"]
            )
        )
        let enabled = [SplitDepthExperiment.environmentKey: "1"]
        XCTAssertFalse(
            SplitDepthExperiment.shouldUse(
                isHalfScreen: false,
                isQuality: true,
                environment: enabled
            )
        )
        XCTAssertFalse(
            SplitDepthExperiment.shouldUse(
                isHalfScreen: true,
                isQuality: false,
                environment: enabled
            )
        )
        XCTAssertTrue(
            SplitDepthExperiment.shouldUse(
                isHalfScreen: true,
                isQuality: true,
                environment: enabled
            )
        )

        var state = SplitDepthPresentationState()
        let generation = state.begin(splitRequested: false)

        XCTAssertEqual(state.route, .legacy)
        XCTAssertEqual(state.phase, .legacy)
        XCTAssertFalse(state.wantsSplit)
        XCTAssertFalse(state.backdropReady(generation: generation))
        XCTAssertFalse(state.fail(generation: generation))
        XCTAssertFalse(
            state.submissionCompleted(generation: generation, result: .failed)
        )
    }

    func testOldGroupRemainsAuthoritativeUntilCurrentMPSIsReady() {
        var state = SplitDepthPresentationState()
        let generation = state.begin(splitRequested: true)
        state.updateProgress(0.36)

        XCTAssertEqual(state.route, .legacy)
        XCTAssertEqual(state.phase, .preparing)
        XCTAssertFalse(state.backdropReady(generation: generation - 1))
        XCTAssertEqual(state.route, .legacy)

        XCTAssertTrue(state.backdropReady(generation: generation))
        XCTAssertEqual(state.route, .split)
        XCTAssertEqual(state.phase, .active)
        XCTAssertEqual(state.progress, 0.36, accuracy: 0.0001)
    }

    func testReverseKeepsCurrentRouteAndForcedFailureUsesLatestProgress() {
        var state = SplitDepthPresentationState()
        let generation = state.begin(splitRequested: true)
        XCTAssertTrue(state.backdropReady(generation: generation))

        for progress in [CGFloat(0.72), 0.55, 0.43] {
            state.updateProgress(progress)
            XCTAssertEqual(state.route, .split)
            XCTAssertEqual(state.phase, .active)
        }

        XCTAssertFalse(
            state.submissionCompleted(generation: generation - 1, result: .failed)
        )
        XCTAssertEqual(state.route, .split)
        XCTAssertTrue(
            state.submissionCompleted(generation: generation, result: .failed)
        )
        XCTAssertEqual(state.route, .legacy)
        XCTAssertEqual(state.phase, .fallback)
        XCTAssertEqual(state.progress, 0.43, accuracy: 0.0001)
        XCTAssertFalse(
            state.submissionCompleted(generation: generation, result: .presented)
        )
        XCTAssertFalse(state.backdropReady(generation: generation))
        XCTAssertFalse(state.fail(generation: generation))
    }

    func testResetInvalidatesPendingAndCompletedWork() {
        var state = SplitDepthPresentationState()
        let oldGeneration = state.begin(splitRequested: true)
        XCTAssertTrue(state.backdropReady(generation: oldGeneration))
        state.updateProgress(0.8)

        state.reset()

        XCTAssertEqual(state.route, .legacy)
        XCTAssertEqual(state.phase, .idle)
        XCTAssertEqual(state.progress, 0)
        XCTAssertFalse(state.wantsSplit)
        XCTAssertFalse(state.backdropReady(generation: oldGeneration))
        XCTAssertFalse(state.fail(generation: oldGeneration))
        XCTAssertFalse(
            state.submissionCompleted(generation: oldGeneration, result: .stale)
        )

        let nextGeneration = state.begin(splitRequested: true)
        XCTAssertGreaterThan(nextGeneration, oldGeneration)
        XCTAssertEqual(state.route, .legacy)
        XCTAssertEqual(state.phase, .preparing)
    }

    func testSplitPathFiltersOnlyIndependentFolderGroup() throws {
        _ = NSApplication.shared
        let bounds = CGRect(x: 0, y: 0, width: 840, height: 600)
        let surface = NSView(frame: bounds)
        let depthGroup = FolderDepthGroup(frame: bounds)
        let folderGroup = FolderGlassHostView(frame: bounds)
        let backdrop = FolderDepthBackdropView(frame: bounds)

        SplitDepthHierarchy.install(
            split: false,
            surface: surface,
            depthGroup: depthGroup,
            folderGroup: folderGroup,
            backdrop: backdrop
        )
        XCTAssertTrue(folderGroup.superview === depthGroup)
        XCTAssertTrue(backdrop.superview === depthGroup)

        SplitDepthHierarchy.install(
            split: true,
            surface: surface,
            depthGroup: depthGroup,
            folderGroup: folderGroup,
            backdrop: backdrop
        )
        XCTAssertTrue(folderGroup.superview === depthGroup)
        XCTAssertTrue(backdrop.superview === surface)
        XCTAssertEqual(depthGroup.subviews.count, 1)
        XCTAssertTrue(depthGroup.subviews.first === folderGroup)

        let backdropIndex = try XCTUnwrap(surface.subviews.firstIndex { $0 === backdrop })
        let groupIndex = try XCTUnwrap(surface.subviews.firstIndex { $0 === depthGroup })
        XCTAssertLessThan(backdropIndex, groupIndex)

        depthGroup.update(progress: 0.6, edge: 0, header: 0, scale: 2)
        backdrop.updateProgress(0.6)
        XCTAssertEqual(backdrop.depthProgress, 0.6, accuracy: 0.000_001)
        let filters = try XCTUnwrap(depthGroup.layer?.filters)
            .compactMap { $0 as? CIFilter }
            .filter { $0.name == "folderDepth" }
        XCTAssertEqual(filters.count, 1)
        let radius = try XCTUnwrap(
            filters.first?.value(forKey: kCIInputRadiusKey) as? NSNumber
        )
        XCTAssertEqual(
            CGFloat(radius.doubleValue),
            ScrollEdgeBlur.maximumRadius * 2 * 0.6,
            accuracy: 0.500_001
        )
        XCTAssertFalse(depthGroup.subviews.contains { $0 === backdrop })
    }

    func testInitialMPSFailureKeepsRestoredSharpFallbackAndDoesNotNotifyAgain() throws {
        guard let device = MTLCreateSystemDefaultDevice(),
              let commandQueue = device.makeCommandQueue() else {
            throw XCTSkip("Metal unavailable")
        }
        _ = NSApplication.shared

        let bounds = CGRect(x: 0, y: 0, width: 840, height: 600)
        let surface = NSView(frame: bounds)
        let depthGroup = FolderDepthGroup(frame: bounds)
        let folderGroup = FolderGlassHostView(frame: bounds)
        let backdrop = FolderDepthBackdropView(frame: bounds)
        var state = SplitDepthPresentationState()
        let submissionToken = state.begin(splitRequested: true)
        state.updateProgress(0.42)

        SplitDepthHierarchy.install(
            split: true,
            surface: surface,
            depthGroup: depthGroup,
            folderGroup: folderGroup,
            backdrop: backdrop
        )

        var submissionFailures = 0
        var readyNotifications: [Bool] = []
        backdrop.onReadyChange = { readyNotifications.append($0) }
        backdrop.onSubmissionResult = { token, result, _ in
            guard token == submissionToken, result == .failed else {
                XCTFail("Unexpected callback \(token), \(result)")
                return
            }
            submissionFailures += 1
            XCTAssertTrue(state.submissionCompleted(generation: token, result: result))
            XCTAssertEqual(state.route, .legacy)
            SplitDepthHierarchy.install(
                split: state.route == .split,
                surface: surface,
                depthGroup: depthGroup,
                folderGroup: folderGroup,
                backdrop: backdrop
            )
            XCTAssertTrue(
                backdrop.restoreSharpBitmapForParentBlur(progress: state.progress)
            )
            depthGroup.update(
                progress: state.progress,
                edge: 0,
                header: 0,
                scale: 2
            )
        }

        backdrop.bake(
            device: device,
            commandQueue: commandQueue,
            boundsSize: bounds.size,
            scale: 1,
            initialProgress: 0,
            depthHandledByParent: false,
            defersReveal: true,
            submissionToken: submissionToken
        ) { commandBuffer, texture in
            let pass = MTLRenderPassDescriptor()
            let attachment = pass.colorAttachments[0]!
            attachment.texture = texture
            attachment.loadAction = .clear
            attachment.storeAction = .store
            attachment.clearColor = MTLClearColor(
                red: 0.2,
                green: 0.4,
                blue: 0.6,
                alpha: 1
            )
            commandBuffer.makeRenderCommandEncoder(descriptor: pass)?.endEncoding()
        }

        let failedGeneration = backdrop.currentBakeGeneration
        backdrop.applySubmissionResult(
            workerGeneration: failedGeneration,
            submissionToken: submissionToken,
            result: .failed,
            progress: 0,
            keepVisible: false
        )

        XCTAssertEqual(submissionFailures, 1)
        XCTAssertTrue(readyNotifications.isEmpty)
        XCTAssertTrue(backdrop.isShowingSharpBitmapFallback)
        XCTAssertTrue(backdrop.isReady)
        XCTAssertFalse(backdrop.isHidden)
        XCTAssertTrue(backdrop.bakeFailed)
        XCTAssertTrue(backdrop.superview === depthGroup)
        XCTAssertTrue(folderGroup.superview === depthGroup)
        XCTAssertTrue(depthGroup.isFiltering)
        let depthFilters = try XCTUnwrap(depthGroup.layer?.filters)
            .compactMap { $0 as? CIFilter }
            .filter { $0.name == "folderDepth" }
        XCTAssertEqual(depthFilters.count, 1)

        let layers = allLayers(in: try XCTUnwrap(backdrop.layer))
        let metalLayers = layers.compactMap { $0 as? CAMetalLayer }
        XCTAssertEqual(metalLayers.count, 1)
        XCTAssertTrue(try XCTUnwrap(metalLayers.first).isHidden)
        let sharpFallbackLayers = layers.filter {
            !($0 is CAMetalLayer) && $0.contents != nil
        }
        XCTAssertEqual(sharpFallbackLayers.count, 1)
        XCTAssertFalse(try XCTUnwrap(sharpFallbackLayers.first).isHidden)

        backdrop.applySubmissionResult(
            workerGeneration: failedGeneration,
            submissionToken: submissionToken,
            result: .failed,
            progress: 0,
            keepVisible: false
        )
        XCTAssertEqual(submissionFailures, 1)
        XCTAssertTrue(readyNotifications.isEmpty)
        XCTAssertTrue(backdrop.isShowingSharpBitmapFallback)
        XCTAssertFalse(backdrop.isHidden)
    }

    private func allLayers(in layer: CALayer) -> [CALayer] {
        [layer] + (layer.sublayers ?? []).flatMap(allLayers(in:))
    }
}
