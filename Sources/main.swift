// 拉直 Straighten — 任意角度旋轉／拉直、裁切、掃描增強（圖片與 PDF）
import SwiftUI
import AppKit
import Combine
import CoreImage
import ImageIO
import PDFKit
import UniformTypeIdentifiers
import Vision

// MARK: - 幾何

enum Geo {
    /// 旋轉 deg 度後，與原圖同比例、置中的最大內接矩形縮放比
    static func cropScale(_ w: Double, _ h: Double, _ deg: Double) -> Double {
        let t = deg * .pi / 180, c = abs(cos(t)), s = abs(sin(t))
        return min(w / (w * c + h * s), h / (w * s + h * c))
    }

    /// 旋轉後的外接框大小
    static func bounds(_ w: Double, _ h: Double, _ deg: Double) -> CGSize {
        let t = deg * .pi / 180, c = abs(cos(t)), s = abs(sin(t))
        return CGSize(width: w * c + h * s, height: w * s + h * c)
    }

    /// 角度正規化到 (-180, 180]，取到 0.01°
    static func norm(_ a: Double) -> Double {
        var x = a.truncatingRemainder(dividingBy: 360)
        if x > 180 { x -= 360 }
        if x <= -180 { x += 360 }
        let r = (x * 100).rounded() / 100
        return r == 0 ? 0 : r
    }

    static func centered(_ s: CGSize) -> CGRect {
        CGRect(x: -s.width / 2, y: -s.height / 2, width: s.width, height: s.height)
    }

    static func lerp(_ a: CGRect, _ b: CGRect, _ t: Double) -> CGRect {
        func l(_ x: Double, _ y: Double) -> Double { x + (y - x) * t }
        let x0 = l(a.minX, b.minX), y0 = l(a.minY, b.minY), x1 = l(a.maxX, b.maxX), y1 = l(a.maxY, b.maxY)
        return CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
    }

    /// 從合法的 a 往 b 走，找出仍合法的最遠位置
    static func constrain(from a: CGRect, to b: CGRect, _ valid: (CGRect) -> Bool) -> CGRect {
        if valid(b) { return b }
        var lo = 0.0, hi = 1.0
        for _ in 0..<24 {
            let m = (lo + hi) / 2
            if valid(lerp(a, b, m)) { lo = m } else { hi = m }
        }
        return lerp(a, b, lo)
    }
}

// MARK: - 掃描增強

enum Enhance: String, CaseIterable, Identifiable {
    case none = "原始"
    case auto = "自動增強"
    case document = "文件（彩色）"
    case gray = "文件（灰階）"
    case bw = "黑白"
    var id: Self { self }
}

enum Enhancer {
    static let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
    static let context = CIContext(options: [.workingColorSpace: srgb, .outputColorSpace: srgb])

    /// 在縮小圖上估計紙張底色：最大值濾鏡把深色內容「擦掉」，再模糊
    private static func background(_ ci: CIImage, side: Double, radius: Double, sigma: Double) -> CIImage {
        let ext = ci.extent
        let s = min(1, side / max(ext.width, ext.height))
        return ci.clampedToExtent()
            .transformed(by: CGAffineTransform(scaleX: s, y: s))
            .applyingFilter("CIMorphologyMaximum", parameters: ["inputRadius": radius])
            .applyingGaussianBlur(sigma: sigma)
            .transformed(by: CGAffineTransform(scaleX: 1 / s, y: 1 / s))
            .cropped(to: ext)
    }

    /// 攤平陰影與底色：原圖 ÷ 紙張底色
    /// 小範圍估計貼近陰影變化；大範圍估計避免印章、Logo 等大色塊被當成底色挖空，兩者取亮者
    static func flatten(_ ci: CIImage) -> CIImage {
        let ext = ci.extent
        let fine = background(ci, side: 800, radius: 7, sigma: 8)
        let coarse = background(ci, side: 200, radius: 26, sigma: 10)
        let bg = fine.applyingFilter("CIMaximumCompositing", parameters: [kCIInputBackgroundImageKey: coarse])
        // CIDivideBlendMode 的結果是「背景 ÷ 輸入」，所以把原圖放在背景，得到 原圖 ÷ 紙張底色
        return bg.applyingFilter("CIDivideBlendMode", parameters: [kCIInputBackgroundImageKey: ci]).cropped(to: ext)
    }

    static func documentCurve(_ ci: CIImage) -> CIImage {
        ci.applyingFilter("CIToneCurve", parameters: [
            "inputPoint0": CIVector(x: 0, y: 0),
            "inputPoint1": CIVector(x: 0.2, y: 0.07),
            "inputPoint2": CIVector(x: 0.5, y: 0.36),
            "inputPoint3": CIVector(x: 0.8, y: 0.86),
            "inputPoint4": CIVector(x: 0.92, y: 1),
        ])
    }

    static func apply(_ img: CGImage, _ e: Enhance) -> CGImage {
        if e == .none { return img }
        var ci = CIImage(cgImage: img)
        let ext = ci.extent
        switch e {
        case .none:
            break
        case .auto:
            for f in ci.autoAdjustmentFilters(options: [.redEye: false]) {
                f.setValue(ci, forKey: kCIInputImageKey)
                ci = f.outputImage ?? ci
            }
        case .document:
            ci = documentCurve(flatten(ci))
                .applyingFilter("CIColorControls", parameters: ["inputSaturation": 1.15])
                .applyingFilter("CISharpenLuminance", parameters: ["inputSharpness": 0.4])
        case .gray:
            ci = documentCurve(flatten(ci).applyingFilter("CIColorControls", parameters: ["inputSaturation": 0]))
                .applyingFilter("CISharpenLuminance", parameters: ["inputSharpness": 0.4])
        case .bw:
            ci = flatten(ci)
                .applyingFilter("CIColorControls", parameters: ["inputSaturation": 0])
                .applyingFilter("CIColorThreshold", parameters: ["inputThreshold": 0.78])
        }
        return context.createCGImage(ci.cropped(to: ext), from: ext, format: .RGBA8, colorSpace: srgb) ?? img
    }
}

// MARK: - 四角（透視）校正

enum Perspective {
    /// 四個角，正規化座標（0–1，y 向上），順序：左上、右上、右下、左下
    static let full = [CGPoint(x: 0, y: 1), CGPoint(x: 1, y: 1), CGPoint(x: 1, y: 0), CGPoint(x: 0, y: 0)]

    static func isFull(_ q: [CGPoint]) -> Bool {
        zip(q, full).allSatisfy { abs($0.x - $1.x) < 0.0005 && abs($0.y - $1.y) < 0.0005 }
    }

    /// 校正後的尺寸：對邊長度平均
    static func size(_ q: [CGPoint], _ s: CGSize) -> CGSize {
        let p = q.map { CGPoint(x: $0.x * s.width, y: $0.y * s.height) }
        func d(_ a: CGPoint, _ b: CGPoint) -> Double { hypot(a.x - b.x, a.y - b.y) }
        return CGSize(width: max(1, (d(p[0], p[1]) + d(p[3], p[2])) / 2),
                      height: max(1, (d(p[0], p[3]) + d(p[1], p[2])) / 2))
    }

    static func key(_ q: [CGPoint]?) -> String {
        guard let q else { return "-" }
        return q.map { String(format: "%.4f,%.4f", $0.x, $0.y) }.joined(separator: ";")
    }

    static func apply(_ img: CGImage, _ q: [CGPoint]) -> CGImage {
        let w = Double(img.width), h = Double(img.height)
        let v = q.map { CIVector(x: $0.x * w, y: $0.y * h) }
        let out = CIImage(cgImage: img).applyingFilter("CIPerspectiveCorrection", parameters: [
            "inputTopLeft": v[0], "inputTopRight": v[1], "inputBottomRight": v[2], "inputBottomLeft": v[3],
        ])
        let ext = out.extent
        let t = size(q, CGSize(width: w, height: h))
        let tw = max(1, t.width.rounded()), th = max(1, t.height.rounded())
        let scaled = out
            .transformed(by: CGAffineTransform(translationX: -ext.minX, y: -ext.minY))
            .transformed(by: CGAffineTransform(scaleX: tw / ext.width, y: th / ext.height))
        let rect = CGRect(x: 0, y: 0, width: tw, height: th)
        return Enhancer.context.createCGImage(scaled.cropped(to: rect), from: rect, format: .RGBA8,
                                              colorSpace: Enhancer.srgb) ?? img
    }

    /// 縮小圖的亮度與彩度（左下為原點，y 向上），用來量紙緣
    struct Features {
        let w: Int, h: Int
        var L: [Float], C: [Float]

        init?(_ img: CGImage, maxSide: Double = 600) {
            let k = min(1, maxSide / Double(max(img.width, img.height)))
            let w = max(2, Int(Double(img.width) * k)), h = max(2, Int(Double(img.height) * k))
            self.w = w; self.h = h
            L = [Float](repeating: 0, count: w * h); C = L
            var buf = [UInt8](repeating: 0, count: w * h * 4)
            let ok = buf.withUnsafeMutableBytes { raw -> Bool in
                guard let ctx = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8,
                                          bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                          bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
                ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
                return true
            }
            guard ok else { return nil }
            for row in 0..<h {
                for col in 0..<w {
                    let i = (row * w + col) * 4
                    let r = Float(buf[i]) / 255, g = Float(buf[i + 1]) / 255, b = Float(buf[i + 2]) / 255
                    let j = (h - 1 - row) * w + col          // 換成 y 向上
                    L[j] = 0.299 * r + 0.587 * g + 0.114 * b
                    C[j] = max(r, g, b) - min(r, g, b)
                }
            }
        }

        func at(_ p: CGPoint) -> (Float, Float)? {
            let x = Int(p.x), y = Int(p.y)
            guard x >= 0, y >= 0, x < w, y < h else { return nil }
            return (L[y * w + x], C[y * w + x])
        }
    }

    /// 一條邊兩側的「紙緣」強度：邊內帶比邊外帶亮、彩度低的程度。
    /// 真的紙緣整條都是同方向的落差；表格線、文字區塊兩側都是同一張紙，會互相抵消
    static func stepScore(_ f: Features, _ a: CGPoint, _ b: CGPoint, inward: CGPoint) -> Double {
        var v: [Double] = []
        for t in stride(from: 0.08, through: 0.92, by: 0.03) {
            let p = CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t)
            var sum = 0.0, n = 0.0
            for off in [2.0, 4.0, 6.0] {
                guard let i = f.at(CGPoint(x: p.x + inward.x * off, y: p.y + inward.y * off)),
                      let o = f.at(CGPoint(x: p.x - inward.x * off, y: p.y - inward.y * off)) else { continue }
                // 紙張比背景亮、比背景不鮮豔；反方向（例如文字比紙暗）不算紙緣
                sum += Double(max(0, i.0 - o.0) + max(0, o.1 - i.1) * 1.5); n += 1
            }
            if n > 0 { v.append(sum / n) }
        }
        guard v.count >= 10 else { return 0 }
        // 取第 25 百分位：真的紙緣整條都有落差；文字行、表格線只有斷斷續續的落差
        return v.sorted()[v.count / 4]
    }

    /// 量四條邊的紙緣強度（每條邊在法線方向小範圍搜尋落差最明顯的位置）。
    /// 四角本身沿用 Vision：紙疊在一起或旁邊有表格框線時，自動吸附反而會吸錯
    static func refine(_ img: CGImage, _ q: [CGPoint]) -> (quad: [CGPoint], scores: [Double]) {
        guard q.count == 4, let f = Features(img) else { return (q, [0, 0, 0, 0]) }
        let W = Double(f.w), H = Double(f.h)
        let P = q.map { CGPoint(x: $0.x * W, y: $0.y * H) }
        let cx = P.reduce(0) { $0 + $1.x } / 4, cy = P.reduce(0) { $0 + $1.y } / 4
        let R = 0.015 * max(W, H)   // 容許 Vision 四角有幾個像素的誤差
        var lines: [(CGPoint, CGPoint)] = []
        var scores: [Double] = []
        for i in 0..<4 {
            let a = P[i], b = P[(i + 1) % 4]
            let len = hypot(b.x - a.x, b.y - a.y)
            guard len > 4 else { lines.append((a, b)); scores.append(0); continue }
            var n = CGPoint(x: -(b.y - a.y) / len, y: (b.x - a.x) / len)
            let mid = CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2)
            if (cx - mid.x) * n.x + (cy - mid.y) * n.y < 0 { n = CGPoint(x: -n.x, y: -n.y) }
            func moved(_ da: Double, _ db: Double) -> (CGPoint, CGPoint) {
                (CGPoint(x: a.x + n.x * da, y: a.y + n.y * da), CGPoint(x: b.x + n.x * db, y: b.y + n.y * db))
            }
            var best = (0.0, 0.0), bestScore = stepScore(f, a, b, inward: n)
            func search(_ c: (Double, Double), _ r: Double, _ step: Double) {
                var da = c.0 - r
                while da <= c.0 + r + 1e-9 {
                    var db = c.1 - r
                    while db <= c.1 + r + 1e-9 {
                        let (a2, b2) = moved(da, db)
                        let sc = stepScore(f, a2, b2, inward: n)
                        if sc > bestScore { bestScore = sc; best = (da, db) }
                        db += step
                    }
                    da += step
                }
            }
            search((0, 0), R, 2)
            search(best, 2, 1)
            lines.append(moved(best.0, best.1))
            scores.append(bestScore)
        }
        func intersect(_ l1: (CGPoint, CGPoint), _ l2: (CGPoint, CGPoint)) -> CGPoint? {
            let (p, p2) = l1, (r, r2) = l2
            let d1 = CGPoint(x: p2.x - p.x, y: p2.y - p.y), d2 = CGPoint(x: r2.x - r.x, y: r2.y - r.y)
            let den = d1.x * d2.y - d1.y * d2.x
            guard abs(den) > 1e-6 else { return nil }
            let t = ((r.x - p.x) * d2.y - (r.y - p.y) * d2.x) / den
            return CGPoint(x: p.x + d1.x * t, y: p.y + d1.y * t)
        }
        var out = q
        for i in 0..<4 {
            // 角點 i 是邊 i-1（P[i-1]→P[i]）與邊 i（P[i]→P[i+1]）的交點
            if let c = intersect(lines[(i + 3) % 4], lines[i]) {
                let nq = CGPoint(x: c.x / W, y: c.y / H)
                if nq.x > -0.02, nq.x < 1.02, nq.y > -0.02, nq.y < 1.02 {
                    out[i] = CGPoint(x: min(max(nq.x, 0), 1), y: min(max(nq.y, 0), 1))
                }
            }
        }
        return (out, scores)
    }

    /// 用 Vision 自動找文件四角
    /// strict：四角超出畫面就不採用（文件沒有完整入鏡，偵測結果不可靠）
    static func detect(_ img: CGImage, strict: Bool = false) -> [CGPoint]? {
        // Vision 的結果會隨輸入尺寸跳動（同一張照片，有的尺寸會把某個角抓到紙外）。
        // 原圖與兩種縮放各偵測一次，挑四條邊紙緣強度總和最高的
        var candidates: [[CGPoint]] = []
        for side in [0.0, 800, 2400] {
            let src = side == 0 ? img : resized(img, maxSide: side) ?? img
            if let q = detectOnce(src, strict: strict),
               !candidates.contains(where: { c in zip(c, q).allSatisfy { hypot($0.x - $1.x, $0.y - $1.y) < 0.005 } }) {
                candidates.append(q)
            }
        }
        guard candidates.count > 1 else { return candidates.first }
        return candidates.max { refine(img, $0).scores.reduce(0, +) < refine(img, $1).scores.reduce(0, +) }
    }

    private static func resized(_ img: CGImage, maxSide: Double) -> CGImage? {
        let k = maxSide / Double(max(img.width, img.height))
        let w = max(1, Int(Double(img.width) * k)), h = max(1, Int(Double(img.height) * k))
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage()
    }

    private static func detectOnce(_ img: CGImage, strict: Bool) -> [CGPoint]? {
        let doc = VNDetectDocumentSegmentationRequest()
        let rect = VNDetectRectanglesRequest()
        rect.maximumObservations = 1
        rect.minimumSize = 0.2
        rect.minimumAspectRatio = 0.1
        rect.quadratureTolerance = 40
        let handler = VNImageRequestHandler(cgImage: img)
        try? handler.perform([doc, rect])
        let o: VNRectangleObservation? = (doc.results?.first).flatMap { $0.confidence > 0.3 ? $0 : nil }
            ?? rect.results?.first
        guard let o else { return nil }
        let raw = [o.topLeft, o.topRight, o.bottomRight, o.bottomLeft]
        if strict && raw.contains(where: { $0.x < -0.01 || $0.x > 1.01 || $0.y < -0.01 || $0.y > 1.01 }) { return nil }
        let clamp = { (p: CGPoint) in CGPoint(x: min(max(p.x, 0), 1), y: min(max(p.y, 0), 1)) }
        return raw.map(clamp)
    }
}

// MARK: - 智慧模式

struct SmartResult {
    var quad: [CGPoint]?
    var angle: Double = 0
    var enhance: Enhance = .auto
    var isDocument = false

    var summary: String {
        var parts: [String] = []
        if quad != nil { parts.append("四角校正") }
        if angle != 0 { parts.append(String(format: "拉直 %+.2f°", angle)) }
        parts.append(enhance.rawValue)
        return parts.joined(separator: "、")
    }
}

enum Smart {
    static let edgeThreshold = 0.02

    /// 自動偵測文件邊緣 → 四角校正 → 依文字行算歪斜角度 → 選擇增強模式
    static func analyze(_ raw: CGImage) -> SmartResult {
        var r = SmartResult()
        var img = raw

        // 1. 文件邊緣：四邊形面積合理、且不是整張圖本身（已經是掃描檔）才校正
        if let q = Perspective.detect(raw, strict: true) {
            let area = polygonArea(q)
            let nearFull = zip(q, Perspective.full).allSatisfy { hypot($0.x - $1.x, $0.y - $1.y) < 0.03 }
            // 至少兩條邊有明顯的紙緣落差（亮度或彩度），避免把滿版掃描檔裡的文字區塊當成文件邊緣
            let strong = Perspective.refine(raw, q).scores.filter { $0 > Smart.edgeThreshold }.count
            if area > 0.15 && !nearFull && strong >= 2 {
                // 攤平後的內容也要像紙本，避免把建築外牆、螢幕之類的四邊形當成文件
                let flat = Perspective.apply(raw, q)
                if looksLikePaper(flat) {
                    r.quad = q
                    r.isDocument = true
                    img = flat
                }
            }
        }

        // 2. 歪斜角度：Vision 文字框估大概（它會把 1° 內的小角度回報成 0），
        //    再用投影輪廓法在附近精修；沒有文字的照片改用地平線
        let first = measure(img)
        let lines = first.lines, textArea = first.textArea
        let paper = r.isDocument || looksLikePaper(img)
        // 不像紙本的照片，Vision 常把窗戶、磁磚當成文字框：要有很多行才相信
        let textDoc = lines >= 12 && textArea > 0.04
        if let a = first.angle, paper || textDoc {
            r.angle = projectionAngle(img, around: a, range: 2)
        } else if paper {
            // 抓不到橫排文字的文件（直式、手寫、表格）：橫向與直向各用投影法量一次，取比較確定的
            let h = projection(img, around: 0, range: 6)
            let v = rotated90(img).map { projection($0, around: 0, range: 6) } ?? (angle: 0, gain: 1)
            let best = h.gain >= v.gain ? h : v
            if best.gain > 1.05 { r.angle = best.angle }
        } else if let hz = first.horizon, abs(hz) <= 5 {
            // 地平線偵測在仰拍、透視明顯的照片上不可靠，只接受小角度
            r.angle = hz
        }
        if abs(r.angle) < 0.15 || abs(r.angle) > 30 { r.angle = 0 }
        r.angle = Geo.norm(r.angle)

        // 3. 增強：有文件邊緣或文字夠多視為文件
        if paper || textDoc { r.isDocument = true }
        r.enhance = r.isDocument ? .document : .auto
        return r
    }

    /// 量一次：文字行角度（順時針修正量）、文字行數、文字面積、地平線角度
    private static func measure(_ img: CGImage) -> (angle: Double?, lines: Int, textArea: Double, horizon: Double?) {
        let w = Double(img.width), h = Double(img.height)
        let text = VNDetectTextRectanglesRequest()
        let horizon = VNDetectHorizonRequest()
        try? VNImageRequestHandler(cgImage: img).perform([text, horizon])
        let obs = (text.results ?? []).filter { $0.boundingBox.width * w > 60 }
        let samples: [(Double, Double)] = obs.flatMap { o -> [(Double, Double)] in
            [(o.bottomLeft, o.bottomRight), (o.topLeft, o.topRight)].map { a, b in
                let dx = (b.x - a.x) * w, dy = (b.y - a.y) * h
                return (atan2(dy, dx) * 180 / .pi, hypot(dx, dy))
            }
        }.filter { abs($0.0) < 30 }
        let area = obs.reduce(0.0) { $0 + $1.boundingBox.width * $1.boundingBox.height }
        let hz = horizon.results?.first.map { Double($0.angle) * 180 / .pi }
        return (samples.count >= 6 ? weightedMedian(samples) : nil, obs.count, area, hz)
    }

    /// 投影輪廓法：試轉不同角度，文字行對齊時「每列墨量」的起伏最大
    static func projectionAngle(_ img: CGImage, around a0: Double, range: Double) -> Double {
        projection(img, around: a0, range: range).angle
    }

    /// 同上，另外回傳「轉正後的起伏 ÷ 不轉的起伏」，越大代表越確定
    static func projection(_ img: CGImage, around a0: Double, range: Double) -> (angle: Double, gain: Double) {
        let k = min(1, 1000 / Double(max(img.width, img.height)))
        let W = max(1, Int(Double(img.width) * k)), H = max(1, Int(Double(img.height) * k))
        guard let ctx = CGContext(data: nil, width: W, height: H, bitsPerComponent: 8, bytesPerRow: W,
                                  space: CGColorSpaceCreateDeviceGray(),
                                  bitmapInfo: CGImageAlphaInfo.none.rawValue),
              let data = ctx.data else { return (a0, 1) }
        let px = data.bindMemory(to: UInt8.self, capacity: W * H)
        ctx.interpolationQuality = .low
        let x0 = W / 6, x1 = W - W / 6   // 只看中間，避開邊框與桌面

        func score(_ a: Double) -> Double {
            ctx.saveGState()
            ctx.setFillColor(CGColor(gray: 1, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: W, height: H))
            ctx.translateBy(x: Double(W) / 2, y: Double(H) / 2)
            ctx.rotate(by: -a * .pi / 180)
            ctx.draw(img, in: CGRect(x: -Double(W) / 2, y: -Double(H) / 2, width: Double(W), height: Double(H)))
            ctx.restoreGState()
            var prev = 0.0, total = 0.0
            for y in (H / 10)..<(H - H / 10) {
                var sum = 0
                let row = px + y * W
                for x in x0..<x1 { sum += 255 - Int(row[x]) }
                let v = Double(sum)
                if y > H / 10 { total += (v - prev) * (v - prev) }
                prev = v
            }
            return total
        }

        func search(_ center: Double, _ half: Double, _ step: Double) -> Double {
            var best = center, bestScore = -1.0
            var a = center - half
            while a <= center + half + 1e-9 {
                let sc = score(a)
                if sc > bestScore { bestScore = sc; best = a }
                a += step
            }
            return best
        }
        let coarse = search(a0, range, 0.2)
        let best = search(coarse, 0.25, 0.02)
        let base = score(a0)
        return (best, base > 0 ? score(best) / base : 1)
    }

    /// 轉 90°（直式文字的欄變成列，好用同一套投影法量歪斜；旋轉不改變歪斜方向）
    static func rotated90(_ img: CGImage) -> CGImage? {
        let w = img.width, h = img.height
        guard let ctx = CGContext(data: nil, width: h, height: w, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        ctx.translateBy(x: Double(h), y: 0)
        ctx.rotate(by: .pi / 2)
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage()
    }

    /// 看起來像紙本文件：大部分是白而不鮮豔的底（各區塊各自比較，容許光線不均），
    /// 深色筆跡少、彩色區域少。不靠文字辨識，所以直式文字、手寫也適用
    static func looksLikePaper(_ img: CGImage) -> Bool {
        let k = min(1, 400 / Double(max(img.width, img.height)))
        let w = max(8, Int(Double(img.width) * k)), h = max(8, Int(Double(img.height) * k))
        var buf = [UInt8](repeating: 0, count: w * h * 4)
        let ok = buf.withUnsafeMutableBytes { raw -> Bool in
            guard let ctx = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8,
                                      bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
            ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard ok else { return false }
        var L = [Double](repeating: 0, count: w * h), C = L
        for i in 0..<(w * h) {
            let r = Double(buf[i * 4]) / 255, g = Double(buf[i * 4 + 1]) / 255, b = Double(buf[i * 4 + 2]) / 255
            L[i] = 0.299 * r + 0.587 * g + 0.114 * b
            C[i] = max(r, g, b) - min(r, g, b)
        }
        let B = 8
        var paper = 0, ink = 0, colored = 0
        for by in 0..<B {
            for bx in 0..<B {
                let x0 = bx * w / B, x1 = (bx + 1) * w / B, y0 = by * h / B, y1 = (by + 1) * h / B
                var ls: [Double] = []
                for y in y0..<y1 { for x in x0..<x1 { ls.append(L[y * w + x]) } }
                guard !ls.isEmpty else { continue }
                ls.sort()
                let white = ls[Int(Double(ls.count) * 0.9)]
                for y in y0..<y1 {
                    for x in x0..<x1 {
                        let i = y * w + x
                        if white > 0.45 && L[i] > white - 0.08 && C[i] < 0.12 { paper += 1 }
                        else if white > 0.45 && L[i] < white - 0.3 { ink += 1 }
                        if C[i] > 0.25 { colored += 1 }
                    }
                }
            }
        }
        let n = Double(w * h)
        return Double(paper) / n >= 0.68 && Double(ink) / n <= 0.15 && Double(colored) / n <= 0.15
    }

    static func weightedMedian(_ v: [(Double, Double)]) -> Double {
        let s = v.sorted { $0.0 < $1.0 }
        let total = s.reduce(0) { $0 + $1.1 }
        var acc = 0.0
        for (a, wt) in s {
            acc += wt
            if acc >= total / 2 { return a }
        }
        return s.last?.0 ?? 0
    }

    static func polygonArea(_ q: [CGPoint]) -> Double {
        var a = 0.0
        for i in q.indices {
            let p = q[i], n = q[(i + 1) % q.count]
            a += p.x * n.y - n.x * p.y
        }
        return abs(a) / 2
    }
}

// MARK: - 繪製

enum Renderer {
    /// 把圖片旋轉 deg 度（順時針為正）後，取出 crop 範圍（以圖片中心為原點、y 向上的像素座標）
    static func render(_ img: CGImage, deg: Double, crop: CGRect, opaque: Bool) -> CGImage? {
        let w = Double(img.width), h = Double(img.height)
        if deg == 0 {   // 沒旋轉：直接切像素，不重新取樣
            let r = CGRect(x: (crop.minX + w / 2).rounded(), y: (h / 2 - crop.maxY).rounded(),
                           width: crop.width.rounded(), height: crop.height.rounded())
            if r == CGRect(x: 0, y: 0, width: w, height: h) { return img }
            if CGRect(x: 0, y: 0, width: w, height: h).contains(r), let c = img.cropping(to: r) { return c }
        }
        let W = max(1, Int(crop.width.rounded(.down))), H = max(1, Int(crop.height.rounded(.down)))
        let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
        var cs = srgb
        if let s = img.colorSpace, s.model == .rgb, s.supportsOutput { cs = s }
        let bpc = img.bitsPerComponent > 8 ? 16 : 8
        let info = CGImageAlphaInfo.premultipliedLast.rawValue
        guard let ctx = CGContext(data: nil, width: W, height: H, bitsPerComponent: bpc, bytesPerRow: 0,
                                  space: cs, bitmapInfo: info)
                ?? CGContext(data: nil, width: W, height: H, bitsPerComponent: 8, bytesPerRow: 0,
                             space: srgb, bitmapInfo: info)
        else { return nil }
        if opaque {
            ctx.setFillColor(CGColor(gray: 1, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: W, height: H))
        }
        ctx.interpolationQuality = .high
        ctx.translateBy(x: Double(W) / 2 - crop.midX, y: Double(H) / 2 - crop.midY)
        ctx.rotate(by: -deg * .pi / 180)
        ctx.draw(img, in: CGRect(x: -w / 2, y: -h / 2, width: w, height: h))
        return ctx.makeImage()
    }

    /// 把圖片等比縮放置中放到 size 大小的白底上
    static func place(_ img: CGImage, on size: CGSize) -> CGImage? {
        let W = max(1, Int(size.width)), H = max(1, Int(size.height))
        let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
        var cs = srgb
        if let s = img.colorSpace, s.model == .rgb, s.supportsOutput { cs = s }
        let bpc = img.bitsPerComponent > 8 ? 16 : 8
        let info = CGImageAlphaInfo.premultipliedLast.rawValue
        guard let ctx = CGContext(data: nil, width: W, height: H, bitsPerComponent: bpc, bytesPerRow: 0,
                                  space: cs, bitmapInfo: info)
                ?? CGContext(data: nil, width: W, height: H, bitsPerComponent: 8, bytesPerRow: 0,
                             space: srgb, bitmapInfo: info)
        else { return nil }
        ctx.setFillColor(CGColor(gray: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: W, height: H))
        let w = Double(img.width), h = Double(img.height)
        let k = min(Double(W) / w, Double(H) / h)
        ctx.interpolationQuality = .high
        ctx.draw(img, in: CGRect(x: (Double(W) - w * k) / 2, y: (Double(H) - h * k) / 2, width: w * k, height: h * k))
        return ctx.makeImage()
    }

    /// PDF 頁面考慮 /Rotate 後的顯示尺寸（點）
    static func pageSize(_ p: CGPDFPage) -> CGSize {
        let r = p.getBoxRect(.cropBox)
        let rot = ((Int(p.rotationAngle) % 360) + 360) % 360
        return (rot == 90 || rot == 270) ? CGSize(width: r.height, height: r.width) : r.size
    }

    /// 在 ctx 的 (0,0)-size 範圍內畫出 PDF 頁面
    static func drawPage(_ p: CGPDFPage, size: CGSize, in ctx: CGContext) {
        let rect = CGRect(origin: .zero, size: size)
        ctx.clip(to: rect)
        ctx.concatenate(p.getDrawingTransform(.cropBox, rect: rect, rotate: 0, preserveAspectRatio: true))
        ctx.drawPDFPage(p)
    }

    static func rasterize(_ p: CGPDFPage, maxPixel: Double) -> CGImage? {
        let sz = pageSize(p)
        let scale = min(maxPixel / max(sz.width, sz.height), 6)
        let pw = Int(ceil(sz.width * scale)), ph = Int(ceil(sz.height * scale))
        guard let ctx = CGContext(data: nil, width: pw, height: ph, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.setFillColor(CGColor(gray: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: pw, height: ph))
        ctx.interpolationQuality = .high
        ctx.scaleBy(x: Double(pw) / sz.width, y: Double(ph) / sz.height)
        drawPage(p, size: sz, in: ctx)
        return ctx.makeImage()
    }

    /// 轉成 JPEG 編碼的 CGImage，畫進 PDF 時會直接以 JPEG 內嵌，檔案較小
    static func jpegImage(_ img: CGImage, quality: Double) -> CGImage? {
        let data = NSMutableData()
        guard let d = CGImageDestinationCreateWithData(data as CFMutableData, UTType.jpeg.identifier as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(d, img, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(d), let provider = CGDataProvider(data: data as CFData) else { return nil }
        return CGImage(jpegDataProviderSource: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
}

struct AppError: LocalizedError {
    let message: String
    init(_ m: String) { message = m }
    var errorDescription: String? { message }
}

// MARK: - 資料模型

enum Tool: String { case straighten, crop, perspective }

enum CropRatio: String, CaseIterable, Identifiable {
    case free = "自由", original = "原始比例", square = "1:1", r4x3 = "4:3", r3x2 = "3:2", r16x9 = "16:9", a4 = "A4"
    var id: Self { self }

    /// 寬／高；橫豎依頁面方向
    func value(for size: CGSize) -> Double? {
        let r: Double
        switch self {
        case .free: return nil
        case .original: return size.width / size.height
        case .square: return 1
        case .r4x3: r = 4.0 / 3
        case .r3x2: r = 3.0 / 2
        case .r16x9: r = 16.0 / 9
        case .a4: r = 2.0.squareRoot()
        }
        return size.width >= size.height ? r : 1 / r
    }
}

/// 輸出紙張：內容等比縮放置中放進紙張，其餘補白
enum Paper: String, CaseIterable, Identifiable {
    case original = "原尺寸", a4Portrait = "A4 直式", a4Landscape = "A4 橫式"
    var id: Self { self }

    /// A4 尺寸（點）
    static let a4 = CGSize(width: 595.276, height: 841.89)

    /// 紙張尺寸（點），原尺寸為 nil
    var points: CGSize? {
        switch self {
        case .original: return nil
        case .a4Portrait: return Paper.a4
        case .a4Landscape: return CGSize(width: Paper.a4.height, height: Paper.a4.width)
        }
    }

    /// 把內容尺寸 c 往外補成紙張比例（不縮小內容）
    func expand(_ c: CGSize) -> CGSize {
        guard let p = points else { return c }
        let r = p.width / p.height
        return c.width / c.height > r ? CGSize(width: c.width, height: c.width / r)
                                       : CGSize(width: c.height * r, height: c.height)
    }
}

struct PageEdit: Equatable {
    var angle: Double = 0
    var crop: CGRect?          // nil = 預設範圍
    var quad: [CGPoint]?       // 四角校正，nil = 不校正
}

struct EditState: Equatable {
    var pages: [PageEdit] = []
    var enhance: Enhance = .none
    var autoCrop = true        // 去除旋轉後的空白角
    var paper: Paper = .original
}

@MainActor
final class Model: ObservableObject {
    enum Kind { case image, pdf }

    @Published private(set) var url: URL?
    @Published private(set) var kind: Kind = .image
    @Published var pageIndex = 0 { didSet { _ = onCancelDrag?() } }
    @Published var tool: Tool = .straighten
    @Published private(set) var ratio: CropRatio = .free
    @Published var showGrid = true
    @Published var status: String?
    @Published var busy = false
    @Published private(set) var state = EditState()

    private(set) var origSizes: [CGSize] = []
    private var rawCache: [Int: CGImage] = [:]
    private var enhancedCache: [String: CGImage] = [:]
    private var perspectiveCache: [String: CGImage] = [:]
    private var fullImage: CGImage?
    private var imageType: CFString?
    private var imageProps: [CFString: Any] = [:]
    private var pdf: CGPDFDocument?

    weak var undoManager: UndoManager?
    var onCancelDrag: (() -> Bool)?
    var onDrop: (([URL]) -> Void)?
    private var lastEdit = Date.distantPast

    var pageCount: Int { state.pages.count }
    var isDirty: Bool {
        state.enhance != .none || state.paper != .original || state.pages.contains { $0.angle != 0 || $0.crop != nil || $0.quad != nil }
    }

    /// 頁面尺寸（四角校正後的尺寸）
    func size(_ i: Int) -> CGSize {
        if let q = state.pages[i].quad { return Perspective.size(q, origSizes[i]) }
        return origSizes[i]
    }
    var pageSizes: [CGSize] { state.pages.indices.map(size) }
    var page: PageEdit { state.pages.indices.contains(pageIndex) ? state.pages[pageIndex] : PageEdit() }

    // MARK: 編輯與還原

    /// 所有修改都經過這裡；0.8 秒內的連續修改（拖滑桿、按住方向鍵）合併成一步還原
    private func edit(_ f: (inout EditState) -> Void) {
        var s = state
        f(&s)
        guard s != state else { return }
        let old = state
        state = s
        let now = Date()
        if now.timeIntervalSince(lastEdit) > 0.8 { registerUndo(old) }
        lastEdit = now
    }

    private func registerUndo(_ old: EditState) {
        guard let um = undoManager else { return }
        // 每一步都明確包成獨立群組：不在事件中的修改（例如智慧模式在背景算完才套用）
        // 若交給自動分組，會跟下一個動作併成同一步
        let manual = um.groupingLevel == 0 && !um.isUndoing && !um.isRedoing
        if manual { um.groupsByEvent = false; um.beginUndoGrouping() }
        defer { if manual { um.endUndoGrouping(); um.groupsByEvent = true } }
        um.registerUndo(withTarget: self) { m in
            MainActor.assumeIsolated {
                let cur = m.state
                m.state = old
                m.lastEdit = .distantPast
                m.registerUndo(cur)
            }
        }
    }

    /// 讓下一個修改自成一步
    func newStep() { lastEdit = .distantPast }

    private func editPage(_ f: (inout PageEdit) -> Void) {
        guard state.pages.indices.contains(pageIndex) else { return }
        edit { f(&$0.pages[pageIndex]) }
    }

    var angle: Double {
        get { page.angle }
        set { editPage { $0.angle = Geo.norm(newValue) } }
    }

    var enhance: Enhance {
        get { state.enhance }
        set { newStep(); edit { $0.enhance = newValue }; newStep() }
    }

    var autoCrop: Bool {
        get { state.autoCrop }
        set { newStep(); edit { $0.autoCrop = newValue }; newStep() }
    }

    var paper: Paper {
        get { state.paper }
        set { newStep(); edit { $0.paper = newValue }; newStep() }
    }

    /// 紙張範圍（與裁切範圍同座標、以裁切中心為中心）；原尺寸時等於裁切範圍
    func paperRect(_ i: Int) -> CGRect {
        let c = effectiveCrop(i)
        let s = state.paper.expand(c.size)
        return CGRect(x: c.midX - s.width / 2, y: c.midY - s.height / 2, width: s.width, height: s.height)
    }

    func setCrop(_ r: CGRect?) { editPage { $0.crop = r } }

    func straighten(by d: Double) {
        newStep()
        angle += d
        newStep()
    }

    /// Esc：本頁回到原始狀態（角度、裁切、增強）
    func revert() {
        newStep()
        edit {
            if $0.pages.indices.contains(pageIndex) { $0.pages[pageIndex] = PageEdit() }
            $0.enhance = .none
            $0.paper = .original
        }
        newStep()
        ratio = .free
    }

    func setQuad(_ q: [CGPoint]?) {
        let v = (q.map(Perspective.isFull) ?? true) ? nil : q
        editPage { $0.quad = v; $0.crop = nil }
    }

    func resetQuad() { newStep(); setQuad(nil); newStep() }

    func autoDetect() {
        guard let raw = rawPreview(pageIndex) else { return }
        guard let q = Perspective.detect(raw) else {
            NSSound.beep()
            alert("找不到文件邊緣", "請手動拖曳四個角對齊文件邊緣。")
            return
        }
        newStep()
        setQuad(q)
        newStep()
    }

    /// 智慧模式：all = true 時處理所有頁（PDF）
    func smart(all: Bool) {
        guard url != nil, !busy else { return }
        let pages = all ? Array(state.pages.indices) : [pageIndex]
        let raws = pages.compactMap { i in rawPreview(i).map { (i, $0) } }
        busy = true
        status = all && pages.count > 1 ? "智慧處理中（\(pages.count) 頁）…" : "智慧處理中…"
        let input = raws
        Task.detached(priority: .userInitiated) {
            let results = input.map { ($0.0, Smart.analyze($0.1)) }
            let out = results
            await MainActor.run { self.applySmart(out) }
        }
    }

    private func applySmart(_ results: [(Int, SmartResult)]) {
        busy = false
        guard !results.isEmpty else { status = nil; return }
        // 增強模式是整份文件共用：多數頁是文件就用文件模式
        let docs = results.filter { $0.1.isDocument }.count
        let enhance: Enhance = docs * 2 >= results.count ? .document : .auto
        newStep()
        edit { s in
            for (i, r) in results where s.pages.indices.contains(i) {
                s.pages[i] = PageEdit(angle: r.angle, crop: nil, quad: r.quad)
            }
            s.enhance = enhance
            s.autoCrop = true
        }
        newStep()
        tool = .straighten
        var r = results.first { $0.0 == pageIndex }?.1 ?? results[0].1
        r.enhance = enhance
        let msg = results.count > 1 ? "智慧模式完成 \(results.count) 頁" : "智慧模式：\(r.summary)"
        status = msg + "（⌘Z 可復原）"
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 6_000_000_000)
            if self.status?.hasPrefix(msg) == true { self.status = nil }
        }
    }

    func resetCrop() { newStep(); setCrop(nil); newStep(); ratio = .free }

    func applyToAll() {
        newStep()
        let p = page, sz = size(pageIndex), sizes = pageSizes
        edit { s in
            for i in s.pages.indices {
                s.pages[i].angle = p.angle
                s.pages[i].crop = sizes[i] == sz ? p.crop : nil
            }
        }
        newStep()
    }

    func setRatio(_ r: CropRatio) {
        ratio = r
        guard state.pages.indices.contains(pageIndex), let v = r.value(for: size(pageIndex)) else { return }
        let base = effectiveCrop(pageIndex)
        var w = base.width, h = base.height
        if w / h > v { w = h * v } else { h = w / v }
        newStep()
        setCrop(CGRect(x: base.midX - w / 2, y: base.midY - h / 2, width: w, height: h))
        newStep()
    }

    func prevPage() { if pageIndex > 0 { pageIndex -= 1 } }
    func nextPage() { if pageIndex < pageCount - 1 { pageIndex += 1 } }

    // MARK: 裁切範圍（以頁面中心為原點、y 向上；圖片為像素、PDF 為點）

    func defaultCrop(_ i: Int) -> CGRect {
        let s = size(i), a = state.pages[i].angle
        if a == 0 { return Geo.centered(s) }
        if state.autoCrop {
            let k = Geo.cropScale(s.width, s.height, a)
            return Geo.centered(CGSize(width: s.width * k, height: s.height * k))
        }
        return Geo.centered(Geo.bounds(s.width, s.height, a))
    }

    func isValid(_ r: CGRect, _ i: Int) -> Bool {
        let s = size(i), a = state.pages[i].angle
        let corners = [CGPoint(x: r.minX, y: r.minY), CGPoint(x: r.maxX, y: r.minY),
                       CGPoint(x: r.minX, y: r.maxY), CGPoint(x: r.maxX, y: r.maxY)]
        if state.autoCrop {
            let t = a * .pi / 180, c = cos(t), sn = sin(t)
            let hw = s.width / 2 + 0.01, hh = s.height / 2 + 0.01
            return corners.allSatisfy { p in
                abs(p.x * c - p.y * sn) <= hw && abs(p.x * sn + p.y * c) <= hh
            }
        }
        let b = Geo.centered(Geo.bounds(s.width, s.height, a)).insetBy(dx: -0.01, dy: -0.01)
        return corners.allSatisfy { b.contains($0) }
    }

    /// 實際輸出範圍：自訂裁切在角度改變後若超出圖片，會以中心為準縮小
    func effectiveCrop(_ i: Int) -> CGRect {
        let d = defaultCrop(i)
        guard let c = state.pages[i].crop else { return d }
        if isValid(c, i) { return c }
        let center = CGRect(x: c.midX, y: c.midY, width: 0, height: 0)
        guard isValid(center, i) else { return d }
        return Geo.constrain(from: center, to: c) { isValid($0, i) }
    }

    // MARK: 預覽

    var currentPreview: CGImage? { preview(pageIndex) }

    /// 未校正、未增強的預覽（四角校正工具用）
    func rawPreview(_ i: Int) -> CGImage? {
        if let r = rawCache[i] { return r }
        guard kind == .pdf, let p = pdf?.page(at: i + 1) else { return nil }
        let r = Renderer.rasterize(p, maxPixel: 2400)
        rawCache[i] = r
        return r
    }

    private var smallCache: [Int: CGImage] = [:]
    private var liveKey = ""
    private var liveImage: CGImage?

    /// 四角校正工具旁的即時預覽：用小圖算，拖角時也夠快
    func livePreview(_ i: Int) -> CGImage? {
        guard state.pages.indices.contains(i) else { return nil }
        var small = smallCache[i]
        if small == nil, let raw = rawPreview(i) {
            let k = min(1, 900 / Double(max(raw.width, raw.height)))
            let w = max(1, Int(Double(raw.width) * k)), h = max(1, Int(Double(raw.height) * k))
            if let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                   space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                   bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) {
                ctx.interpolationQuality = .high
                ctx.draw(raw, in: CGRect(x: 0, y: 0, width: w, height: h))
                small = ctx.makeImage()
                smallCache[i] = small
            }
        }
        guard var img = small else { return nil }
        let q = state.pages[i].quad
        let key = "\(i)|\(Perspective.key(q))|\(state.enhance.rawValue)"
        if key == liveKey, let c = liveImage { return c }
        if let q { img = Perspective.apply(img, q) }
        img = Enhancer.apply(img, state.enhance)
        liveKey = key
        liveImage = img
        return img
    }

    /// 四角校正 → 掃描增強
    func preview(_ i: Int) -> CGImage? {
        guard state.pages.indices.contains(i), var img = rawPreview(i) else { return nil }
        let q = state.pages[i].quad, qk = Perspective.key(q)
        if let q {
            let key = "\(i)|\(qk)"
            if let c = perspectiveCache[key] { img = c } else {
                if perspectiveCache.count > 24 { perspectiveCache.removeAll() }
                img = Perspective.apply(img, q)
                perspectiveCache[key] = img
            }
        }
        let e = state.enhance
        if e == .none { return img }
        let key = "\(i)|\(qk)|\(e.rawValue)"
        if let c = enhancedCache[key] { return c }
        if enhancedCache.count > 24 { enhancedCache.removeAll() }
        let out = Enhancer.apply(img, e)
        enhancedCache[key] = out
        return out
    }

    static var writableTypes: Set<String> {
        Set((CGImageDestinationCopyTypeIdentifiers() as? [String]) ?? [])
    }

    var canOverwrite: Bool {
        guard url != nil else { return false }
        if kind == .pdf { return true }
        guard let t = imageType else { return false }
        return Self.writableTypes.contains(t as String)
    }

    // MARK: 開檔

    @discardableResult
    func load(_ url: URL) -> Bool {
        do {
            let isPDF = UTType(filenameExtension: url.pathExtension)?.conforms(to: .pdf) ?? false
            if isPDF { try loadPDF(url) } else { try loadImage(url) }
            enhancedCache = [:]
            perspectiveCache = [:]
            smallCache = [:]
            liveKey = ""
            liveImage = nil
            state = EditState(pages: Array(repeating: PageEdit(), count: origSizes.count),
                              enhance: .none, autoCrop: state.autoCrop, paper: .original)
            undoManager?.removeAllActions()
            lastEdit = .distantPast
            pageIndex = 0
            ratio = .free
            self.url = url
            NSDocumentController.shared.noteNewRecentDocumentURL(url)
            return true
        } catch {
            alert("無法開啟「\(url.lastPathComponent)」", error.localizedDescription)
            return false
        }
    }

    private func loadImage(_ url: URL) throws {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let type = CGImageSourceGetType(src),
              CGImageSourceGetCount(src) > 0 else { throw AppError("不是可辨識的圖片格式") }
        let props = (CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]) ?? [:]
        let orientation = (props[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        let pw = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
        let ph = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0

        var full: CGImage?
        if orientation == 1 {
            full = CGImageSourceCreateImageAtIndex(src, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
        } else {   // 套用 EXIF 方向，轉正後再處理
            full = CGImageSourceCreateThumbnailAtIndex(src, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: max(pw, ph, 1),
                kCGImageSourceShouldCacheImmediately: true,
            ] as CFDictionary)
        }
        guard let full else { throw AppError("無法解碼圖片") }
        let preview = CGImageSourceCreateThumbnailAtIndex(src, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 2400,
        ] as CFDictionary) ?? full

        kind = .image
        pdf = nil
        fullImage = full
        imageType = type
        imageProps = props
        origSizes = [CGSize(width: full.width, height: full.height)]
        rawCache = [0: preview]
    }

    private func loadPDF(_ url: URL) throws {
        guard let doc = CGPDFDocument(url as CFURL) else { throw AppError("不是可辨識的 PDF") }
        if doc.isEncrypted && !doc.isUnlocked && !doc.unlockWithPassword("") {
            throw AppError("PDF 有密碼保護，請先解除密碼")
        }
        guard doc.numberOfPages > 0 else { throw AppError("PDF 沒有任何頁面") }
        kind = .pdf
        pdf = doc
        fullImage = nil
        imageType = nil
        imageProps = [:]
        origSizes = (1...doc.numberOfPages).map { Renderer.pageSize(doc.page(at: $0)!) }
        rawCache = [:]
    }

    // MARK: 存檔

    @discardableResult
    func save(confirm: Bool = true) -> Bool {
        guard let url else { return false }
        guard canOverwrite else { return saveAs() }
        let key = "SkipOverwriteConfirm"
        if confirm && !UserDefaults.standard.bool(forKey: key) {
            let a = NSAlert()
            a.messageText = "要覆蓋原檔「\(url.lastPathComponent)」嗎？"
            a.informativeText = "覆蓋後無法復原。若要保留原檔，請用「另存新檔」。"
            a.addButton(withTitle: "覆蓋")
            a.addButton(withTitle: "取消")
            a.showsSuppressionButton = true
            a.suppressionButton?.title = "不再詢問"
            guard a.runModal() == .alertFirstButtonReturn else { return false }
            if a.suppressionButton?.state == .on { UserDefaults.standard.set(true, forKey: key) }
        }
        return write(to: url, type: kind == .pdf ? UTType.pdf.identifier as CFString : imageType!)
    }

    @discardableResult
    func saveAs() -> Bool {
        guard let url else { return false }
        let p = NSSavePanel()
        let base = url.deletingPathExtension().lastPathComponent
        let defaultType: UTType
        if kind == .pdf {
            defaultType = .pdf
            p.allowedContentTypes = [.pdf]
        } else {
            defaultType = (imageType.flatMap { UTType($0 as String) }).flatMap {
                Self.writableTypes.contains($0.identifier) ? $0 : nil
            } ?? .jpeg
            var types = [defaultType]
            for t in [UTType.jpeg, .png, .heic, .tiff] where !types.contains(t) { types.append(t) }
            p.allowedContentTypes = types
            p.allowsOtherFileTypes = true
        }
        p.directoryURL = url.deletingLastPathComponent()
        p.nameFieldStringValue = "\(base)_拉直.\(defaultType.preferredFilenameExtension ?? url.pathExtension)"
        p.canCreateDirectories = true
        guard p.runModal() == .OK, let dest = p.url else { return false }
        var type = defaultType.identifier
        if kind == .image, let t = UTType(filenameExtension: dest.pathExtension),
           Self.writableTypes.contains(t.identifier) {
            type = t.identifier
        }
        return write(to: dest, type: type as CFString)
    }

    private func write(to dest: URL, type: CFString) -> Bool {
        do {
            if kind == .pdf { try writePDF(to: dest) } else { try writeImage(to: dest, type: type) }
            load(dest)   // 存檔後改以新檔繼續編輯
            return true
        } catch {
            alert("存檔失敗", error.localizedDescription)
            return false
        }
    }

    private func atomicWrite(_ url: URL, _ body: (URL) throws -> Void) throws {
        let tmp = url.deletingLastPathComponent()
            .appendingPathComponent(".\(UUID().uuidString)-\(url.lastPathComponent)")
        do {
            try body(tmp)
            if FileManager.default.fileExists(atPath: url.path) {
                _ = try FileManager.default.replaceItemAt(url, withItemAt: tmp)
            } else {
                try FileManager.default.moveItem(at: tmp, to: url)
            }
        } catch {
            try? FileManager.default.removeItem(at: tmp)
            throw error
        }
    }

    /// 旋轉後的邊緣會有反鋸齒半透明線，去除空白角時往內縮一點
    private func outputCrop(_ i: Int, inset: Double) -> CGRect {
        let c = effectiveCrop(i)
        return (state.pages[i].angle != 0 && state.autoCrop) ? c.insetBy(dx: inset, dy: inset) : c
    }

    private func writeImage(to url: URL, type: CFString) throws {
        guard let full = fullImage else { throw AppError("沒有圖片") }
        var src = full
        if let q = state.pages[0].quad { src = Perspective.apply(src, q) }
        src = Enhancer.apply(src, state.enhance)
        let opaque = UTType(type as String)?.conforms(to: .jpeg) ?? false   // JPEG 沒有透明，空白角補白
        guard var out = Renderer.render(src, deg: state.pages[0].angle, crop: outputCrop(0, inset: 1), opaque: opaque)
        else { throw AppError("影像處理失敗") }
        var dpi: Double?
        if let paper = state.paper.points {
            let s = state.paper.expand(CGSize(width: out.width, height: out.height))
            guard let placed = Renderer.place(out, on: CGSize(width: s.width.rounded(), height: s.height.rounded()))
            else { throw AppError("影像處理失敗") }
            out = placed
            dpi = Double(out.width) / (paper.width / 72)
        }

        var p = imageProps
        for k in [kCGImagePropertyPixelWidth, kCGImagePropertyPixelHeight, kCGImagePropertyDepth,
                  kCGImagePropertyHasAlpha, kCGImagePropertyColorModel, kCGImagePropertyProfileName] {
            p.removeValue(forKey: k)
        }
        p[kCGImagePropertyOrientation] = 1
        if var tiff = p[kCGImagePropertyTIFFDictionary] as? [CFString: Any] {
            tiff[kCGImagePropertyTIFFOrientation] = 1
            p[kCGImagePropertyTIFFDictionary] = tiff
        }
        if var exif = p[kCGImagePropertyExifDictionary] as? [CFString: Any] {
            exif[kCGImagePropertyExifPixelXDimension] = out.width
            exif[kCGImagePropertyExifPixelYDimension] = out.height
            p[kCGImagePropertyExifDictionary] = exif
        }
        if let dpi {   // 設定解析度，列印時剛好是 A4
            p[kCGImagePropertyDPIWidth] = dpi
            p[kCGImagePropertyDPIHeight] = dpi
            if var jfif = p[kCGImagePropertyJFIFDictionary] as? [CFString: Any] {
                jfif[kCGImagePropertyJFIFXDensity] = dpi
                jfif[kCGImagePropertyJFIFYDensity] = dpi
                jfif[kCGImagePropertyJFIFDensityUnit] = 1
                p[kCGImagePropertyJFIFDictionary] = jfif
            }
            p.removeValue(forKey: kCGImagePropertyPNGDictionary)
            if var tiff = p[kCGImagePropertyTIFFDictionary] as? [CFString: Any] {
                tiff[kCGImagePropertyTIFFXResolution] = dpi
                tiff[kCGImagePropertyTIFFYResolution] = dpi
                tiff[kCGImagePropertyTIFFResolutionUnit] = 2
                p[kCGImagePropertyTIFFDictionary] = tiff
            }
        }
        p[kCGImageDestinationLossyCompressionQuality] = 0.95

        try atomicWrite(url) { tmp in
            guard let d = CGImageDestinationCreateWithURL(tmp as CFURL, type, 1, nil)
            else { throw AppError("不支援輸出此格式") }
            CGImageDestinationAddImage(d, out, p as CFDictionary)
            guard CGImageDestinationFinalize(d) else { throw AppError("寫入圖片失敗") }
        }
    }

    private func writePDF(to url: URL) throws {
        guard let doc = pdf, let src = self.url else { throw AppError("沒有 PDF") }
        var info: [CFString: Any] = [kCGPDFContextCreator: "拉直"]
        if let attrs = PDFDocument(url: src)?.documentAttributes {
            let map: [(PDFDocumentAttribute, CFString)] = [
                (.titleAttribute, kCGPDFContextTitle), (.authorAttribute, kCGPDFContextAuthor),
                (.subjectAttribute, kCGPDFContextSubject), (.keywordsAttribute, kCGPDFContextKeywords),
            ]
            for (a, k) in map { if let v = attrs[a] { info[k] = v } }
        }
        let data = NSMutableData()
        guard let consumer = CGDataConsumer(data: data as CFMutableData),
              let ctx = CGContext(consumer: consumer, mediaBox: nil, info as CFDictionary)
        else { throw AppError("無法建立 PDF") }

        for i in 0..<doc.numberOfPages {
            guard let page = doc.page(at: i + 1) else { continue }
            let sz = size(i), orig = origSizes[i], a = state.pages[i].angle, quad = state.pages[i].quad
            let crop = outputCrop(i, inset: 0.5)
            let box = CGRect(origin: .zero, size: crop.size)
            var media = CGRect(origin: .zero, size: state.paper.points ?? crop.size)
            let boxData = NSData(bytes: &media, length: MemoryLayout<CGRect>.size)
            ctx.beginPDFPage([kCGPDFContextMediaBox: boxData] as CFDictionary)
            ctx.saveGState()
            if media.size != box.size {   // 放到紙張上：等比縮放置中，其餘補白
                ctx.setFillColor(CGColor(gray: 1, alpha: 1))
                ctx.fill(media)
                let k = min(media.width / box.width, media.height / box.height)
                ctx.translateBy(x: (media.width - box.width * k) / 2, y: (media.height - box.height * k) / 2)
                ctx.scaleBy(x: k, y: k)
                ctx.clip(to: box)
            }
            if state.enhance == .none && quad == nil {
                // 向量輸出：文字仍可選取
                ctx.translateBy(x: -crop.minX, y: -crop.minY)
                ctx.rotate(by: -a * .pi / 180)
                ctx.translateBy(x: -sz.width / 2, y: -sz.height / 2)
                Renderer.drawPage(page, size: sz, in: ctx)
            } else {
                // 四角校正／掃描增強：以 300 dpi 點陣化處理後，以 JPEG 內嵌
                guard var raster = Renderer.rasterize(page, maxPixel: min(max(orig.width, orig.height) * 300 / 72, 7000))
                else { throw AppError("第 \(i + 1) 頁點陣化失敗") }
                let k = Double(raster.width) / orig.width
                if let quad { raster = Perspective.apply(raster, quad) }
                let enhanced = Enhancer.apply(raster, state.enhance)
                let cropPx = CGRect(x: crop.minX * k, y: crop.minY * k, width: crop.width * k, height: crop.height * k)
                guard let out = Renderer.render(enhanced, deg: a, crop: cropPx, opaque: true),
                      let jpg = Renderer.jpegImage(out, quality: 0.85)
                else { throw AppError("第 \(i + 1) 頁處理失敗") }
                ctx.interpolationQuality = .high
                ctx.draw(jpg, in: box)
            }
            ctx.restoreGState()
            ctx.endPDFPage()
        }
        ctx.closePDF()
        try atomicWrite(url) { tmp in try (data as Data).write(to: tmp) }
    }

    private func alert(_ title: String, _ text: String) {
        let a = NSAlert()
        a.messageText = title
        a.informativeText = text
        a.runModal()
    }
}

// MARK: - 畫布

final class CanvasView: NSView {
    var model: Model! {
        didSet {
            model.onCancelDrag = { [weak self] in self?.cancelDrag() ?? false }
        }
    }

    private enum Drag {
        case line(CGPoint, CGPoint)
        case move(start: CGRect, from: CGPoint)
        case resize(start: CGRect, l: Bool, r: Bool, b: Bool, t: Bool)
        case create(anchor: CGPoint)
        case corner(Int, start: [CGPoint]?)
    }
    private var drag: Drag?
    private var dragStartCrop: CGRect?

    // 目前的版面：頁面座標 → 視圖座標
    private var center = CGPoint.zero
    private var scale = 1.0

    override var acceptsFirstResponder: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        registerForDraggedTypes([.fileURL])
    }
    required init?(coder: NSCoder) { fatalError() }

    private var perspectiveMode: Bool { model.tool == .perspective }

    private func layoutInfo() -> (size: CGSize, angle: Double)? {
        let i = model.pageIndex
        guard model.state.pages.indices.contains(i) else { return nil }
        let sz = perspectiveMode ? model.origSizes[i] : model.size(i)
        let a = perspectiveMode ? 0 : model.angle
        var bb = Geo.bounds(sz.width, sz.height, a)
        if !perspectiveMode && model.state.paper != .original {   // 紙張外框也要放得下
            let p = model.paperRect(i)
            bb.width = max(bb.width, 2 * max(-p.minX, p.maxX))
            bb.height = max(bb.height, 2 * max(-p.minY, p.maxY))
        }
        let m = 28.0
        scale = max(0.0001, min((bounds.width - 2 * m) / bb.width, (bounds.height - 2 * m) / bb.height))
        center = CGPoint(x: bounds.midX, y: bounds.midY)
        return (sz, a)
    }

    private func toView(_ p: CGPoint) -> CGPoint { CGPoint(x: center.x + p.x * scale, y: center.y + p.y * scale) }
    private func toPage(_ p: CGPoint) -> CGPoint { CGPoint(x: (p.x - center.x) / scale, y: (p.y - center.y) / scale) }
    private func toView(_ r: CGRect) -> CGRect {
        CGRect(x: center.x + r.minX * scale, y: center.y + r.minY * scale, width: r.width * scale, height: r.height * scale)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        NSColor(white: 0.12, alpha: 1).setFill()
        bounds.fill()
        guard let (sz, a) = layoutInfo() else { return }
        if perspectiveMode { drawPerspective(ctx, sz); return }
        guard let img = model.currentPreview else { return }

        ctx.saveGState()
        ctx.translateBy(x: center.x, y: center.y)
        ctx.rotate(by: -a * .pi / 180)
        ctx.interpolationQuality = .high
        let dw = sz.width * scale, dh = sz.height * scale
        ctx.draw(img, in: CGRect(x: -dw / 2, y: -dh / 2, width: dw, height: dh))
        ctx.restoreGState()

        let frame = toView(model.effectiveCrop(model.pageIndex))
        let path = CGMutablePath()
        path.addRect(bounds)
        path.addRect(frame)
        ctx.addPath(path)
        ctx.setFillColor(CGColor(gray: 0, alpha: 0.6))
        ctx.fillPath(using: .evenOdd)

        if model.state.paper != .original {   // 紙張外框：補白的部分
            let paper = toView(model.paperRect(model.pageIndex))
            let margin = CGMutablePath()
            margin.addRect(paper)
            margin.addRect(frame)
            ctx.addPath(margin)
            ctx.setFillColor(CGColor(gray: 1, alpha: 1))
            ctx.fillPath(using: .evenOdd)
            ctx.setStrokeColor(NSColor.systemBlue.cgColor)
            ctx.setLineWidth(1)
            ctx.setLineDash(phase: 0, lengths: [5, 3])
            ctx.stroke(paper.insetBy(dx: 0.5, dy: 0.5))
            ctx.setLineDash(phase: 0, lengths: [])
            (model.state.paper.rawValue as NSString).draw(at: CGPoint(x: paper.minX + 4, y: paper.maxY + 6), withAttributes: [
                .font: NSFont.systemFont(ofSize: 11, weight: .semibold),
                .foregroundColor: NSColor.systemBlue,
            ])
        }

        let cropping = model.tool == .crop
        if model.showGrid || (cropping && drag != nil) {
            ctx.setStrokeColor(CGColor(gray: 0.5, alpha: 0.6))
            ctx.setLineWidth(0.5)
            let n = cropping ? 3 : 9
            for i in 1..<n {
                let x = frame.minX + frame.width * Double(i) / Double(n)
                let y = frame.minY + frame.height * Double(i) / Double(n)
                ctx.move(to: CGPoint(x: x, y: frame.minY)); ctx.addLine(to: CGPoint(x: x, y: frame.maxY))
                ctx.move(to: CGPoint(x: frame.minX, y: y)); ctx.addLine(to: CGPoint(x: frame.maxX, y: y))
            }
            ctx.strokePath()
        }
        ctx.setStrokeColor(CGColor(gray: 1, alpha: 0.9))
        ctx.setLineWidth(1)
        ctx.stroke(frame.insetBy(dx: 0.5, dy: 0.5))

        if cropping {
            for (p, _, _, _, _) in handles(frame) {
                let r = CGRect(x: p.x - 5, y: p.y - 5, width: 10, height: 10)
                ctx.setFillColor(CGColor(gray: 1, alpha: 1))
                ctx.fill(r)
                ctx.setStrokeColor(CGColor(gray: 0, alpha: 0.7))
                ctx.stroke(r)
            }
            let c = model.effectiveCrop(model.pageIndex)
            let label = "\(Int(c.width.rounded())) × \(Int(c.height.rounded()))\(model.kind == .pdf ? " pt" : " px")" as NSString
            label.draw(at: CGPoint(x: frame.minX + 4, y: frame.maxY + 6), withAttributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium),
                .foregroundColor: NSColor.white,
            ])
        }

        if case let .line(s, e) = drag {
            ctx.setStrokeColor(NSColor.systemYellow.cgColor)
            ctx.setLineWidth(1.5)
            ctx.move(to: s); ctx.addLine(to: e); ctx.strokePath()
            ctx.setFillColor(NSColor.systemYellow.cgColor)
            for p in [s, e] { ctx.fillEllipse(in: CGRect(x: p.x - 3, y: p.y - 3, width: 6, height: 6)) }
            if let d = Self.correction(s, e) {
                let label = String(format: "%+.2f°", d) as NSString
                label.draw(at: CGPoint(x: e.x + 8, y: e.y + 8), withAttributes: [
                    .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .semibold),
                    .foregroundColor: NSColor.black,
                    .backgroundColor: NSColor.systemYellow,
                ])
            }
        }
    }

    // MARK: 四角校正

    private var quad: [CGPoint] { model.page.quad ?? Perspective.full }

    private func imageRect(_ sz: CGSize) -> CGRect {
        CGRect(x: center.x - sz.width * scale / 2, y: center.y - sz.height * scale / 2,
               width: sz.width * scale, height: sz.height * scale)
    }

    private func quadPoints(_ sz: CGSize) -> [CGPoint] {
        let r = imageRect(sz)
        return quad.map { CGPoint(x: r.minX + $0.x * r.width, y: r.minY + $0.y * r.height) }
    }

    private func drawPerspective(_ ctx: CGContext, _ sz: CGSize) {
        guard let img = model.rawPreview(model.pageIndex) else { return }
        let r = imageRect(sz)
        ctx.interpolationQuality = .high
        ctx.draw(img, in: r)
        let pts = quadPoints(sz)

        func quadPath() -> CGPath {
            let p = CGMutablePath()
            p.addLines(between: pts)
            p.closeSubpath()
            return p
        }
        let dim = CGMutablePath()
        dim.addRect(bounds)
        dim.addPath(quadPath())
        ctx.addPath(dim)
        ctx.setFillColor(CGColor(gray: 0, alpha: 0.55))
        ctx.fillPath(using: .evenOdd)

        ctx.addPath(quadPath())
        ctx.setStrokeColor(NSColor.systemYellow.cgColor)
        ctx.setLineWidth(1.5)
        ctx.strokePath()
        for p in pts {
            let c = CGRect(x: p.x - 7, y: p.y - 7, width: 14, height: 14)
            ctx.setFillColor(NSColor.systemYellow.withAlphaComponent(0.35).cgColor)
            ctx.fillEllipse(in: c)
            ctx.setStrokeColor(NSColor.systemYellow.cgColor)
            ctx.strokeEllipse(in: c)
        }

        drawLivePreview(ctx, imageRect: r)

        // 拖曳時顯示放大鏡
        if case let .corner(k, _) = drag {
            let p = pts[k], rad = 80.0, z = 4.0
            let lc = CGPoint(x: p.x < bounds.midX ? bounds.maxX - rad - 16 : bounds.minX + rad + 16,
                             y: bounds.maxY - rad - 16)
            let circle = CGRect(x: lc.x - rad, y: lc.y - rad, width: rad * 2, height: rad * 2)
            ctx.saveGState()
            ctx.addEllipse(in: circle)
            ctx.clip()
            ctx.setFillColor(CGColor(gray: 0.12, alpha: 1))
            ctx.fill(circle)
            ctx.translateBy(x: lc.x, y: lc.y)
            ctx.scaleBy(x: z, y: z)
            ctx.translateBy(x: -p.x, y: -p.y)
            ctx.draw(img, in: r)
            ctx.addPath(quadPath())
            ctx.setStrokeColor(NSColor.systemYellow.cgColor)
            ctx.setLineWidth(1 / z)
            ctx.strokePath()
            ctx.restoreGState()
            ctx.setStrokeColor(CGColor(gray: 1, alpha: 0.9))
            ctx.setLineWidth(2)
            ctx.strokeEllipse(in: circle)
            ctx.setStrokeColor(NSColor.systemRed.cgColor)
            ctx.setLineWidth(1)
            ctx.move(to: CGPoint(x: lc.x - 10, y: lc.y)); ctx.addLine(to: CGPoint(x: lc.x + 10, y: lc.y))
            ctx.move(to: CGPoint(x: lc.x, y: lc.y - 10)); ctx.addLine(to: CGPoint(x: lc.x, y: lc.y + 10))
            ctx.strokePath()
        }
    }

    /// 即時預覽小窗：放在圖片旁較空的一側；兩側都太窄就疊在右下角
    private func drawLivePreview(_ ctx: CGContext, imageRect r: CGRect) {
        guard let img = model.livePreview(model.pageIndex) else { return }
        let iw = Double(img.width), ih = Double(img.height)
        let pad = 14.0, labelH = 22.0
        let freeL = r.minX - bounds.minX, freeR = bounds.maxX - r.maxX
        var area: CGRect
        if max(freeL, freeR) >= 180 {
            area = freeR >= freeL
                ? CGRect(x: r.maxX + pad, y: bounds.minY + pad, width: freeR - 2 * pad, height: bounds.height - 2 * pad)
                : CGRect(x: bounds.minX + pad, y: bounds.minY + pad, width: freeL - 2 * pad, height: bounds.height - 2 * pad)
            area.size.height = min(area.height, bounds.height * 0.6)
        } else {
            let w = bounds.width * 0.3, h = bounds.height * 0.35
            area = CGRect(x: bounds.maxX - w - pad, y: bounds.minY + pad, width: w, height: h)
        }
        let k = min(area.width / iw, (area.height - labelH) / ih)
        guard k > 0 else { return }
        let pic = CGRect(x: area.midX - iw * k / 2, y: area.minY, width: iw * k, height: ih * k)
        let panel = pic.insetBy(dx: -6, dy: -6).union(CGRect(x: pic.minX - 6, y: pic.maxY, width: pic.width + 12, height: labelH + 4))
        ctx.setFillColor(CGColor(gray: 0.08, alpha: 0.92))
        ctx.addPath(CGPath(roundedRect: panel, cornerWidth: 8, cornerHeight: 8, transform: nil))
        ctx.fillPath()
        ctx.interpolationQuality = .high
        ctx.draw(img, in: pic)
        ("即時預覽 · Enter 完成" as NSString).draw(at: CGPoint(x: pic.minX, y: pic.maxY + 5), withAttributes: [
            .font: NSFont.systemFont(ofSize: 11, weight: .medium),
            .foregroundColor: NSColor(white: 0.85, alpha: 1),
        ])
    }

    /// 八個控制點：位置與它控制哪幾條邊（左、右、下、上）
    private func handles(_ f: CGRect) -> [(CGPoint, Bool, Bool, Bool, Bool)] {
        var list: [(CGPoint, Bool, Bool, Bool, Bool)] = [
            (CGPoint(x: f.minX, y: f.minY), true, false, true, false),
            (CGPoint(x: f.maxX, y: f.minY), false, true, true, false),
            (CGPoint(x: f.minX, y: f.maxY), true, false, false, true),
            (CGPoint(x: f.maxX, y: f.maxY), false, true, false, true),
        ]
        if model.ratio == .free {
            list += [
                (CGPoint(x: f.midX, y: f.minY), false, false, true, false),
                (CGPoint(x: f.midX, y: f.maxY), false, false, false, true),
                (CGPoint(x: f.minX, y: f.midY), true, false, false, false),
                (CGPoint(x: f.maxX, y: f.midY), false, true, false, false),
            ]
        }
        return list
    }

    /// 由使用者畫的線算出要再旋轉幾度（順時針為正），讓線變成水平或垂直
    static func correction(_ s: CGPoint, _ e: CGPoint) -> Double? {
        let dx = e.x - s.x, dy = e.y - s.y
        guard hypot(dx, dy) > 10 else { return nil }
        var a = atan2(dy, dx) * 180 / .pi      // 逆時針角度
        if a > 90 { a -= 180 }
        if a <= -90 { a += 180 }
        if a > 45 { a -= 90 } else if a < -45 { a += 90 }
        return a
    }

    private func cancelDrag() -> Bool {
        guard drag != nil else { return false }
        if case let .corner(_, start) = drag { model.setQuad(start) }
        else if let c = dragStartCrop { model.setCrop(c) }
        drag = nil
        dragStartCrop = nil
        needsDisplay = true
        return true
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        guard model.url != nil, let (sz, _) = layoutInfo() else { return }
        let p = convert(event.locationInWindow, from: nil)
        if perspectiveMode {
            let pts = quadPoints(sz)
            let near = pts.indices.min { hypot(pts[$0].x - p.x, pts[$0].y - p.y) < hypot(pts[$1].x - p.x, pts[$1].y - p.y) }!
            if hypot(pts[near].x - p.x, pts[near].y - p.y) <= 24 {
                model.newStep()
                drag = .corner(near, start: model.page.quad)
            }
            return
        }
        if model.tool == .straighten {
            drag = .line(p, p)
            return
        }
        let i = model.pageIndex
        let crop = model.effectiveCrop(i)
        let frame = toView(crop)
        model.newStep()
        dragStartCrop = model.page.crop
        if let h = handles(frame).first(where: { hypot($0.0.x - p.x, $0.0.y - p.y) <= 10 }) {
            drag = .resize(start: crop, l: h.1, r: h.2, b: h.3, t: h.4)
        } else if frame.contains(p) {
            drag = .move(start: crop, from: toPage(p))
        } else {
            let q = toPage(p)
            if model.isValid(CGRect(origin: q, size: .zero), i) { drag = .create(anchor: q) } else { drag = nil }
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let d = drag else { return }
        let p = convert(event.locationInWindow, from: nil)
        let q = toPage(p)
        let i = model.pageIndex
        let minSize = 12 / scale
        let ratio = model.state.pages.indices.contains(i) ? model.ratio.value(for: model.size(i)) : nil
        let valid: (CGRect) -> Bool = { [unowned self] in self.model.isValid($0, i) }

        /// 從固定角 anchor 拉到 q 的矩形（套用比例與最小尺寸）
        func rect(anchor: CGPoint, to q: CGPoint) -> CGRect {
            var w = max(abs(q.x - anchor.x), minSize), h = max(abs(q.y - anchor.y), minSize)
            if let r = ratio { if w / h > r { h = w / r } else { w = h * r } }
            let x = q.x >= anchor.x ? anchor.x : anchor.x - w
            let y = q.y >= anchor.y ? anchor.y : anchor.y - h
            return CGRect(x: x, y: y, width: w, height: h)
        }

        switch d {
        case .corner(let k, _):
            guard let (sz, _) = layoutInfo() else { return }
            let r = imageRect(sz)
            var q = quad
            q[k] = CGPoint(x: min(max((p.x - r.minX) / r.width, 0), 1), y: min(max((p.y - r.minY) / r.height, 0), 1))
            model.setQuad(q)
        case .line(let s, _):
            drag = .line(s, p)
        case let .move(start, from):
            let cand = start.offsetBy(dx: q.x - from.x, dy: q.y - from.y)
            model.setCrop(Geo.constrain(from: start, to: cand, valid))
        case let .resize(start, l, r, b, t):
            var cand: CGRect
            if (l || r) && (b || t) && ratio != nil || ((l || r) && (b || t)) {
                let anchor = CGPoint(x: l ? start.maxX : start.minX, y: b ? start.maxY : start.minY)
                cand = rect(anchor: anchor, to: q)
            } else {
                var x0 = start.minX, x1 = start.maxX, y0 = start.minY, y1 = start.maxY
                if l { x0 = min(q.x, x1 - minSize) }
                if r { x1 = max(q.x, x0 + minSize) }
                if b { y0 = min(q.y, y1 - minSize) }
                if t { y1 = max(q.y, y0 + minSize) }
                cand = CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
            }
            model.setCrop(Geo.constrain(from: start, to: cand, valid))
        case .create(let anchor):
            let cand = rect(anchor: anchor, to: q)
            let r = Geo.constrain(from: CGRect(origin: anchor, size: .zero), to: cand, valid)
            if r.width >= minSize / 2 && r.height >= minSize / 2 { model.setCrop(r) }
        }
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        if case let .line(s, e) = drag, let d = Self.correction(s, e) {
            model.straighten(by: d)
        }
        if drag != nil, model.tool != .straighten { model.newStep() }
        drag = nil
        dragStartCrop = nil
        needsDisplay = true
    }

    override func rotate(with event: NSEvent) {
        model.angle -= Double(event.rotation)   // 觸控板雙指旋轉，rotation 以逆時針為正
    }

    override func resetCursorRects() {
        if model?.tool == .crop { addCursorRect(bounds, cursor: .crosshair) }
        if model?.tool == .perspective { addCursorRect(bounds, cursor: .pointingHand) }
    }

    private func fileURLs(_ info: NSDraggingInfo) -> [URL] {
        (info.draggingPasteboard.readObjects(forClasses: [NSURL.self],
                                             options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
    }
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        fileURLs(sender).isEmpty ? [] : .copy
    }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let urls = fileURLs(sender)
        guard !urls.isEmpty else { return false }
        model.onDrop?(urls)
        return true
    }
}

struct Canvas: NSViewRepresentable {
    @ObservedObject var model: Model

    func makeNSView(context: Context) -> CanvasView {
        let v = CanvasView(frame: .zero)
        v.model = model
        DispatchQueue.main.async { v.window?.makeFirstResponder(v) }
        return v
    }

    func updateNSView(_ v: CanvasView, context: Context) {
        v.needsDisplay = true
        v.window?.invalidateCursorRects(for: v)
    }
}

// MARK: - 介面

struct ContentView: View {
    @ObservedObject var model: Model
    @State private var showHelp = false

    private var hint: String {
        switch model.tool {
        case .straighten: return "沿應該水平／垂直的線拖一條線即可拉直 · ←→ 微調 0.1°（⇧ 1°）· Esc 還原 · R／C／P 切換工具"
        case .crop: return "拖曳控制點調整 · 框內拖曳移動 · 框外拖曳重畫 · Esc 還原 · R／C／P 切換工具"
        case .perspective: return "拖曳四個角對齊文件邊緣，旁邊即時預覽結果 · Enter 完成 · Esc 還原 · R／C／P 切換工具"
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            ZStack(alignment: .topTrailing) {
                Canvas(model: model)
                if model.url == nil {
                    VStack(spacing: 12) {
                        Image(systemName: "photo.on.rectangle.angled").font(.system(size: 48))
                        Text("把圖片或 PDF 拖進來，或按 ⌘O 開啟（可一次開多個）")
                    }
                    .foregroundStyle(.secondary)
                    .allowsHitTesting(false)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                Button { showHelp.toggle() } label: {
                    Image(systemName: "info.circle")
                        .font(.system(size: 18, weight: .medium))
                        .foregroundStyle(.white.opacity(0.85))
                        .padding(8)
                        .background(.black.opacity(0.35), in: Circle())
                }
                .buttonStyle(.plain)
                .help("功能提示")
                .padding(12)
                .popover(isPresented: $showHelp, arrowEdge: .bottom) { HelpView() }
            }
            Divider()
            VStack(spacing: 8) {
                HStack(spacing: 12) {
                    Picker("", selection: $model.tool) {
                        Label("拉直", systemImage: "level").tag(Tool.straighten)
                        Label("裁切", systemImage: "crop").tag(Tool.crop)
                        Label("四角校正", systemImage: "perspective").tag(Tool.perspective)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 290)
                    Button { model.smart(all: false) } label: {
                        Label("智慧模式", systemImage: "sparkles")
                    }
                    .help("自動偵測邊緣、四角校正、拉直並選擇增強模式（⌘E）")
                    .disabled(model.busy)
                    if model.pageCount > 1 {
                        Button("全部頁") { model.smart(all: true) }
                            .help("對所有頁執行智慧模式（⌥⌘E）")
                            .disabled(model.busy)
                    }
                    Text("角度")
                    Slider(value: $model.angle, in: -45...45)
                    TextField("", value: $model.angle, format: .number.precision(.fractionLength(0...2)))
                        .frame(width: 64)
                        .multilineTextAlignment(.trailing)
                    Text("°")
                    Button("歸零") { model.newStep(); model.angle = 0; model.newStep() }
                }
                HStack(spacing: 14) {
                    if model.tool == .crop {
                        Picker("比例", selection: Binding(get: { model.ratio }, set: { model.setRatio($0) })) {
                            ForEach(CropRatio.allCases) { Text($0.rawValue).tag($0) }
                        }
                        .frame(width: 150)
                        Button("重設裁切") { model.resetCrop() }
                    }
                    if model.tool == .perspective {
                        Button("自動偵測文件邊緣") { model.autoDetect() }
                        Button("重設四角") { model.resetQuad() }
                            .disabled(model.page.quad == nil)
                        Button("完成") { model.tool = .straighten }
                            .keyboardShortcut(.defaultAction)
                    }
                    Toggle("去除空白角", isOn: $model.autoCrop)
                    Toggle("格線", isOn: $model.showGrid)
                    Spacer()
                    Picker("輸出", selection: $model.paper) {
                        ForEach(Paper.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .frame(width: 150)
                    .help("把結果等比縮放置中放到 A4 紙上，其餘補白")
                    Picker("掃描增強", selection: $model.enhance) {
                        ForEach(Enhance.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .frame(width: 230)
                }
                HStack(spacing: 10) {
                    if model.pageCount > 1 {
                        Button { model.prevPage() } label: { Image(systemName: "chevron.left") }
                            .disabled(model.pageIndex == 0)
                        Text("第 \(model.pageIndex + 1) / \(model.pageCount) 頁").monospacedDigit()
                        Button { model.nextPage() } label: { Image(systemName: "chevron.right") }
                            .disabled(model.pageIndex >= model.pageCount - 1)
                        Button("套用到所有頁") { model.applyToAll() }
                        Divider().frame(height: 16)
                    }
                    if model.busy { ProgressView().controlSize(.small) }
                    Text(model.status ?? hint)
                        .font(.caption)
                        .foregroundStyle(model.status == nil ? Color.secondary : Color.accentColor)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer()
                    Button("還原") { model.revert() }
                        .disabled(!model.isDirty)
                    Button("另存新檔…") { model.saveAs() }
                    Button("儲存") { model.save() }
                        .buttonStyle(.borderedProminent)
                        .disabled(!model.canOverwrite)
                }
            }
            .padding(10)
            .disabled(model.url == nil)
        }
    }
}

// MARK: - 說明

enum AppInfo {
    static let name = "拉直"
    static let github = URL(string: "https://github.com/butyroger/Straighten")!
    static var version: String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "dev"
    }
}

struct HelpView: View {
    private struct Item: Identifiable {
        let id = UUID()
        let key: String
        let text: String
    }

    private func section(_ title: String, _ icon: String, _ items: [Item]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(title, systemImage: icon).font(.headline)
            ForEach(items) { it in
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text(it.key)
                        .font(.system(.callout, design: .rounded).weight(.semibold))
                        .frame(width: 108, alignment: .trailing)
                        .foregroundStyle(.secondary)
                    Text(it.text).font(.callout).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Text("拉直 \(AppInfo.version) 使用說明").font(.title2.bold())
                Text("任意角度拉直、裁切、四角校正與掃描增強，支援圖片與 PDF。所有調整都即時預覽，確認後再儲存。")
                    .font(.callout).foregroundStyle(.secondary)

                section("拉直（R）", "level", [
                    Item(key: "拖一條線", text: "沿著應該水平或垂直的東西拖一條線，放開即自動轉正"),
                    Item(key: "滑桿／輸入", text: "±45° 滑桿，或直接輸入任意角度（順時針為正）"),
                    Item(key: "← →", text: "微調 0.1°，按住 ⇧ 每次 1°"),
                    Item(key: "觸控板", text: "雙指旋轉"),
                ])
                section("裁切（C）", "crop", [
                    Item(key: "控制點", text: "拖曳四角與四邊調整範圍"),
                    Item(key: "框內／框外", text: "框內拖曳移動，框外拖曳重畫"),
                    Item(key: "比例", text: "自由、原始、1:1、4:3、3:2、16:9、A4"),
                    Item(key: "去除空白角", text: "旋轉後不留空白角，裁切框也不會超出圖片"),
                ])
                section("輸出紙張", "doc", [
                    Item(key: "A4 直式／橫式", text: "結果等比縮放置中放到 A4 上，其餘補白，畫面上藍色虛線是紙張範圍"),
                    Item(key: "PDF", text: "每頁都變成 A4（210×297 mm），只旋轉、裁切時仍維持向量"),
                    Item(key: "圖片", text: "不縮小內容，只往外補白成 A4 比例，並設定解析度讓列印剛好 A4"),
                ])
                section("四角校正（P）", "perspective", [
                    Item(key: "拖四個角", text: "對齊文件邊緣，拍歪的四邊形會攤平成長方形"),
                    Item(key: "⌘D", text: "自動偵測文件邊緣"),
                    Item(key: "放大鏡", text: "拖角時右上角顯示 4 倍放大，方便對準"),
                    Item(key: "即時預覽", text: "旁邊小窗即時顯示結果，Enter 完成"),
                ])
                section("智慧模式（⌘E）", "sparkles", [
                    Item(key: "一鍵處理", text: "自動偵測文件邊緣並四角校正、依文字行自動拉直（照片改用地平線）、自動選擇增強模式"),
                    Item(key: "多頁 PDF", text: "「全部頁」或 ⌥⌘E 一次處理所有頁"),
                    Item(key: "不滿意", text: "⌘Z 或 Esc 復原，或切到各工具微調"),
                ])
                section("掃描增強", "wand.and.stars", [
                    Item(key: "自動增強", text: "系統自動調整，適合一般照片"),
                    Item(key: "文件（彩色）", text: "去陰影、底色變白、字變黑，保留印章等顏色"),
                    Item(key: "文件（灰階）", text: "同上，轉成灰階"),
                    Item(key: "黑白", text: "純黑白，最適合純文字文件"),
                ])
                section("快捷鍵", "keyboard", [
                    Item(key: "Esc", text: "目前這頁回到原始狀態（可再 ⌘Z 救回）"),
                    Item(key: "⌘Z／⇧⌘Z", text: "逐步還原／重做"),
                    Item(key: "↑ ↓", text: "PDF 換頁"),
                    Item(key: "G", text: "顯示／隱藏格線"),
                    Item(key: "⌘S／⇧⌘S", text: "儲存（覆蓋原檔）／另存新檔"),
                ])
                section("注意", "exclamationmark.triangle", [
                    Item(key: "PDF", text: "只旋轉、裁切時維持向量，文字可選取；用了四角校正或掃描增強的頁面會以 300 dpi 轉成圖片"),
                    Item(key: "大色塊", text: "文件模式下，超過頁面約四分之一的深色照片或色塊可能變淡，請改用自動增強"),
                    Item(key: "EXIF", text: "圖片的拍攝資訊會保留；JPEG 以 95% 品質重新壓縮"),
                ])
                Link("GitHub 專案網頁", destination: AppInfo.github).font(.callout)
            }
            .padding(22)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(width: 560, height: 620)
    }
}

// MARK: - 視窗

@MainActor
final class DocWindowController: NSWindowController, NSWindowDelegate {
    let model = Model()
    private let undo = UndoManager()
    private var cancellable: AnyCancellable?
    private var forceClose = false

    init() {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 800),
                         styleMask: [.titled, .closable, .miniaturizable, .resizable],
                         backing: .buffered, defer: false)
        w.contentMinSize = NSSize(width: 900, height: 600)
        w.tabbingIdentifier = "Straighten"
        w.isReleasedWhenClosed = false
        super.init(window: w)
        w.contentView = NSHostingView(rootView: ContentView(model: model))
        w.setContentSize(NSSize(width: 1100, height: 800))
        w.delegate = self
        model.undoManager = undo
        model.onDrop = { [weak self] urls in
            guard let self else { return }
            var rest = urls
            if self.model.url == nil, let first = rest.first, self.model.load(first) { rest.removeFirst() }
            AppDelegate.shared.open(rest)
        }
        cancellable = model.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.syncWindow() }
        syncWindow()
    }
    required init?(coder: NSCoder) { fatalError() }

    private func syncWindow() {
        guard let w = window else { return }
        w.title = model.url?.lastPathComponent ?? "拉直"
        w.representedURL = model.url
        w.subtitle = model.isDirty ? "已編輯" : ""
        w.isDocumentEdited = model.isDirty
    }

    func windowWillReturnUndoManager(_ window: NSWindow) -> UndoManager? { undo }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if forceClose || !model.isDirty { return true }
        let a = Self.savePrompt(model)
        a.beginSheetModal(for: sender) { [weak self] r in
            guard let self else { return }
            if Self.handle(r, self.model) {
                self.forceClose = true
                self.window?.close()
            }
        }
        return false
    }

    func windowWillClose(_ notification: Notification) {
        AppDelegate.shared.closed(self)
    }

    static func savePrompt(_ m: Model) -> NSAlert {
        let a = NSAlert()
        a.messageText = "要儲存對「\(m.url?.lastPathComponent ?? "未命名")」的修改嗎？"
        a.informativeText = "如果不儲存，修改將會遺失。"
        a.addButton(withTitle: "儲存")
        a.addButton(withTitle: "取消")
        a.addButton(withTitle: "不儲存")
        return a
    }

    /// 回傳 true 表示可以繼續關閉
    static func handle(_ r: NSApplication.ModalResponse, _ m: Model) -> Bool {
        switch r {
        case .alertFirstButtonReturn: return m.save(confirm: false)
        case .alertThirdButtonReturn: return true
        default: return false
        }
    }

    // MARK: 鍵盤

    func handleKey(_ e: NSEvent) -> Bool {
        guard model.url != nil else { return false }
        let mods = e.modifierFlags.intersection([.command, .control, .option])
        guard mods.isEmpty else { return false }
        let step = e.modifierFlags.contains(.shift) ? 1.0 : 0.1
        switch e.keyCode {
        case 123: model.angle -= step; return true                // ←
        case 124: model.angle += step; return true                // →
        case 126, 116: model.prevPage(); return true              // ↑ / Page Up
        case 125, 121: model.nextPage(); return true              // ↓ / Page Down
        case 36, 76:                                              // Enter：完成四角校正
            if model.tool == .perspective { model.tool = .straighten; return true }
            return false
        case 53:                                                  // Esc
            if model.onCancelDrag?() != true { model.revert() }
            return true
        default: break
        }
        switch e.charactersIgnoringModifiers?.lowercased() {
        case "r": model.tool = .straighten; return true
        case "c": model.tool = .crop; return true
        case "p": model.tool = .perspective; return true
        case "g": model.showGrid.toggle(); return true
        default: return false
        }
    }

    // MARK: 選單動作

    @objc func saveDocument(_ sender: Any?) { model.save() }
    @objc func saveDocumentAs(_ sender: Any?) { model.saveAs() }
    @objc func revertToOriginal(_ sender: Any?) { model.revert() }
    @objc func selectStraightenTool(_ sender: Any?) { model.tool = .straighten }
    @objc func selectCropTool(_ sender: Any?) { model.tool = .crop }
    @objc func selectPerspectiveTool(_ sender: Any?) { model.tool = .perspective }
    @objc func autoDetect(_ sender: Any?) { model.tool = .perspective; model.autoDetect() }
    @objc func smartPage(_ sender: Any?) { model.smart(all: false) }
    @objc func smartAll(_ sender: Any?) { model.smart(all: true) }
    @objc func toggleGrid(_ sender: Any?) { model.showGrid.toggle() }
    @objc func previousPage(_ sender: Any?) { model.prevPage() }
    @objc func nextPage(_ sender: Any?) { model.nextPage() }

    @objc func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(saveDocument(_:)): return model.canOverwrite
        case #selector(revertToOriginal(_:)): return model.isDirty
        case #selector(selectStraightenTool(_:)):
            item.state = model.tool == .straighten ? .on : .off
            return model.url != nil
        case #selector(selectCropTool(_:)):
            item.state = model.tool == .crop ? .on : .off
            return model.url != nil
        case #selector(selectPerspectiveTool(_:)):
            item.state = model.tool == .perspective ? .on : .off
            return model.url != nil
        case #selector(toggleGrid(_:)):
            item.state = model.showGrid ? .on : .off
            return true
        case #selector(smartPage(_:)): return model.url != nil && !model.busy
        case #selector(smartAll(_:)): return model.pageCount > 1 && !model.busy
        case #selector(previousPage(_:)): return model.pageIndex > 0
        case #selector(nextPage(_:)): return model.pageIndex < model.pageCount - 1
        default: return model.url != nil
        }
    }
}

// MARK: - App

/// macOS 14 起改用 NSApp.activate()；舊系統用 activate(ignoringOtherApps:)
@MainActor func activateApp() {
    if #available(macOS 14, *) { NSApp.activate() } else { NSApp.activate(ignoringOtherApps: true) }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    static var shared: AppDelegate!
    private var controllers: [DocWindowController] = []
    private var monitor: Any?

    func applicationWillFinishLaunching(_ notification: Notification) {
        NSApp.mainMenu = buildMenu()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { e in
            nonisolated(unsafe) let ev = e
            let handled = MainActor.assumeIsolated { () -> Bool in
                guard NSApp.modalWindow == nil,
                      let w = NSApp.keyWindow, w.attachedSheet == nil,
                      let c = w.delegate as? DocWindowController,
                      !(w.firstResponder is NSText) else { return false }
                return c.handleKey(ev)
            }
            return handled ? nil : e
        }
        if controllers.isEmpty { newController().showWindow(nil) }
        activateApp()
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        open(urls)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { newController().showWindow(nil) }
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        for c in controllers where c.model.isDirty {
            c.window?.makeKeyAndOrderFront(nil)
            let r = DocWindowController.savePrompt(c.model).runModal()
            if !DocWindowController.handle(r, c.model) { return .terminateCancel }
        }
        return .terminateNow
    }

    func open(_ urls: [URL]) {
        for u in urls {
            let std = u.standardizedFileURL
            if let c = controllers.first(where: { $0.model.url?.standardizedFileURL == std }) {
                c.showWindow(nil)
                continue
            }
            let empty = controllers.first { $0.model.url == nil }
            let c = empty ?? newController()
            if c.model.load(u) {
                c.showWindow(nil)
            } else if empty == nil {
                c.close()
            }
        }
    }

    @discardableResult
    private func newController() -> DocWindowController {
        let c = DocWindowController()
        if let w = c.window {
            if let ref = (NSApp.keyWindow ?? controllers.last?.window) {
                let tl = NSPoint(x: ref.frame.minX, y: ref.frame.maxY)
                w.setFrameTopLeftPoint(w.cascadeTopLeft(from: tl))
            } else {
                w.center()
            }
        }
        controllers.append(c)
        return c
    }

    func closed(_ c: DocWindowController) {
        controllers.removeAll { $0 === c }
    }

    private var helpWindow: NSWindow?

    @objc func showHelpWindow(_ sender: Any?) {
        if helpWindow == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 620),
                             styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
            w.title = "拉直使用說明"
            w.isReleasedWhenClosed = false
            w.contentView = NSHostingView(rootView: HelpView())
            w.center()
            helpWindow = w
        }
        helpWindow?.makeKeyAndOrderFront(nil)
    }

    @objc func showAbout(_ sender: Any?) {
        let credits = NSMutableAttributedString(
            string: "任意角度拉直、裁切、四角校正與掃描增強，支援圖片與 PDF。\n\n",
            attributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.labelColor])
        credits.append(NSAttributedString(string: AppInfo.github.absoluteString, attributes: [
            .font: NSFont.systemFont(ofSize: 11), .link: AppInfo.github,
        ]))
        let center = NSMutableParagraphStyle()
        center.alignment = .center
        credits.addAttribute(.paragraphStyle, value: center, range: NSRange(location: 0, length: credits.length))
        NSApp.orderFrontStandardAboutPanel(options: [
            .applicationName: AppInfo.name,
            .applicationVersion: AppInfo.version,
            .version: "",
            .credits: credits,
            NSApplication.AboutPanelOptionKey(rawValue: "Copyright"): "© 2026 butyroger · MIT License",
        ])
        activateApp()
    }

    @objc func openGitHub(_ sender: Any?) { NSWorkspace.shared.open(AppInfo.github) }

    @objc func openDocument(_ sender: Any?) {
        let p = NSOpenPanel()
        p.allowedContentTypes = [.image, .pdf]
        p.allowsMultipleSelection = true
        if p.runModal() == .OK { open(p.urls) }
    }

    private func buildMenu() -> NSMenu {
        let main = NSMenu()
        func add(_ title: String, _ items: [NSMenuItem]) -> NSMenu {
            let m = NSMenu(title: title)
            items.forEach(m.addItem)
            let top = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            top.submenu = m
            main.addItem(top)
            return m
        }
        func item(_ t: String, _ a: Selector?, _ k: String = "", _ mods: NSEvent.ModifierFlags = .command) -> NSMenuItem {
            let i = NSMenuItem(title: t, action: a, keyEquivalent: k)
            i.keyEquivalentModifierMask = mods
            return i
        }
        _ = add("拉直", [
            item("關於拉直", #selector(AppDelegate.showAbout(_:))),
            .separator(),
            item("隱藏拉直", #selector(NSApplication.hide(_:)), "h"),
            item("隱藏其他", #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option]),
            item("顯示全部", #selector(NSApplication.unhideAllApplications(_:))),
            .separator(),
            item("結束拉直", #selector(NSApplication.terminate(_:)), "q"),
        ])
        _ = add("檔案", [
            item("開啟…", #selector(AppDelegate.openDocument(_:)), "o"),
            .separator(),
            item("關閉", #selector(NSWindow.performClose(_:)), "w"),
            item("儲存", #selector(DocWindowController.saveDocument(_:)), "s"),
            item("另存新檔…", #selector(DocWindowController.saveDocumentAs(_:)), "s", [.command, .shift]),
        ])
        _ = add("編輯", [
            item("還原", Selector(("undo:")), "z"),
            item("重做", Selector(("redo:")), "z", [.command, .shift]),
            .separator(),
            item("回到原始狀態（Esc）", #selector(DocWindowController.revertToOriginal(_:))),
            .separator(),
            item("剪下", #selector(NSText.cut(_:)), "x"),
            item("拷貝", #selector(NSText.copy(_:)), "c"),
            item("貼上", #selector(NSText.paste(_:)), "v"),
            item("全選", #selector(NSText.selectAll(_:)), "a"),
        ])
        _ = add("智慧", [
            item("智慧模式", #selector(DocWindowController.smartPage(_:)), "e"),
            item("智慧模式（所有頁）", #selector(DocWindowController.smartAll(_:)), "e", [.command, .option]),
            .separator(),
            item("自動偵測文件邊緣", #selector(DocWindowController.autoDetect(_:)), "d"),
        ])
        _ = add("顯示", [
            item("拉直工具（R）", #selector(DocWindowController.selectStraightenTool(_:))),
            item("裁切工具（C）", #selector(DocWindowController.selectCropTool(_:))),
            item("四角校正工具（P）", #selector(DocWindowController.selectPerspectiveTool(_:))),
            item("格線（G）", #selector(DocWindowController.toggleGrid(_:))),
            .separator(),
            item("上一頁", #selector(DocWindowController.previousPage(_:))),
            item("下一頁", #selector(DocWindowController.nextPage(_:))),
        ])
        let win = add("視窗", [
            item("最小化", #selector(NSWindow.performMiniaturize(_:)), "m"),
            item("縮放", #selector(NSWindow.performZoom(_:))),
            .separator(),
            item("全部移到最前", #selector(NSApplication.arrangeInFront(_:))),
        ])
        NSApp.windowsMenu = win
        let help = add("說明", [
            item("拉直使用說明", #selector(AppDelegate.showHelpWindow(_:)), "?"),
            item("GitHub 專案網頁", #selector(AppDelegate.openGitHub(_:))),
        ])
        NSApp.helpMenu = help
        return main
    }
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    AppDelegate.shared = delegate
    app.delegate = delegate
    app.run()
}
