import Foundation
import PDFKit
import CoreGraphics

public enum PageBox {
    /// 页面显示尺寸（已叠加 /Rotate；PDFKit bounds(for:) 不含旋转，需手动换算）
    public static func displayedSize(_ page: PDFPage) -> CGSize {
        let b = page.bounds(for: .mediaBox).size
        let r = Int(page.rotation) % 360
        return (r == 90 || r == 270) ? CGSize(width: b.height, height: b.width) : b
    }

    // MARK: - CoreGraphics 侧（PDFExporter / PDFRaster 共用）

    /// CGPDFPage 的归一化旋转角（0/90/180/270）与显示尺寸。
    /// 与 `displayedSize(_: PDFPage)` 同语义，供纯 CG 管线（不经 PDFKit）使用。
    public static func rotationAndSize(of page: CGPDFPage) -> (angle: Int, size: CGSize, mediaBox: CGRect) {
        let mb = page.getBoxRect(.mediaBox)
        let rot = Int(page.rotationAngle) % 360
        switch rot {
        case 90, -270:  return (90, CGSize(width: mb.height, height: mb.width), mb)
        case 180, -180: return (180, mb.size, mb)
        case 270, -90:  return (270, CGSize(width: mb.height, height: mb.width), mb)
        default:        return (0, mb.size, mb)
        }
    }

    /// 把当前上下文从「原始用户空间」变换到「显示空间」（即 /Rotate 已生效的坐标系）。
    /// 调用方负责 saveGState/restoreGState；变换后即可直接按显示坐标绘制（章、水印、位图）。
    public static func applyDisplayTransform(angle: Int, mediaBox mb: CGRect, in ctx: CGContext) {
        switch angle {
        case 90:
            ctx.concatenate(CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: mb.width))
        case 180:
            ctx.concatenate(CGAffineTransform(a: -1, b: 0, c: 0, d: -1, tx: mb.width, ty: mb.height))
        case 270:
            ctx.concatenate(CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: mb.height, ty: 0))
        default:
            break
        }
    }

    /// 分组键：两位小数，避免 Int 截断把尺寸相差 <1pt 的页并入同组（套错 mediaBox）
    public static func sizeKey(_ s: CGSize) -> String {
        String(format: "%.2fx%.2f", s.width, s.height)
    }
}
