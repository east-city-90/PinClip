import AppKit
import XCTest
@testable import PinClip

final class HistoryTests: XCTestCase {
    private func item(_ id: Int64, text: String = "", pinned: Bool = false) -> ClipItem {
        ClipItem(id: id, kind: .text, textContent: text, mediaPath: nil, thumbPath: nil,
                 sourceApp: nil, sourceName: nil, sourceURL: nil, width: nil, height: nil,
                 pinned: pinned, hitCount: 1, createdAt: Date(), charCount: nil)
    }

    func testNavigationAndGroupingAcrossPages() {
        var list = HistoryList(page: HistoryPage(pinned: [item(9, pinned: true)], items: [item(5), item(4)]))
        list.append([item(4), item(3), item(2)])
        XCTAssertEqual(list.rows.compactMap(\.header), ["★ 置顶", "今天"])
        XCTAssertEqual(list.items.map(\.id), [5, 4, 3, 2])
        XCTAssertEqual(list.movedID(from: 5, by: -1), 9)
        XCTAssertEqual(list.movedID(from: 9, by: -1), 9)
        XCTAssertEqual(list.movedID(from: 4, by: 1), 3)
        XCTAssertEqual(list.movedID(from: 2, by: 1), 2)
        XCTAssertNil(list.item(1))
        XCTAssertNil(HistoryList().movedID(from: nil, by: 1))
    }

    func testLongTextNavigationKeepsFullPayload() throws {
        let text = String(repeating: "大段文本\n👨‍👩‍👦", count: 50_000)
        let items = (1...5000).map { item(Int64($0), text: text) }
        let list = HistoryList(page: HistoryPage(pinned: [], items: items))
        var id: Int64? = 1
        for _ in 1..<items.count {
            id = list.movedID(from: id, by: 1)
            XCTAssertEqual(list.item(id)?.id, id)
        }
        let selected = try XCTUnwrap(list.item(id))
        XCTAssertEqual(selected.id, 5000)
        XCTAssertEqual(selected.listPreview.count, 160)
        XCTAssertFalse(selected.listPreview.contains("\n"))
        XCTAssertEqual(selected.textContent, text)
    }

    func testThumbnailAndDetailCacheUseSeparateSizes() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
        defer { try? FileManager.default.removeItem(at: url) }
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 2400, height: 1200, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        let source = try XCTUnwrap(context.makeImage())
        try XCTUnwrap(ImageKit.pngData(source)).write(to: url)
        async let thumb = ImageCache.loadThumb(path: url.path)
        async let detail = ImageCache.loadDetail(path: url.path)
        let (small, large) = await (thumb, detail)
        XCTAssertEqual(small?.size, CGSize(width: 64, height: 32))
        XCTAssertEqual(large?.size, CGSize(width: 1600, height: 800))
    }

    @MainActor
    func testDatabasePagingSelectionAndSearch() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = HistoryStore(databaseURL: directory.appendingPathComponent("test.db")) { AppSettings() }
        let settings = SettingsStore(fileURL: directory.appendingPathComponent("settings.json"))
        let app = AppState(settingsStore: settings)
        let vm = PanelVM(store: store, appState: app)
        let source = AppSource(bundleID: "example.test", name: "Test")
        let large = String(repeating: "长文本\n", count: 20_000) + "尾部关键词"
        XCTAssertTrue(store.record(text: large, source: source))
        for i in 1...210 {
            XCTAssertTrue(store.record(text: "row-\(i)", source: source))
        }
        let pinned = try XCTUnwrap(store.latestTextItem())
        XCTAssertTrue(store.togglePin(id: pinned.id))
        vm.resetForShow()
        XCTAssertEqual(vm.selectedItem?.textContent, "row-209")
        vm.detailTransformed = "old"
        vm.detailTransformKey = "upper"
        vm.moveSelection(-1)
        XCTAssertEqual(vm.selectedID, pinned.id)
        XCTAssertNil(vm.detailTransformed)
        XCTAssertNil(vm.detailTransformKey)
        vm.moveSelection(1)
        XCTAssertEqual(vm.selectedItem?.textContent, "row-209")
        XCTAssertTrue(vm.hasMore)
        vm.loadMore()
        for _ in 0..<200 where vm.loadingMore { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertFalse(vm.loadingMore)
        XCTAssertFalse(vm.hasMore)
        XCTAssertEqual(vm.pinned.count, 1)
        XCTAssertEqual(vm.items.count, 210)
        XCTAssertEqual(vm.items.last?.textContent, large)
        vm.resetForShow()
        vm.loadMore()
        vm.query = "尾部关键词"
        vm.reload()
        await Task.yield()
        XCTAssertEqual(vm.list.ordered.count, 1)
        XCTAssertEqual(vm.selectedItem?.textContent, large)
    }
}
