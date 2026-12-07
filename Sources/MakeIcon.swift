// 產生 App 圖示：swift MakeIcon.swift <輸出.png>
import AppKit

let size = 1024.0
let img = NSImage(size: NSSize(width: size, height: size))
img.lockFocus()
let ctx = NSGraphicsContext.current!.cgContext

let bg = NSBezierPath(roundedRect: NSRect(x: 100, y: 100, width: 824, height: 824), xRadius: 185, yRadius: 185)
NSGradient(starting: NSColor(calibratedRed: 0.18, green: 0.52, blue: 0.98, alpha: 1),
           ending: NSColor(calibratedRed: 0.10, green: 0.28, blue: 0.72, alpha: 1))!.draw(in: bg, angle: -90)

// 傾斜的相片
ctx.saveGState()
ctx.translateBy(x: 512, y: 520)
ctx.rotate(by: 0.21)
let photo = CGRect(x: -270, y: -190, width: 540, height: 380)
ctx.setShadow(offset: CGSize(width: 0, height: -10), blur: 30, color: NSColor(white: 0, alpha: 0.35).cgColor)
ctx.setFillColor(NSColor.white.cgColor)
ctx.fill(photo)
ctx.setShadow(offset: .zero, blur: 0)
let inner = photo.insetBy(dx: 26, dy: 26)
ctx.setFillColor(NSColor(calibratedRed: 0.62, green: 0.82, blue: 0.98, alpha: 1).cgColor)
ctx.fill(inner)
ctx.setFillColor(NSColor(calibratedRed: 0.24, green: 0.62, blue: 0.36, alpha: 1).cgColor)
ctx.move(to: CGPoint(x: inner.minX, y: inner.minY))
ctx.addLine(to: CGPoint(x: inner.minX + 150, y: inner.minY + 170))
ctx.addLine(to: CGPoint(x: inner.minX + 270, y: inner.minY + 80))
ctx.addLine(to: CGPoint(x: inner.minX + 380, y: inner.minY + 210))
ctx.addLine(to: CGPoint(x: inner.maxX, y: inner.minY + 90))
ctx.addLine(to: CGPoint(x: inner.maxX, y: inner.minY))
ctx.fillPath()
ctx.setFillColor(NSColor(calibratedRed: 1, green: 0.85, blue: 0.3, alpha: 1).cgColor)
ctx.fillEllipse(in: CGRect(x: inner.maxX - 120, y: inner.maxY - 110, width: 70, height: 70))
ctx.restoreGState()

// 水平參考線
ctx.setStrokeColor(NSColor.systemYellow.cgColor)
ctx.setLineWidth(16)
ctx.setLineCap(.round)
ctx.setLineDash(phase: 0, lengths: [44, 30])
ctx.move(to: CGPoint(x: 200, y: 520))
ctx.addLine(to: CGPoint(x: 824, y: 520))
ctx.strokePath()

img.unlockFocus()
let rep = NSBitmapImageRep(data: img.tiffRepresentation!)!
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
