// Draws the app icon: a screen seen up close, with a glow coming toward you.
import AppKit

let catalog = URL(fileURLWithPath: CommandLine.arguments[1])
let icon = catalog.appending(path: "AppIcon.appiconset")
try FileManager.default.createDirectory(at: icon, withIntermediateDirectories: true)

let size = 1024
let space = CGColorSpace(name: CGColorSpace.sRGB)!
let context = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                        bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
func color(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> CGColor { CGColor(colorSpace: space, components: [r, g, b, a])! }
func gradient(_ colors: [CGColor]) -> CGGradient { CGGradient(colorsSpace: space, colors: colors as CFArray, locations: nil)! }

let middle = CGPoint(x: 512, y: 512)
context.drawLinearGradient(gradient([color(0.09, 0.10, 0.17), color(0.02, 0.02, 0.05)]),
                           start: CGPoint(x: 0, y: 1024), end: .zero, options: [])
context.drawRadialGradient(gradient([color(0.96, 0.70, 0.30, 0.55), color(0.96, 0.70, 0.30, 0)]),
                           startCenter: middle, startRadius: 0, endCenter: middle, endRadius: 560, options: [])
for (scale, alpha) in [(1.0, 0.18), (0.76, 0.42), (0.53, 1.0)] as [(CGFloat, CGFloat)] {
    let width = 820 * scale, height = 500 * scale
    let frame = CGRect(x: 512 - width / 2, y: 512 - height / 2, width: width, height: height)
    context.addPath(CGPath(roundedRect: frame, cornerWidth: 90 * scale, cornerHeight: 90 * scale, transform: nil))
    context.setFillColor(color(0.98, 0.80, 0.45, alpha))
    context.fillPath()
}
let mark = CGMutablePath()
mark.addLines(between: [CGPoint(x: 470, y: 435), CGPoint(x: 470, y: 589), CGPoint(x: 596, y: 512)])
mark.closeSubpath()
context.addPath(mark)
context.setFillColor(color(0.07, 0.08, 0.13))
context.setStrokeColor(color(0.07, 0.08, 0.13))
context.setLineWidth(26)
context.setLineJoin(.round)
context.drawPath(using: .fillStroke)

let png = NSBitmapImageRep(cgImage: context.makeImage()!).representation(using: .png, properties: [:])!
try png.write(to: icon.appending(path: "icon.png"))
let info = #""info":{"author":"xcode","version":1}"#
try "{\(info)}".write(to: catalog.appending(path: "Contents.json"), atomically: true, encoding: .utf8)
try #"{"images":[{"filename":"icon.png","idiom":"universal","platform":"ios","size":"1024x1024"}],\#(info)}"#
    .write(to: icon.appending(path: "Contents.json"), atomically: true, encoding: .utf8)
