import SwiftUI
import PDFKit
import AppKit
import CoreGraphics
import UniformTypeIdentifiers
import SealCore

// MARK: - 导出工具（P1 压缩 / P2 加密 / P3 导出图片 / 图像型 PDF）
//
// 栅格化统一走 CoreGraphics（线程安全，可整段后台执行）：
// 压缩、图像型 PDF、导出图片三件事共用 PDFRaster 引擎；
// 加密走 PDFKit 写出选项（矢量无损、批注保留）。

// MARK: 栅格化引擎

enum PDFRaster {
    /// 打开 PDF 数据（CG 线程安全，可后台调用）
    static func open(_ data: Data) -> CGPDFDocument? {
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        return CGPDFDocument(provider)
    }

    /// 渲染单页为位图（后台线程安全）。返回 (位图, 显示尺寸 pt)。
    /// 旋转页先按 /Rotate 转正（与 PDFExporter 共用 PageBox 同一套变换），再按 DPI 缩放。
    static func renderPage(_ doc: CGPDFDocument, index: Int, dpi: CGFloat) -> (image: CGImage, displaySize: CGSize)? {
        guard let page = doc.page(at: index + 1) else { return nil }
        let (angle, display, mb) = PageBox.rotationAndSize(of: page)
        let scale = max(dpi / 72, 0.1)
        let pw = max(Int(display.width * scale), 1)
        let ph = max(Int(display.height * scale), 1)
        guard let bmp = CGContext(data: nil, width: pw, height: ph, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        bmp.setFillColor(CGColor(gray: 1, alpha: 1))   // 白底：透明背景页避免导出黑底
        bmp.fill(CGRect(x: 0, y: 0, width: pw, height: ph))
        bmp.interpolationQuality = .high
        bmp.saveGState()
        PageBox.applyDisplayTransform(angle: angle, mediaBox: mb, in: bmp)
        bmp.scaleBy(x: scale, y: scale)   // 此时用户空间=显示空间(pt)，缩放映射到像素
        bmp.drawPDFPage(page)
        bmp.restoreGState()
        guard let img = bmp.makeImage() else { return nil }
        return (img, display)
    }

    /// JPEG 有损编码（控制压缩质量），解码回 CGImage
    static func jpeg(_ img: CGImage, quality: CGFloat) -> CGImage? {
        let rep = NSBitmapImageRep(cgImage: img)
        guard let data = rep.representation(using: .jpeg, properties: [.compressionFactor: quality]),
              let ns = NSImage(data: data) else { return nil }
        var rect = CGRect(origin: .zero, size: ns.size)
        return ns.cgImage(forProposedRect: &rect, context: nil, hints: nil)
    }

    /// 把整本 PDF 按指定 DPI/质量重写为位图 PDF（图像型 PDF / 压缩共用）。
    /// macOS 26 上 beginPDFPage 的 per-page MediaBox 不生效（PDFExporter 实测），
    /// 与盖章导出同策略：按显示尺寸分组写出临时文件，再由 PDFKit 按原页序合并。
    /// progress(i, total) 在后台线程回调，返回 false 可中止。
    /// 失败抛 PDFRasterError（调用方须提示用户，不得静默）。
    static func writeRasterPDF(from data: Data, dpi: CGFloat, jpegQuality: CGFloat?,
                               to url: URL, progress: @escaping (Int, Int) -> Bool) throws {
        guard let src = open(data), src.numberOfPages > 0 else { throw PDFRasterError.cannotReadSource }
        let total = src.numberOfPages
        let prefix = ".pdftool-raster-\(UUID().uuidString)-"
        var stale: [URL] = []
        defer { for u in stale { try? FileManager.default.removeItem(at: u) } }

        // 按显示尺寸分组（组内保持页序）；键保留两位小数，避免尺寸相差 <1pt 的页被并组
        var groups: [String: [Int]] = [:]
        var order: [String] = []
        for i in 0..<total {
            guard let page = src.page(at: i + 1) else { throw PDFRasterError.pageUnreadable(i + 1) }
            let key = sizeKey(displaySize(of: page))
            if groups[key] == nil { order.append(key) }
            groups[key, default: []].append(i)
        }

        // 逐组写临时 PDF：优先输出同目录，目录不可写（TCC 拒绝 / EPERM）时回退 App 临时目录
        var groupFiles: [String: URL] = [:]
        var done = 0
        for key in order {
            let pages = groups[key]!
            guard let firstIdx = pages.first,
                  let meta = renderPage(src, index: firstIdx, dpi: dpi) else {
                throw PDFRasterError.pageUnreadable((pages.first ?? 0) + 1)
            }
            var fileURL: URL?
            var groupCtx: CGContext?
            var lastAttempt = ""
            for dir in [url.deletingLastPathComponent(), URL(fileURLWithPath: NSTemporaryDirectory())] {
                let candidate = dir.appendingPathComponent("\(prefix)\(key).pdf")
                var mediaBox = CGRect(origin: .zero, size: meta.displaySize)
                if let c = CGContext(candidate as CFURL, mediaBox: &mediaBox, nil) {
                    fileURL = candidate
                    groupCtx = c
                    break
                }
                lastAttempt = "\(dir.path) errno=\(errno)"
            }
            guard let ctx = groupCtx, let fURL = fileURL else {
                throw PDFRasterError.cannotCreateContext(lastAttempt)
            }
            stale.append(fURL)
            for i in pages {
                guard progress(done, total) else { throw PDFRasterError.cancelled }
                guard let r = renderPage(src, index: i, dpi: dpi) else {
                    throw PDFRasterError.pageUnreadable(i + 1)
                }
                var img = r.image
                if let q = jpegQuality { img = jpeg(img, quality: q) ?? img }
                ctx.beginPDFPage(nil)
                ctx.draw(img, in: CGRect(origin: .zero, size: r.displaySize))
                ctx.endPDFPage()
                done += 1
            }
            ctx.closePDF()
            groupFiles[key] = fURL
        }

        // PDFKit 按原页序合并
        let merged = PDFDocument()
        var groupDocs: [String: PDFDocument] = [:]
        var counters: [String: Int] = [:]
        for (key, f) in groupFiles {
            guard let d = PDFDocument(url: f) else { throw PDFRasterError.cannotReadGroup(key) }
            groupDocs[key] = d
        }
        for i in 0..<total {
            guard let page = src.page(at: i + 1) else { throw PDFRasterError.pageUnreadable(i + 1) }
            let key = sizeKey(displaySize(of: page))
            guard let d = groupDocs[key] else { throw PDFRasterError.cannotReadGroup(key) }
            let idx = counters[key, default: 0]
            counters[key] = idx + 1
            guard let p = d.page(at: idx) else { throw PDFRasterError.pageLost(i + 1) }
            merged.insert(p, at: merged.pageCount)
        }
        guard merged.pageCount == total else {
            throw PDFRasterError.pageCountMismatch(expected: total, got: merged.pageCount)
        }
        guard let out = merged.dataRepresentation() else { throw PDFRasterError.cannotSerialize }

        // ⭐ 原子替换：先写同目录临时文件，成功后再 replaceItemAt。
        // 原实现先 removeItem 再 write，写失败（磁盘满/权限/TCC 拒绝）时目标文件已被删且无备份。
        try writeAtomically(out, to: url)
        _ = progress(total, total)
    }

    /// 页面显示尺寸（已叠加 /Rotate）——转发 SealCore 公共实现
    static func displaySize(of page: CGPDFPage) -> CGSize {
        PageBox.rotationAndSize(of: page).size
    }

    /// 分组键：两位小数，避免 Int 截断把 <1pt 差异的页并入同组
    static func sizeKey(_ s: CGSize) -> String {
        PageBox.sizeKey(s)
    }

    /// 原子写盘：同目录临时文件 → replaceItemAt（目标存在）或 moveItem（目标不存在）
    static func writeAtomically(_ data: Data, to url: URL) throws {
        let fm = FileManager.default
        let tmp = url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.lastPathComponent).tmp-\(UUID().uuidString)")
        do {
            try data.write(to: tmp, options: .atomic)
        } catch {
            try? fm.removeItem(at: tmp)
            throw PDFRasterError.writeFailed(url.path, error.localizedDescription)
        }
        do {
            if fm.fileExists(atPath: url.path) {
                _ = try fm.replaceItemAt(url, withItemAt: tmp)
            } else {
                try fm.moveItem(at: tmp, to: url)
            }
        } catch {
            try? fm.removeItem(at: tmp)
            throw PDFRasterError.writeFailed(url.path, error.localizedDescription)
        }
    }
}

enum PDFRasterError: LocalizedError {
    case cannotReadSource
    case pageUnreadable(Int)
    case cannotCreateContext(String)
    case cannotReadGroup(String)
    case pageLost(Int)
    case pageCountMismatch(expected: Int, got: Int)
    case cannotSerialize
    case writeFailed(String, String)
    case cancelled

    var errorDescription: String? {
        switch self {
        case .cannotReadSource:
            return L("无法读取文档（可能已加密或损坏）")
        case .pageUnreadable(let p):
            return LF("第 %d 页读取失败，已中止以免输出缺页", p)
        case .cannotCreateContext(let d):
            return LF("无法创建输出 PDF（%@）", d)
        case .cannotReadGroup(let k):
            return LF("临时分片读取失败（%@）", k)
        case .pageLost(let p):
            return LF("第 %d 页合并失败，已中止以免输出缺页", p)
        case .pageCountMismatch(let e, let g):
            return LF("页数不一致（应为 %d 页，实得 %d 页），已中止", e, g)
        case .cannotSerialize:
            return L("无法生成 PDF 数据")
        case .writeFailed(let path, let why):
            return LF("写入失败：%@（%@）", path, why)
        case .cancelled:
            return L("已取消")
        }
    }
}

// MARK: - 导出工具弹窗

enum ExportToolKind: Int, Identifiable {
    case compress, encrypt, images, imagePDF
    var id: Int { rawValue }
}

struct ExportToolsSheet: View {
    @State var kind: ExportToolKind
    /// 完成后回传状态栏文案
    let onDone: (String) -> Void

    @EnvironmentObject private var doc: DocumentStore
    @Environment(\.dismiss) private var dismiss

    @State private var running = false
    @State private var progressValue: Double = 0
    @State private var errorText: String?

    // 压缩
    @State private var compressLevel = 1
    // 加密
    @State private var openPwd = ""
    @State private var ownerPwd = ""
    // 导出图片
    @State private var imageFormat = 0   // 0 PNG 1 JPG
    @State private var imageDPI = 1      // 0 96 / 1 150 / 2 300
    // 图像型 PDF
    @State private var rasterDPI = 1

    private var pageCount: Int { max(doc.pageCount, 0) }
    private var srcSize: Int {
        guard let u = doc.url else { return 0 }
        return (try? FileManager.default.attributesOfItem(atPath: u.path)[.size] as? Int) ?? 0
    }

    static let dpiTable: [CGFloat] = [96, 150, 300]
    static let dpiLabels = [L("草稿 96 DPI"), L("标准 150 DPI"), L("高清 300 DPI")]

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(L("导出工具")).font(.headline)

            Picker("", selection: $kind) {
                Text(L("压缩大小")).tag(ExportToolKind.compress)
                Text(L("设置密码")).tag(ExportToolKind.encrypt)
                Text(L("导出为图片")).tag(ExportToolKind.images)
                Text(L("图像型 PDF")).tag(ExportToolKind.imagePDF)
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            Divider()

            Group {
                switch kind {
                case .compress: compressPane
                case .encrypt: encryptPane
                case .images: imagesPane
                case .imagePDF: imagePDFPane
                }
            }

            if running {
                VStack(alignment: .leading, spacing: 4) {
                    ProgressView(value: progressValue)
                    Text(LF("正在处理 %d 页…", pageCount))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if let e = errorText { Text(e).font(.callout).foregroundStyle(.red) }

            HStack {
                Spacer()
                Button(L("取消"), role: .cancel) {
                    dbgLog("导出sheet 点击[取消] kind=\(kind)")
                    DispatchQueue.main.async { dismiss() }
                }.keyboardShortcut(.cancelAction)
                    .buttonStyle(DialogButtonStyle())
                Button(actionLabel) { runTool() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(DialogButtonStyle(prominent: true))
                    .disabled(running || !canRun)
            }
        }
        .padding(22)
        .frame(width: 480)
        .dialogCard()
        .onAppear { dbgLog("导出sheet 出现 kind=\(kind) pages=\(pageCount)") }
        .onDisappear { dbgLog("导出sheet 消失") }
        .onChange(of: kind) { k in dbgLog("导出sheet 切换标签 → \(k)") }
    }

    private var actionLabel: String {
        switch kind {
        case .compress: return L("压缩并保存…")
        case .encrypt: return L("加密并保存…")
        case .images: return L("导出图片…")
        case .imagePDF: return L("生成图像型 PDF…")
        }
    }

    private var canRun: Bool {
        guard doc.document != nil, doc.url != nil, pageCount > 0 else { return false }
        // 加密：打开密码与编辑密码至少填一项（与 runEncrypt 的校验保持一致，
        // 原实现只认打开密码 → 只设编辑密码时按钮永远置灰）
        if kind == .encrypt {
            return !openPwd.trimmingCharacters(in: .whitespaces).isEmpty
                || !ownerPwd.trimmingCharacters(in: .whitespaces).isEmpty
        }
        return true
    }

    // MARK: 各工具参数区

    private var compressPane: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(L("压缩方式")).foregroundStyle(.secondary)
            Picker("", selection: $compressLevel) {
                Text(L("无损优化（重写文档，体积略减）")).tag(0)
                Text(L("高清压缩（200 DPI）")).tag(1)
                Text(L("标准压缩（150 DPI）")).tag(2)
                Text(L("高度压缩（96 DPI）")).tag(3)
            }
            .pickerStyle(.radioGroup)
            .labelsHidden()
            if compressLevel > 0 {
                Text(L("图像压缩会把每页转为位图（文字不可选中），扫描件与图片型文档体积显著减小"))
                    .font(.caption).foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text(L("保持文字矢量与可选中，仅重写文档结构去冗余"))
                    .font(.caption).foregroundStyle(.tertiary)
            }
            Text(LF("当前文件大小：%@", ByteCountFormatter.string(fromByteCount: Int64(srcSize), countStyle: .file)))
                .font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var encryptPane: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text(L("打开密码")).foregroundStyle(.secondary)
                    .frame(width: 72, alignment: .leading)
                SecureField(L("可选，留空则打开不需密码"), text: $openPwd)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 210)
            }
            HStack(spacing: 8) {
                Text(L("编辑密码")).foregroundStyle(.secondary)
                    .frame(width: 72, alignment: .leading)
                SecureField(L("可选，留空则编辑不受限"), text: $ownerPwd)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 210)
            }
            Text(L("打开密码：打开此 PDF 时必须输入。编辑密码：可直接打开阅读，但编辑被锁定，输入编辑密码解锁；也可用来打开设置了打开密码的文件。两项至少填一项。"))
                .font(.caption).foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var imagesPane: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text(L("图片格式")).foregroundStyle(.secondary)
                Picker("", selection: $imageFormat) {
                    Text("PNG").tag(0)
                    Text("JPG").tag(1)
                }
                .pickerStyle(.segmented).labelsHidden().frame(width: 140)
            }
            HStack(spacing: 8) {
                Text(L("分辨率")).foregroundStyle(.secondary)
                Picker("", selection: $imageDPI) {
                    ForEach(0..<ExportToolsSheet.dpiLabels.count, id: \.self) { i in
                        Text(ExportToolsSheet.dpiLabels[i]).tag(i)
                    }
                }
                .pickerStyle(.menu).labelsHidden().frame(width: 160)
            }
            Text(LF("将为 %d 页每页生成一张图片，输出到所选文件夹（文件名形如「%@-001.png」）",
                    pageCount, doc.url?.deletingPathExtension().lastPathComponent ?? L("文档")))
                .font(.caption).foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var imagePDFPane: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text(L("分辨率")).foregroundStyle(.secondary)
                Picker("", selection: $rasterDPI) {
                    ForEach(0..<ExportToolsSheet.dpiLabels.count, id: \.self) { i in
                        Text(ExportToolsSheet.dpiLabels[i]).tag(i)
                    }
                }
                .pickerStyle(.menu).labelsHidden().frame(width: 160)
            }
            Text(L("每页转为整幅位图，内容不可选中、不可编辑，适合对外发送防改动版本；文字将不可搜索。"))
                .font(.caption).foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: 执行

    private func runTool() {
        dbgLog("导出sheet 点击[执行] kind=\(kind)")
        errorText = nil
        guard let d = doc.document else { return }
        switch kind {
        case .compress: runCompress(d)
        case .encrypt: runEncrypt(d)
        case .images: runImages(d)
        case .imagePDF: runImagePDF(d)
        }
    }

    private func beginRun() { running = true; progressValue = 0 }
    private func endRun(_ msg: String?) {
        running = false
        progressValue = 0
        if let msg {
            onDone(msg)
            dismiss()
        }
    }

    /// 后台整段执行，主线程收结果
    private func background(_ work: @escaping @Sendable () -> String?, progress: @escaping (Double) -> Void = { _ in }) {
        beginRun()
        DispatchQueue.global(qos: .userInitiated).async {
            let result = work()
            DispatchQueue.main.async { endRun(result) }
        }
    }

    /// 失败时在面板内红字提示（不自动关窗，便于用户看到原因）
    private func fail(_ msg: String) {
        running = false
        progressValue = 0
        errorText = msg
    }

    // 压缩：内存文档快照 → 后台压缩 → 状态栏回报前后大小
    // ⭐ 快照与路径字符串一律在主线程取好；后台线程只碰 Data（PDFKit 非线程安全）
    private func runCompress(_ d: PDFDocument) {
        let panel = NSSavePanel()
        let srcURL = doc.url
        let stem = srcURL?.deletingPathExtension().lastPathComponent ?? L("文档")
        panel.directoryURL = srcURL?.deletingLastPathComponent()
        panel.nameFieldStringValue = "\(stem)-\(L("压缩")).pdf"
        panel.allowedContentTypes = [.pdf]
        presentPanel(panel) {
            guard let target = panel.url else { return }
            let data = d.dataRepresentation() ?? Data()
            let before = srcFileSize(of: srcURL)
            let level = compressLevel
            background {
                guard !data.isEmpty else { return L("压缩失败：无法读取文档") }
                let out: Data?
                do {
                    switch level {
                    case 0:
                        out = PDFDocument(data: data)?.dataRepresentation()   // 重写去冗余
                    default:
                        let dpi: CGFloat = level == 1 ? 200 : (level == 2 ? 150 : 96)
                        let q: CGFloat = level == 1 ? 0.85 : (level == 2 ? 0.72 : 0.55)
                        let tmp = FileManager.default.temporaryDirectory
                            .appendingPathComponent("compress-\(UUID().uuidString).pdf")
                        defer { try? FileManager.default.removeItem(at: tmp) }
                        var last = 0.0
                        try PDFRaster.writeRasterPDF(from: data, dpi: dpi, jpegQuality: q, to: tmp) { i, n in
                            let v = Double(i) / Double(max(n, 1))
                            if v - last > 0.02 || i == n {
                                last = v
                                DispatchQueue.main.async { self.progressValue = v }
                            }
                            return true
                        }
                        out = try Data(contentsOf: tmp)
                    }
                } catch {
                    return LF("压缩失败：%@", LError(error))
                }
                guard let outData = out, !outData.isEmpty else { return L("压缩失败：无法生成压缩文档") }
                do {
                    try PDFRaster.writeAtomically(outData, to: target)
                } catch {
                    return LF("写入失败，请检查目标位置是否可写（%@）", LError(error))
                }
                return LF("已压缩：%@（%@ → %@）", target.lastPathComponent,
                          ByteCountFormatter.string(fromByteCount: Int64(before), countStyle: .file),
                          ByteCountFormatter.string(fromByteCount: Int64(outData.count), countStyle: .file))
            }
        }
    }

    // 加密：PDFKit 写出选项（矢量无损，批注保留）
    // 打开密码 = user password（打开文件必须输入）；编辑密码 = owner password（可打开阅读但编辑锁定，输密码解锁）
    private func runEncrypt(_ d: PDFDocument) {
        let open = openPwd.trimmingCharacters(in: .whitespaces)
        let edit = ownerPwd.trimmingCharacters(in: .whitespaces)
        guard !open.isEmpty || !edit.isEmpty else {
            errorText = L("打开密码与编辑密码至少填一项")
            return
        }
        let panel = NSSavePanel()
        let stem = doc.url?.deletingPathExtension().lastPathComponent ?? L("文档")
        panel.directoryURL = doc.url?.deletingLastPathComponent()
        panel.nameFieldStringValue = "\(stem)-\(L("加密")).pdf"
        panel.allowedContentTypes = [.pdf]
        presentPanel(panel) {
            guard let target = panel.url else { return }
            let data = d.dataRepresentation() ?? Data()
            background {
                guard !data.isEmpty else { return L("加密失败：无法读取文档") }
                guard let dd = PDFDocument(data: data) else { return L("加密失败：无法读取文档") }
                let ok = dd.write(to: target, withOptions: [
                    .userPasswordOption: open,                      // 空 = 打开不需密码
                    .ownerPasswordOption: edit.isEmpty ? open : edit,
                ])
                guard ok else { return L("加密失败：写入被拒绝") }
                let tail: String
                switch (!open.isEmpty, !edit.isEmpty) {
                case (true, true):   tail = L("打开与编辑均需密码")
                case (true, false):  tail = L("打开需密码")
                default:             tail = L("可直接打开阅读，编辑需密码")
                }
                return LF("已加密导出：%@（%@）", target.lastPathComponent, tail)
            }
        }
    }

    // 导出图片：选文件夹 → 逐页渲染
    private func runImages(_ d: PDFDocument) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.message = L("选择图片输出文件夹")
        presentPanel(panel) {
            guard let dir = panel.url else { return }
            let useJPG = imageFormat == 1
            let dpi = ExportToolsSheet.dpiTable[imageDPI]
            let ext = useJPG ? "jpg" : "png"
            let stem = doc.url?.deletingPathExtension().lastPathComponent ?? L("文档")
            let data = d.dataRepresentation() ?? Data()
            background {
                guard let src = PDFRaster.open(data), src.numberOfPages > 0 else { return L("导出失败：无法读取文档") }
                let total = src.numberOfPages
                let digits = max(String(total).count, 3)
                for i in 0..<total {
                    guard let r = PDFRaster.renderPage(src, index: i, dpi: dpi) else {
                        return LF("导出失败：第 %d 页渲染失败", i + 1)
                    }
                    var img = r.image
                    if useJPG { img = PDFRaster.jpeg(img, quality: 0.9) ?? img }
                    let rep = NSBitmapImageRep(cgImage: img)
                    guard let fileData = rep.representation(
                        using: useJPG ? .jpeg : .png,
                        properties: useJPG ? [.compressionFactor: 0.9] : [:]) else {
                        return LF("导出失败：第 %d 页编码失败", i + 1)
                    }
                    let url = dir.appendingPathComponent(
                        String(format: "%@-%0\(digits)d.%@", stem, i + 1, ext))
                    do { try fileData.write(to: url) } catch {
                        return L("写入失败，请检查目标文件夹是否可写")
                    }
                    let v = Double(i + 1) / Double(total)
                    DispatchQueue.main.async { self.progressValue = v }
                }
                return LF("已导出 %d 张图片：%@", total, dir.path)
            }
        }
    }

    // 图像型 PDF
    private func runImagePDF(_ d: PDFDocument) {
        let panel = NSSavePanel()
        let stem = doc.url?.deletingPathExtension().lastPathComponent ?? L("文档")
        panel.directoryURL = doc.url?.deletingLastPathComponent()
        panel.nameFieldStringValue = "\(stem)-\(L("图像版")).pdf"
        panel.allowedContentTypes = [.pdf]
        presentPanel(panel) {
            guard let target = panel.url else { return }
            let dpi = ExportToolsSheet.dpiTable[rasterDPI]
            let data = d.dataRepresentation() ?? Data()
            background {
                guard !data.isEmpty else { return L("生成失败：无法读取文档") }
                do {
                    var last = 0.0
                    try PDFRaster.writeRasterPDF(from: data, dpi: dpi, jpegQuality: 0.9, to: target) { i, n in
                        let v = Double(i) / Double(max(n, 1))
                        if v - last > 0.02 || i == n {
                            last = v
                            DispatchQueue.main.async { self.progressValue = v }
                        }
                        return true
                    }
                } catch {
                    return LF("生成失败：%@", LError(error))
                }
                return LF("已生成图像型 PDF：%@", target.lastPathComponent)
            }
        }
    }

    private func srcFileSize(of url: URL?) -> Int {
        guard let u = url else { return 0 }
        return (try? FileManager.default.attributesOfItem(atPath: u.path)[.size] as? Int) ?? 0
    }
}
