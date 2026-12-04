import Foundation
import CoreGraphics
import PDFKit

public enum SealError: LocalizedError {
    case cannotOpenInput
    case cannotCreateContext(String)
    case badSealImage
    case pageUnreadable(Int)
    case sealImageMissing(Int)
    case pageLost(Int)
    case pageCountMismatch(expected: Int, got: Int)

    public var errorDescription: String? {
        switch self {
        case .cannotOpenInput: return "无法打开输入 PDF（可能已加密或损坏）"
        case .cannotCreateContext(let stage): return "无法创建输出 PDF（\(stage)）"
        case .badSealImage: return "印章图片无效"
        case .pageUnreadable(let p): return "第 \(p) 页读取失败，已中止以免输出缺页"
        case .sealImageMissing(let k): return "第 \(k) 枚章的图缺失，已中止以免输出缺章"
        case .pageLost(let p): return "第 \(p) 页合并失败，已中止以免输出缺页"
        case .pageCountMismatch(let e, let g): return "页数不一致（应为 \(e) 页，实得 \(g) 页），已中止"
        }
    }

    /// 本地化键（中文原文，%d / %@ 占位）与格式参数。
    /// SealCore 是纯算法库、不依赖 UI 层词典，故只暴露键与参数，由 UI 层用 LF() 取当前语言文案。
    /// `errorDescription` 保留给 CLI / 日志使用。
    public var localization: (key: String, args: [CVarArg]) {
        switch self {
        case .cannotOpenInput:
            return ("无法打开输入 PDF（可能已加密或损坏）", [])
        case .cannotCreateContext(let stage):
            return ("无法创建输出 PDF（%@）", [stage])
        case .badSealImage:
            return ("印章图片无效", [])
        case .pageUnreadable(let p):
            return ("第 %d 页读取失败，已中止以免输出缺页", [p])
        case .sealImageMissing(let k):
            return ("第 %d 枚章的图缺失，已中止以免输出缺章", [k])
        case .pageLost(let p):
            return ("第 %d 页合并失败，已中止以免输出缺页", [p])
        case .pageCountMismatch(let e, let g):
            return ("页数不一致（应为 %d 页，实得 %d 页），已中止", [e, g])
        }
    }
}

public enum PDFExporter {
    /// 将盖章后的 PDF 写入 output。一律另存，不触碰原文件。
    /// placements 的 destRect 基于显示空间（已考虑 /Rotate）。
    ///
    /// 实现说明：macOS 26 上 beginPDFPage 的 per-page MediaBox 不生效，
    /// 故按页面尺寸分组写出临时 PDF，再由 PDFKit 按原始页序合并（保持矢量）。
    public static func export(input: URL, output: URL,
                              placements: [StampPlacement],
                              seal: CGImage) throws {
        try export(input: input, output: output, placements: placements, seals: [0: seal])
    }

    /// 多章版本：placement.sealKey 对应 seals 字典的键
    /// watermark：可选文本水印层，绘制在原页之上、章之下；watermarkPages 为 0-based 闭区间页码（nil = 全部页）
    public static func export(input: URL, output: URL,
                              placements: [StampPlacement],
                              seals: [Int: CGImage],
                              watermark: WatermarkConfig? = nil,
                              watermarkPages: ClosedRange<Int>? = nil) throws {
        guard let doc = CGPDFDocument(input as CFURL) else { throw SealError.cannotOpenInput }
        let pageCount = doc.numberOfPages
        // PDFKit 侧文档：用于压平原文件的注释层（外部工具如 PDF Expert 未压平的印章/批注）。
        // drawPDFPage 只画页面内容流会丢弃注释；PDFPage.draw(with:to:) 内容+注释一起画，
        // 且内部自动处理 /Rotate（实验证实：不手动加旋转变换时，内容与注释几何与 PDFKit 显示完全一致；
        // 叠加手动变换反而双重旋转）。压平页绘制后当前用户空间即显示空间，水印/章直接按显示坐标绘制。
        let kitDoc = PDFDocument(url: input)

        struct PageMeta {
            let index: Int          // 0-based 原始页码
            let angle: Int          // 归一化旋转角 0/90/180/270
            let size: CGSize        // 显示尺寸
            let mb: CGRect
        }
        var metas: [PageMeta] = []
        for i in 0..<pageCount {
            // ⭐ 不再静默 continue：缺页即抛错，避免输出少页而用户无感知
            guard let page = doc.page(at: i + 1) else { throw SealError.pageUnreadable(i + 1) }
            let (angle, size, mb) = PageBox.rotationAndSize(of: page)
            metas.append(PageMeta(index: i, angle: angle, size: size, mb: mb))
        }

        var byPage: [Int: [StampPlacement]] = [:]
        for p in placements { byPage[p.pageIndex, default: []].append(p) }

        // 按显示尺寸分组（组内保持页序）
        var groups: [String: [PageMeta]] = [:]
        for m in metas { groups[PageBox.sizeKey(m.size), default: []].append(m) }

        // 临时组文件优先放输出文件同目录（/var/folders 临时目录在本机曾有被即时回收的异常）；
        // 输出目录不可写（如 macOS TCC 拒绝 → errno=1 EPERM，App 重装后签名变化会使
        // 「完全磁盘访问」授权静默失效）时，回退到 App 自身临时目录（无需任何授权）。
        let primaryDir = output.deletingLastPathComponent()
        let tmpPrefix = ".pdfseal-tmp-\(UUID().uuidString)-"
        var staleCleanup: [URL] = []
        defer {
            for u in staleCleanup { try? FileManager.default.removeItem(at: u) }
        }

        var groupFiles: [String: URL] = [:]
        for (key, pages) in groups {
            guard let first = pages.first else { continue }
            var fileURL: URL?
            var groupCtx: CGContext?
            var lastAttempt = ""
            for dir in [primaryDir, URL(fileURLWithPath: NSTemporaryDirectory())] {
                let candidate = dir.appendingPathComponent("\(tmpPrefix)\(key).pdf")
                var mb = CGRect(origin: .zero, size: first.size)
                if let c = CGContext(candidate as CFURL, mediaBox: &mb, nil) {
                    fileURL = candidate
                    groupCtx = c
                    break
                }
                lastAttempt = "\(dir.path) errno=\(errno)"
            }
            guard let url = fileURL, let ctx = groupCtx else {
                throw SealError.cannotCreateContext("group ctx 两个目录均失败：\(lastAttempt)")
            }
            staleCleanup.append(url)
            for m in pages {
                ctx.beginPDFPage(nil)
                if let kitPage = kitDoc?.page(at: m.index), !kitPage.annotations.isEmpty {
                    // 压平注释层：内容+注释一起绘入，/Rotate 由 PDFKit 内部处理。
                    // 绘制后当前用户空间即显示空间（勿再叠加手动旋转，否则双重旋转）。
                    kitPage.draw(with: .mediaBox, to: ctx)
                } else {
                    // 原页内容：显示空间 → 原始用户空间
                    ctx.saveGState()
                    PageBox.applyDisplayTransform(angle: m.angle, mediaBox: m.mb, in: ctx)
                    if let page = doc.page(at: m.index + 1) {
                        ctx.drawPDFPage(page)
                    }
                    ctx.restoreGState()
                }
                // 水印层：WatermarkRenderer 契约为页面显示坐标系，须画在变换外（此前画在
                // 旋转变换内导致旋转页水印错位），垫在章之下
                if let wm = watermark,
                   watermarkPages?.contains(m.index) ?? true {
                    WatermarkRenderer.draw(wm, in: ctx, pageSize: m.size)
                }

                for pl in (byPage[m.index] ?? []).sorted(by: { $0.source.minX < $1.source.minX }) {
                    // ⭐ 章图缺失不再静默跳过：缺章会让用户以为已盖章成功
                    guard let sealImg = seals[pl.sealKey] else { throw SealError.sealImageMissing(pl.sealKey) }
                    drawPlacement(pl, seal: sealImg, in: ctx)
                }
                ctx.endPDFPage()
            }
            ctx.closePDF()
            groupFiles[key] = fileURL
        }

        // PDFKit 按原始页序合并
        let merged = PDFDocument()
        var groupDocs: [String: PDFDocument] = [:]
        var counters: [String: Int] = [:]
        for (key, fileURL) in groupFiles {
            // ⭐ 分组文档打不开不再静默跳过（会缺整组尺寸的页）
            guard let d = PDFDocument(url: fileURL) else { throw SealError.cannotCreateContext("group readback \(key)") }
            groupDocs[key] = d
        }
        for m in metas {
            let key = PageBox.sizeKey(m.size)
            guard let d = groupDocs[key] else { throw SealError.pageLost(m.index + 1) }
            let idx = counters[key, default: 0]
            counters[key] = idx + 1
            guard let page = d.page(at: idx) else { throw SealError.pageLost(m.index + 1) }
            merged.insert(page, at: merged.pageCount)
        }
        guard merged.pageCount == metas.count else {
            throw SealError.pageCountMismatch(expected: metas.count, got: merged.pageCount)
        }
        guard let data = merged.dataRepresentation() else { throw SealError.cannotCreateContext("merge dataRepresentation") }
        try data.write(to: output, options: .atomic)
    }

    /// 绘制单枚贴片（供 SealTool 验证复用）
    public static func drawPlacement(_ pl: StampPlacement, seal: CGImage, in ctx: CGContext) {
        let iw = CGFloat(seal.width), ih = CGFloat(seal.height)
        let crop = CGRect(x: pl.source.minX * iw, y: pl.source.minY * ih,
                          width: pl.source.width * iw, height: pl.source.height * ih)
        guard let img = seal.cropping(to: crop) else { return }
        ctx.saveGState()
        ctx.setAlpha(pl.opacity)
        if pl.rotation != 0 {
            ctx.translateBy(x: pl.destRect.midX, y: pl.destRect.midY)
            ctx.rotate(by: -pl.rotation * .pi / 180)
            ctx.draw(img, in: CGRect(x: -pl.destRect.width / 2, y: -pl.destRect.height / 2,
                                     width: pl.destRect.width, height: pl.destRect.height))
        } else {
            ctx.draw(img, in: pl.destRect)
        }
        ctx.restoreGState()
    }
}
