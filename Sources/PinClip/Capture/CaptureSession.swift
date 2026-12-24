import AppKit
import Observation
import SwiftUI

// MARK: - 截图状态机（设计方案 §3.3：idle → 遮罩选区 → 编辑态 → 复制/保存/贴图/取消）

enum CaptureTool: String, CaseIterable {
    case none = "无"
    case rect = "矩形"
    case ellipse = "椭圆"
    case line = "直线"
    case arrow = "箭头"
    case pen = "画笔"
    case text = "文字"
    case mosaic = "马赛克"
    case number = "序号"

    var symbol: String {
        switch self {
        case .none: return "arrow.up.left.and.arrow.down.right"
        case .rect: return "rectangle"
        case .ellipse: return "oval"
        case .line: return "line.diagonal"
        case .arrow: return "arrow.up.right"
        case .pen: return "scribble"
        case .text: return "textformat"
        case .mosaic: return "square.grid.3x3"
        case .number: return "number.circle"
        }
    }

    /// 工具条展示顺序（微信式：几何类 → 笔类 → 特效类）
    static var toolbarOrder: [CaptureTool] {
        [.rect, .ellipse, .line, .arrow, .pen, .text, .mosaic, .number]
    }
}

/// 一笔标注（坐标：选区局部，单位 point，原点=选区左上）
struct Stroke: Identifiable {
    enum Kind: CaseIterable {
        case rect, ellipse, line, arrow, pen, text, mosaic, number
    }

    let id = UUID()
    var kind: Kind
    var color: Color = .red
    var width: CGFloat = 3
    var start: CGPoint = .zero
    var end: CGPoint = .zero
    var points: [CGPoint] = []      // pen 路径
    var text: String = ""
    var number: Int = 0
}

/// 单显示器截图状态（每个遮罩窗口一份）
@MainActor
@Observable
final class DisplayCaptureState {
    // 会话数据
    let displayID: CGDirectDisplayID
    let frame: CGRect                    // AppKit 全局坐标，左下原点
    let topLeft: CGPoint                 // CGWindow 全局坐标，左上原点
    let bgImage: CGImage
    let snapWindows: [SnapWindow]
    var bgPointSize: CGSize { frame.size }
    // 缩放分辨率下冻结帧的实际像素数可能与 backingScaleFactor 不符。
    var scale: CGFloat { CGFloat(bgImage.width) / frame.width }
    private var scaleY: CGFloat { CGFloat(bgImage.height) / frame.height }

    @ObservationIgnored private lazy var mosaic = ImageKit.pixelated(bgImage)
    var pixelatedImage: CGImage? {
        tool == .mosaic || strokes.contains(where: { $0.kind == .mosaic }) ? mosaic : nil
    }

    // 状态机
    var phase: Phase = .picking
    enum Phase { case picking, editing }

    /// 放大镜：光标位置（遮罩根视图坐标）与该点颜色 hex（picking 态实时更新）
    var cursorPoint: CGPoint?
    var cursorColorHex: String?

    /// 编辑态拖拽模式（微信式：拖角调整大小 / 拖内部移动 / 拖外部重新框选）
    var editDrag: EditDrag?
    enum EditDrag {
        case move(originalOrigin: CGPoint, anchor: CGPoint)
        case resize(fixedCorner: CGPoint)
    }

    // 选区（视图空间 = 屏幕局部，左上原点 point）
    var selection: CGRect?
    var dragStart: CGPoint?
    var hoverSnap: SnapWindow?

    // 编辑态
    var tool: CaptureTool = .none
    var strokeColor: Color = Color(red: 239 / 255, green: 68 / 255, blue: 68 / 255) // #ef4444
    var strokeWidth: CGFloat = 3
    var strokes: [Stroke] = []
    var activeStroke: Stroke?
    var numberCounter = 1
    var textDraft: TextDraft?
    struct TextDraft {
        let point: CGPoint
        var content: String = ""
    }
    var exportFlash: Bool = false
    /// 导出时是否包背景+阴影装饰（CleanShot 式，工具条可切换）
    var decorated: Bool = false
    /// 选区尺寸角标（左上角 W×H，跟随设置，默认关）
    var showBadge: Bool = false

    init(displayID: CGDirectDisplayID, frame: CGRect, primaryMaxY: CGFloat,
         bgImage: CGImage, snapWindows: [SnapWindow]) {
        self.displayID = displayID
        self.frame = frame
        self.topLeft = CGPoint(x: frame.minX, y: primaryMaxY - frame.maxY)
        self.bgImage = bgImage
        self.snapWindows = snapWindows
    }

    func localPoint(fromMouse mouse: CGPoint) -> CGPoint {
        CGPoint(x: mouse.x - frame.minX, y: frame.maxY - mouse.y)
    }

    func pixelPoint(_ point: CGPoint) -> CGPoint {
        CGPoint(x: point.x * scale, y: point.y * scaleY)
    }

    private func pixelRect(_ rect: CGRect) -> CGRect {
        let start = pixelPoint(rect.origin)
        let end = pixelPoint(CGPoint(x: rect.maxX, y: rect.maxY))
        return CGRect(x: start.x.rounded(), y: start.y.rounded(),
                      width: end.x.rounded() - start.x.rounded(),
                      height: end.y.rounded() - start.y.rounded())
    }

    private var boundsRect: CGRect {
        CGRect(origin: .zero, size: bgPointSize)
    }

    private func clampedPoint(_ point: CGPoint) -> CGPoint {
        CGPoint(x: min(max(point.x, 0), bgPointSize.width),
                y: min(max(point.y, 0), bgPointSize.height))
    }

    /// 切换交互屏幕 / 重新框选前清空本屏的上一轮状态
    func resetInteraction() {
        phase = .picking
        selection = nil
        dragStart = nil
        editDrag = nil
        hoverSnap = nil
        cursorPoint = nil
        strokes = []
        activeStroke = nil
        numberCounter = 1
        textDraft = nil
        tool = .none
    }

    // MARK: 选区

    func beginDrag(at point: CGPoint) {
        guard phase == .picking else { return }
        let p = clampedPoint(point)
        dragStart = p
        selection = CGRect(origin: p, size: .zero)
    }

    func updateDrag(to point: CGPoint, square: Bool = false) {
        guard let start = dragStart else { return }
        let p = clampedPoint(point)
        var rect = CGRect(
            x: min(start.x, p.x), y: min(start.y, p.y),
            width: abs(p.x - start.x), height: abs(p.y - start.y)
        )
        // 按住 ⇧：锁定正方形（沿拖拽方向展开）
        if square {
            let side = min(max(rect.width, rect.height),
                           p.x >= start.x ? frame.width - start.x : start.x,
                           p.y >= start.y ? frame.height - start.y : start.y)
            let w = p.x >= start.x ? side : -side
            let h = p.y >= start.y ? side : -side
            rect = CGRect(x: min(start.x, start.x + w), y: min(start.y, start.y + h),
                          width: side, height: side)
        }
        selection = rect
        // 实际拖动超过 4px 才清除吸附高亮（微动点击仍可采纳窗口 → 点击截全图）
        if let sel = selection, sel.width > 4, sel.height > 4 { hoverSnap = nil }
    }

    func endDrag(at point: CGPoint, square: Bool = false) {
        guard dragStart != nil else { return }
        // 先应用最终鼠标位置再清 dragStart（updateDrag 依赖 dragStart 计算起点）
        updateDrag(to: point, square: square)
        dragStart = nil

        // 微动点击：命中吸附窗口 → 采纳窗口框为选区（出现工具条，可继续标注）；无吸附则取消选区
        if let sel = selection, sel.width < 8, sel.height < 8 {
            if let snap = hoverSnap {
                let local = clippedLocalRect(snap.rect)
                if !local.isNull, local.width >= 12, local.height >= 12 {
                    selection = local
                    phase = .editing
                    tool = .none
                    return
                }
            }
            selection = nil
            return
        }
        // 保留狭长选区，但不让无法导出的零宽或零高选区进入编辑态。
        guard let sel = selection, sel.width >= 2, sel.height >= 2,
              sel.width >= 12 || sel.height >= 12 else {
            selection = nil
            return
        }
        phase = .editing
        tool = .none
    }

    /// 全局左上坐标 → 本屏视图局部
    func clippedLocalRect(_ rect: CGRect) -> CGRect {
        rect.offsetBy(dx: -topLeft.x, dy: -topLeft.y).intersection(boundsRect)
    }

    func snapWindow(at point: CGPoint) -> SnapWindow? {
        guard boundsRect.contains(point) else { return nil }
        let global = CGPoint(x: topLeft.x + point.x, y: topLeft.y + point.y)
        return snapWindows.first { $0.rect.contains(global) }
    }

    // MARK: 编辑态选区调整（微信式）

    /// 判定拖拽落点属于哪种编辑操作；返回 false = 落点在选区外 → 重新框选
    @discardableResult
    func beginEditDrag(at point: CGPoint) -> Bool {
        guard let sel = selection else { return false }
        let corner = Self.nearestCorner(of: sel, to: point)
        if hypot(point.x - corner.x, point.y - corner.y) <= 10 {
            editDrag = .resize(fixedCorner: Self.oppositeCorner(of: sel, nearest: corner))
            return true
        }
        if sel.insetBy(dx: 6, dy: 6).contains(point) {
            editDrag = .move(originalOrigin: sel.origin, anchor: point)
            return true
        }
        return false
    }

    func updateEditDrag(to point: CGPoint) {
        switch editDrag {
        case .move(let origin, let anchor):
            guard let sel = selection else { return }
            selection?.origin = CGPoint(
                x: min(max(0, origin.x + point.x - anchor.x), frame.width - sel.width),
                y: min(max(0, origin.y + point.y - anchor.y), frame.height - sel.height)
            )
        case .resize(let fixed):
            let point = clampedPoint(point)
            selection = CGRect(
                x: min(fixed.x, point.x), y: min(fixed.y, point.y),
                width: abs(point.x - fixed.x), height: abs(point.y - fixed.y)
            )
        case nil:
            break
        }
    }

    func endEditDrag() {
        if case .resize = editDrag, let sel = selection, sel.width < 12 || sel.height < 12 {
            let w = min(max(sel.width, 12), frame.width)
            let h = min(max(sel.height, 12), frame.height)
            selection = CGRect(x: min(sel.minX, frame.width - w), y: min(sel.minY, frame.height - h),
                               width: w, height: h)
        }
        editDrag = nil
    }

    func startReselect(at point: CGPoint) {
        resetInteraction()
        beginDrag(at: point)
    }

    static func nearestCorner(of rect: CGRect, to point: CGPoint) -> CGPoint {
        let corners = [
            CGPoint(x: rect.minX, y: rect.minY), CGPoint(x: rect.maxX, y: rect.minY),
            CGPoint(x: rect.minX, y: rect.maxY), CGPoint(x: rect.maxX, y: rect.maxY),
        ]
        return corners.min {
            hypot(point.x - $0.x, point.y - $0.y) < hypot(point.x - $1.x, point.y - $1.y)
        } ?? .zero
    }

    static func oppositeCorner(of rect: CGRect, nearest: CGPoint) -> CGPoint {
        CGPoint(x: rect.minX + rect.maxX - nearest.x, y: rect.minY + rect.maxY - nearest.y)
    }

    // MARK: 标注

    func commitStroke(_ stroke: Stroke) {
        strokes.append(stroke)
    }

    func undo() {
        guard let last = strokes.popLast() else { return }
        if last.kind == .number {
            numberCounter = max(1, numberCounter - 1)
        }
    }

    /// 提交文字草稿（草稿 point 是遮罩根视图坐标，内部转为选区局部）
    func commitTextDraft() {
        defer { textDraft = nil }
        guard let draft = textDraft, !draft.content.isEmpty, let sel = selection else { return }
        var stroke = Stroke(kind: .text, color: strokeColor)
        stroke.start = CGPoint(x: draft.point.x - sel.minX, y: draft.point.y - sel.minY)
        stroke.text = draft.content
        strokes.append(stroke)
    }

    /// 选区内的物理像素尺寸提示（如 628×412）
    var sizeHint: String? {
        guard let sel = selection else { return nil }
        let pixels = pixelRect(sel)
        return "\(Int(pixels.width))×\(Int(pixels.height))"
    }

    // MARK: 工具条几何（定位与按下命中判定共用同一估算，避免两处漂移）

    static let toolbarEstimatedSize = CGSize(width: 560, height: 44)

    /// 工具条 frame（遮罩根视图坐标）：下方 → 上方 → 选区内底部 三级回退 + 水平钳制
    func toolbarFrame(for sel: CGRect) -> CGRect {
        let size = bgPointSize
        let est = Self.toolbarEstimatedSize
        let margin: CGFloat = 10
        let gap: CGFloat = 14

        var centerX = sel.midX
        if size.width >= est.width + margin * 2 {
            centerX = min(max(sel.midX, est.width / 2 + margin), size.width - est.width / 2 - margin)
        } else {
            centerX = size.width / 2
        }

        let fitsBelow = sel.maxY + gap + est.height <= size.height - margin
        let fitsAbove = sel.minY - gap - est.height >= margin
        var centerY: CGFloat
        if fitsBelow {
            centerY = sel.maxY + gap + est.height / 2
        } else if fitsAbove {
            centerY = sel.minY - gap - est.height / 2
        } else {
            // 两侧都放不下：悬浮在选区内底部（微信行为）
            centerY = sel.maxY - est.height / 2 - 12
        }
        centerY = min(max(centerY, est.height / 2 + margin), size.height - est.height / 2 - margin)
        return CGRect(x: centerX - est.width / 2, y: centerY - est.height / 2,
                      width: est.width, height: est.height)
    }

    // MARK: 导出（ImageRenderer 与实时视图共用同一渲染路径）

    /// 失败返回 nil（调用方静默跳过曾导致"点击复制没截上"，故此处必须记录）
    func exportImage(action: CaptureAction) -> CGImage? {
        guard let sel = selection else {
            NSLog("PinClip.capture: export 失败 selection=nil")
            return nil
        }
        guard sel.width >= 2, sel.height >= 2 else {
            NSLog("PinClip.capture: export 失败 选区过小 \(sel.size)")
            return nil
        }
        let pixels = pixelRect(sel)
        if strokes.isEmpty {
            return bgImage.cropping(to: pixels)
        }
        let content = CaptureContentView(
            bg: bgImage,
            pixelated: pixelatedImage,
            scale: scale,
            bgPointSize: bgPointSize,
            selection: CGRect(origin: .zero, size: sel.size),   // 导出时选区平移到原点
            selectionOrigin: sel.origin,
            strokes: strokes,
            activeStroke: nil
        )
        .scaleEffect(x: pixels.width / sel.width, y: pixels.height / sel.height, anchor: .topLeading)
        .frame(width: pixels.width, height: pixels.height, alignment: .topLeading)
        let renderer = ImageRenderer(content: content)
        let cg = renderer.cgImage
        if let cg {
            NSLog("PinClip.capture: export OK \(cg.width)×\(cg.height)")
        } else {
            NSLog("PinClip.capture: export renderer.cgImage=nil（内存或尺寸异常）")
        }
        return cg
    }

    /// 导出选区的全局左上坐标（point，供元数据/保存命名用）
    var selectionGlobalRect: CGRect? {
        guard let sel = selection else { return nil }
        return CGRect(x: sel.minX + topLeft.x, y: sel.minY + topLeft.y, width: sel.width, height: sel.height)
    }
}

/// 屏幕坐标换算：全局屏幕空间（左上原点，point）↔ NSScreen frame（左下原点）
enum ScreenGeometry {
    /// 某屏的全局左上原点（左上坐标系）
    static func screenTopLeft(of screen: NSScreen) -> CGPoint {
        // screens[0] 是主屏（frame 原点 (0,0)），其 maxY 即全局坐标系总高度
        let primaryHeight = NSScreen.screens.first?.frame.maxY ?? screen.frame.maxY
        return CGPoint(x: screen.frame.minX, y: primaryHeight - screen.frame.maxY)
    }
}

// MARK: - 遮罩+选区+标注的统一渲染（实时视图与 ImageRenderer 导出共用）

struct CaptureContentView: View {
    let bg: CGImage
    let pixelated: CGImage?
    let scale: CGFloat
    let bgPointSize: CGSize
    let selection: CGRect          // 内容局部坐标（导出时 origin=.zero；实时时为屏局部坐标）
    let selectionOrigin: CGPoint   // bg 对齐偏移（实时时=selection.origin；导出时同 origin）
    let strokes: [Stroke]
    let activeStroke: Stroke?

    var body: some View {
        Color.clear
            .frame(width: selection.width, height: selection.height)
            .overlay(alignment: .topLeading) {
                Image(decorative: bg, scale: scale)
                    .resizable()
                    .frame(width: bgPointSize.width, height: bgPointSize.height)
                    .offset(x: -selectionOrigin.x, y: -selectionOrigin.y)
            }
            .overlay(alignment: .topLeading) {
                StrokeCanvas(strokes: strokes + [activeStroke].compactMap { $0 },
                             pixelated: pixelated, scale: scale,
                             bgOrigin: CGPoint(x: -selectionOrigin.x, y: -selectionOrigin.y),
                             bgSize: bgPointSize)
                    .frame(width: selection.width, height: selection.height)
            }
            .clipped()
    }
}

/// 标注画布：所有笔画的绘制逻辑唯一来源
struct StrokeCanvas: View {
    let strokes: [Stroke]
    let pixelated: CGImage?
    let scale: CGFloat
    let bgOrigin: CGPoint      // bg 图相对画布原点的偏移（负值）
    let bgSize: CGSize

    var body: some View {
        Canvas { ctx, size in
            for stroke in strokes {
                draw(stroke, in: &ctx, size: size)
            }
        }
    }

    private func draw(_ stroke: Stroke, in ctx: inout GraphicsContext, size: CGSize) {
        switch stroke.kind {
        case .rect:
            let rect = strokeRect(stroke)
            ctx.stroke(Path(rect), with: .color(stroke.color), lineWidth: stroke.width)
        case .ellipse:
            let rect = strokeRect(stroke)
            ctx.stroke(Path(ellipseIn: rect), with: .color(stroke.color), lineWidth: stroke.width)
        case .line:
            var path = Path()
            path.move(to: stroke.start)
            path.addLine(to: stroke.end)
            ctx.stroke(path, with: .color(stroke.color), style: StrokeStyle(lineWidth: stroke.width, lineCap: .round))
        case .arrow:
            drawArrow(stroke, in: &ctx)
        case .pen:
            guard stroke.points.count > 1 else { return }
            var path = Path()
            path.move(to: stroke.points[0])
            for p in stroke.points.dropFirst() { path.addLine(to: p) }
            ctx.stroke(path, with: .color(stroke.color), style: StrokeStyle(lineWidth: stroke.width, lineCap: .round, lineJoin: .round))
        case .mosaic:
            drawMosaic(stroke, in: &ctx)
        case .text:
            let resolved = ctx.resolve(
                Text(stroke.text)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundColor(stroke.color)
            )
            ctx.draw(resolved, at: stroke.start, anchor: .topLeading)
        case .number:
            let r: CGFloat = 11
            let center = stroke.start
            let rect = CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2)
            ctx.fill(Path(ellipseIn: rect), with: .color(stroke.color))
            let resolved = ctx.resolve(
                Text("\(stroke.number)")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundColor(.white)
            )
            ctx.draw(resolved, at: center, anchor: .center)
        }
    }

    private func strokeRect(_ stroke: Stroke) -> CGRect {
        CGRect(x: min(stroke.start.x, stroke.end.x), y: min(stroke.start.y, stroke.end.y),
               width: abs(stroke.end.x - stroke.start.x), height: abs(stroke.end.y - stroke.start.y))
    }

    private func drawArrow(_ stroke: Stroke, in ctx: inout GraphicsContext) {
        var path = Path()
        path.move(to: stroke.start)
        path.addLine(to: stroke.end)
        ctx.stroke(path, with: .color(stroke.color), style: StrokeStyle(lineWidth: stroke.width, lineCap: .round, lineJoin: .round))

        // 箭头头部
        let angle = atan2(stroke.end.y - stroke.start.y, stroke.end.x - stroke.start.x)
        let head: CGFloat = max(stroke.width * 4, 12)
        let a = CGPoint(x: stroke.end.x - head * cos(angle - .pi / 7), y: stroke.end.y - head * sin(angle - .pi / 7))
        let b = CGPoint(x: stroke.end.x - head * cos(angle + .pi / 7), y: stroke.end.y - head * sin(angle + .pi / 7))
        var headPath = Path()
        headPath.move(to: a)
        headPath.addLine(to: stroke.end)
        headPath.addLine(to: b)
        ctx.stroke(headPath, with: .color(stroke.color), style: StrokeStyle(lineWidth: stroke.width, lineCap: .round, lineJoin: .round))
    }

    private func drawMosaic(_ stroke: Stroke, in ctx: inout GraphicsContext) {
        guard let pixelated else { return }
        let rect = strokeRect(stroke)
        ctx.drawLayer { layer in
            layer.clip(to: Path(rect))
            // 马赛克底图与 bg 同一坐标系（含 bgOrigin 偏移）
            layer.draw(
                Image(decorative: pixelated, scale: scale),
                in: CGRect(origin: bgOrigin, size: bgSize)
            )
        }
    }
}
