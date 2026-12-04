import XCTest
import CoreGraphics
import PDFKit
@testable import SealCore

/// SealCore 核心算法回归测试。
/// 覆盖：显示尺寸换算、分组键精度、骑缝切分几何、导出页数守恒与错误抛出。
final class SealCoreTests: XCTestCase {

    private var workDir: URL!

    override func setUpWithError() throws {
        workDir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("sealcore-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: workDir)
    }

    // MARK: - 分组键精度

    func testSizeKeyKeepsSubPointDifference() {
        // 尺寸相差 <1pt 的页必须分到不同组，否则会套错 mediaBox
        XCTAssertNotEqual(PageBox.sizeKey(CGSize(width: 595.28, height: 841.89)),
                          PageBox.sizeKey(CGSize(width: 595.99, height: 841.89)))
        // 完全相同的尺寸必须同组
        XCTAssertEqual(PageBox.sizeKey(CGSize(width: 595.28, height: 841.89)),
                       PageBox.sizeKey(CGSize(width: 595.28, height: 841.89)))
    }

    // MARK: - 显示尺寸（/Rotate 换算）

    func testDisplayedSizeSwapsOnQuarterRotation() throws {
        let url = workDir.appendingPathComponent("rot.pdf")
        try TestPDFGenerator.generate(url: url, pages: 3, rotatePages: [1])
        let doc = try XCTUnwrap(CGPDFDocument(url as CFURL))

        let p0 = try XCTUnwrap(doc.page(at: 1))
        let (angle0, size0, _) = PageBox.rotationAndSize(of: p0)
        XCTAssertEqual(angle0, 0)
        XCTAssertEqual(size0.width, 595, accuracy: 1)
        XCTAssertEqual(size0.height, 842, accuracy: 1)

        let p1 = try XCTUnwrap(doc.page(at: 2))
        let (angle1, size1, _) = PageBox.rotationAndSize(of: p1)
        XCTAssertEqual(angle1, 90)
        // 旋转 90° 后显示尺寸宽高互换
        XCTAssertEqual(size1.width, 842, accuracy: 1)
        XCTAssertEqual(size1.height, 595, accuracy: 1)
    }

    func testDisplayTransformIsIdentityForUnrotatedPage() throws {
        let url = workDir.appendingPathComponent("norot.pdf")
        try TestPDFGenerator.generate(url: url, pages: 1)
        let doc = try XCTUnwrap(CGPDFDocument(url as CFURL))
        let page = try XCTUnwrap(doc.page(at: 1))
        let (angle, _, mb) = PageBox.rotationAndSize(of: page)

        let ctx = try XCTUnwrap(CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8,
                                          bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let before = ctx.ctm
        PageBox.applyDisplayTransform(angle: angle, mediaBox: mb, in: ctx)
        XCTAssertEqual(ctx.ctm, before, "未旋转页不应叠加任何变换")
    }

    // MARK: - 骑缝章切分几何

    private func a4Pages(_ n: Int) -> [CGSize] {
        (0..<n).map { _ in CGSize(width: 595, height: 842) }
    }

    func testQifengEvenSplitProducesOneSlicePerPage() {
        var c = QifengConfig()
        c.range = 0...4
        let pls = StampGeometry.qifeng(config: c, pageSizes: a4Pages(5), sealAspect: 1, opacity: 1)
        XCTAssertEqual(pls.count, 5, "均分模式每页应恰好一条")
        XCTAssertEqual(pls.map(\.pageIndex), [0, 1, 2, 3, 4], "页序必须与原文档一致")
    }

    func testQifengSlicesStayInsidePage() {
        var c = QifengConfig()
        c.range = 0...6
        let sizes = a4Pages(7)
        for pl in StampGeometry.qifeng(config: c, pageSizes: sizes, sealAspect: 1.4, opacity: 1) {
            let page = sizes[pl.pageIndex]
            XCTAssertGreaterThanOrEqual(pl.destRect.minX, -0.01, "贴片不得越出页面左缘")
            XCTAssertLessThanOrEqual(pl.destRect.maxX, page.width + 0.01, "贴片不得越出页面右缘")
            XCTAssertGreaterThanOrEqual(pl.destRect.minY, -0.01)
            XCTAssertLessThanOrEqual(pl.destRect.maxY, page.height + 0.01)
        }
    }

    func testQifengFirstPageLargerCoversFullSeal() {
        var c = QifengConfig()
        c.range = 0...4
        c.firstPageLarger = true
        c.firstPageRatio = 0.25
        c.middleRatioEnabled = true
        c.middleRatio = 0.1
        let pls = StampGeometry.qifeng(config: c, pageSizes: a4Pages(5), sealAspect: 1, opacity: 1)
        // 各页源区间必须首尾相接、完整覆盖 [0,1]
        let sorted = pls.sorted { $0.source.minX < $1.source.minX }
        XCTAssertEqual(sorted.first?.source.minX ?? -1, 0, accuracy: 1e-6)
        XCTAssertEqual(sorted.last?.source.maxX ?? -1, 1, accuracy: 1e-6)
        for i in 1..<sorted.count {
            XCTAssertEqual(sorted[i].source.minX, sorted[i - 1].source.maxX, accuracy: 1e-6,
                           "源区间必须连续，不得重叠或留空")
        }
    }

    func testQifengEmptyRangeYieldsNoSlice() {
        var c = QifengConfig()
        c.range = 0...0
        XCTAssertTrue(StampGeometry.qifeng(config: c, pageSizes: [], sealAspect: 1, opacity: 1).isEmpty)
    }

    // MARK: - 导出页数守恒

    func testExportPreservesPageCountAndOrder() throws {
        let src = workDir.appendingPathComponent("src.pdf")
        let out = workDir.appendingPathComponent("out.pdf")
        try TestPDFGenerator.generate(url: src, pages: 4, rotatePages: [2])

        let seal = try makeSealImage()
        var q = QifengConfig()
        q.range = 0...3
        let pls = StampGeometry.qifeng(config: q, pageSizes: a4Pages(4), sealAspect: 1, opacity: 1)
        var placements = pls
        for i in placements.indices { placements[i].sealKey = 0 }

        try PDFExporter.export(input: src, output: out, placements: placements, seals: [0: seal])

        let doc = try XCTUnwrap(PDFDocument(url: out))
        XCTAssertEqual(doc.pageCount, 4, "导出不得丢页")
        // 旋转页的显示尺寸在导出后仍应保持宽高互换
        let rotated = try XCTUnwrap(doc.page(at: 2))
        let size = PageBox.displayedSize(rotated)
        XCTAssertEqual(size.width, 842, accuracy: 2)
        XCTAssertEqual(size.height, 595, accuracy: 2)
    }

    func testExportThrowsWhenSealImageMissing() throws {
        let src = workDir.appendingPathComponent("src2.pdf")
        let out = workDir.appendingPathComponent("out2.pdf")
        try TestPDFGenerator.generate(url: src, pages: 2)
        var q = QifengConfig()
        q.range = 0...1
        var pls = StampGeometry.qifeng(config: q, pageSizes: a4Pages(2), sealAspect: 1, opacity: 1)
        for i in pls.indices { pls[i].sealKey = 7 }   // seals 字典里没有 7

        XCTAssertThrowsError(try PDFExporter.export(input: src, output: out,
                                                   placements: pls, seals: [:])) { error in
            guard case SealError.sealImageMissing(let k) = error else {
                return XCTFail("应抛 sealImageMissing，实际：\(error)")
            }
            XCTAssertEqual(k, 7)
        }
    }

    func testExportWithoutPlacementsStillCopiesAllPages() throws {
        let src = workDir.appendingPathComponent("src3.pdf")
        let out = workDir.appendingPathComponent("out3.pdf")
        try TestPDFGenerator.generate(url: src, pages: 3)
        try PDFExporter.export(input: src, output: out, placements: [], seals: [:])
        XCTAssertEqual(try XCTUnwrap(PDFDocument(url: out)).pageCount, 3)
    }

    // MARK: - 辅助

    private func makeSealImage() throws -> CGImage {
        let url = workDir.appendingPathComponent("seal.png")
        try SealImageGenerator.generate(url: url, side: 200)
        let data = try Data(contentsOf: url)
        let rep = try XCTUnwrap(NSBitmapImageRep(data: data))
        return try XCTUnwrap(rep.cgImage)
    }
}
