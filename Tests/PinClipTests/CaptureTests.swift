import AppKit
import XCTest
@testable import PinClip

@MainActor
final class CaptureTests: XCTestCase {
    // 左上角一行绿色，上半红、下半蓝。非整数缩放，两个轴的像素比例略有不同。
    private func makeState(id: CGDirectDisplayID = 1, snaps: [SnapWindow] = []) throws -> DisplayCaptureState {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 150, height: 122, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(red: 0, green: 0, blue: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 150, height: 61))
        context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 61, width: 150, height: 61))
        context.setFillColor(red: 0, green: 1, blue: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 121, width: 150, height: 1))
        return DisplayCaptureState(displayID: id,
                                   frame: CGRect(x: -100, y: 1080, width: 100, height: 80),
                                   primaryMaxY: 1080, bgImage: try XCTUnwrap(context.makeImage()),
                                   snapWindows: snaps)
    }

    func testSecondaryDisplayAndClippedWindow() throws {
        let snap = SnapWindow(id: 5, title: "", appName: "Demo",
                              rect: CGRect(x: -50, y: -100, width: 120, height: 60))
        let state = try makeState(snaps: [snap])
        let local = state.localPoint(fromMouse: CGPoint(x: -15, y: 1150))
        XCTAssertEqual(local, CGPoint(x: 85, y: 10))
        state.hoverSnap = state.snapWindow(at: local)
        state.beginDrag(at: local)
        state.endDrag(at: local)
        XCTAssertEqual(state.selection, CGRect(x: 50, y: 0, width: 50, height: 40))
        XCTAssertEqual(state.selectionGlobalRect, CGRect(x: -50, y: -80, width: 50, height: 40))
        XCTAssertEqual(state.sizeHint, "75×61")
        let image = try XCTUnwrap(state.exportImage(action: .copy))
        XCTAssertEqual(image.width, 75)
        XCTAssertEqual(image.height, 61)
        XCTAssertEqual(ImageKit.sampleColor(of: image, atPixel: .zero), "#00FF00")
        XCTAssertEqual(ImageKit.sampleColor(of: image, atPixel: CGPoint(x: 74, y: 60)), "#FF0000")
    }

    func testScreenToRightAndBelowPrimary() throws {
        let image = try makeState().bgImage
        let state = DisplayCaptureState(displayID: 2,
                                        frame: CGRect(x: 1920, y: -122, width: 150, height: 122),
                                        primaryMaxY: 1080, bgImage: image, snapWindows: [])
        state.beginDrag(at: state.localPoint(fromMouse: CGPoint(x: 2070, y: -122)))
        state.endDrag(at: state.localPoint(fromMouse: CGPoint(x: 1810, y: 70)))
        XCTAssertEqual(state.selectionGlobalRect, CGRect(x: 1920, y: 1080, width: 150, height: 122))
        XCTAssertEqual(state.sizeHint, "150×122")
    }

    func testAnnotatedCropAndFinalMouseLocation() throws {
        let state = try makeState()
        state.beginDrag(at: CGPoint(x: 20, y: 20))
        state.updateDrag(to: CGPoint(x: 35, y: 45))
        state.endDrag(at: CGPoint(x: 80, y: 100))
        XCTAssertEqual(state.selection, CGRect(x: 20, y: 20, width: 60, height: 60))
        state.commitStroke(Stroke(kind: .rect, color: .white, width: 4,
                                  start: CGPoint(x: 10, y: 10), end: CGPoint(x: 40, y: 40)))
        let image = try XCTUnwrap(state.exportImage(action: .copy))
        XCTAssertEqual(image.width, 90)
        XCTAssertEqual(image.height, 91)
        XCTAssertEqual(ImageKit.sampleColor(of: image, atPixel: CGPoint(x: 4, y: 4)), "#FF0000")
        XCTAssertEqual(ImageKit.sampleColor(of: image, atPixel: CGPoint(x: 15, y: 15)), "#FFFFFF")
        XCTAssertEqual(ImageKit.sampleColor(of: image, atPixel: CGPoint(x: 84, y: 86)), "#0000FF")
    }

    func testSquareMoveAndResizeStayInsideOriginalDisplay() throws {
        let state = try makeState()
        state.beginDrag(at: CGPoint(x: 30, y: 70))
        state.endDrag(at: CGPoint(x: -20, y: -50), square: true)
        XCTAssertEqual(state.selection, CGRect(x: 0, y: 40, width: 30, height: 30))
        XCTAssertTrue(state.beginEditDrag(at: CGPoint(x: 15, y: 55)))
        state.updateEditDrag(to: CGPoint(x: 150, y: 200))
        state.endEditDrag()
        XCTAssertEqual(state.selection, CGRect(x: 70, y: 50, width: 30, height: 30))
        XCTAssertTrue(state.beginEditDrag(at: CGPoint(x: 70, y: 50)))
        state.updateEditDrag(to: CGPoint(x: 140, y: 95))
        state.endEditDrag()
        XCTAssertEqual(state.selection, CGRect(x: 88, y: 68, width: 12, height: 12))
    }

    func testChangingDisplayResetsPreviousSelectionAndExportsActiveOne() throws {
        let first = try makeState(), second = try makeState(id: 2)
        let controller = OverlayController()
        controller.activate(first)
        first.selection = CGRect(x: 0, y: 0, width: 30, height: 30)
        first.commitStroke(Stroke(kind: .line))
        controller.activate(second)
        XCTAssertNil(first.selection)
        XCTAssertTrue(first.strokes.isEmpty)
        second.beginDrag(at: .zero)
        second.endDrag(at: CGPoint(x: 50, y: 40))
        var result: OverlayController.Result?
        controller.onResult = { result = $0 }
        controller.finalize(action: .copy)
        XCTAssertEqual(result?.displayID, 2)
        XCTAssertEqual(result?.image.width, 75)
    }
}
