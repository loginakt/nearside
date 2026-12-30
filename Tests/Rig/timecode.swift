// Measures the whole delay from the PC's screen to the streaming app's picture, without asking the app.
//
//   timecode show            Draws the time as a row of black and white squares, at the top of this Mac's screen,
//                            above a moving picture that is about as hard to compress as a busy game.
//   timecode watch <seconds> Records the same screen, and finds that row and the app's smaller copy of it in every picture.
//                            The copy shows an earlier time. The difference is the delay.
import AppKit
import ScreenCaptureKit

let bits = 20
let columns = bits + 3  // Magenta, the time, a check square, magenta.

func gray(_ value: Int) -> Int { value ^ (value >> 1) }
func plain(_ gray: Int) -> Int {
    var value = gray, shift = 1
    while shift < bits { value ^= value >> shift; shift <<= 1 }
    return value
}

// MARK: Showing

final class CodeView: NSView {
    private let start = CACurrentMediaTime()
    private var link: CADisplayLink?

    override func viewDidMoveToWindow() {
        link = displayLink(target: self, selector: #selector(tick))
        link?.add(to: .main, forMode: .common)
    }

    @objc private func tick() { needsDisplay = true }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let time = Int((CACurrentMediaTime() - start) * 1000) & ((1 << bits) - 1)
        let code = gray(time)
        let cell = bounds.width / CGFloat(columns)
        let magenta = CGColor(srgbRed: 1, green: 0, blue: 1, alpha: 1)
        for column in 0..<columns {
            let color: CGColor
            switch column {
            case 0, columns - 1: color = magenta
            case columns - 2: color = code.nonzeroBitCount % 2 == 1 ? .white : .black
            default: color = code >> (bits - column) & 1 == 1 ? .white : .black
            }
            context.setFillColor(color)
            context.fill(CGRect(x: CGFloat(column) * cell, y: 0, width: cell + 1, height: bounds.height))
        }
    }
}

/// Two layers of random blocks sliding over each other. One alone would compress to almost nothing.
@MainActor func showMotion(on screen: CGRect) {
    let window = NSWindow(contentRect: screen, styleMask: .borderless, backing: .buffered, defer: false)
    window.level = NSWindow.Level(Int(CGWindowLevelForKey(.desktopWindow)) + 1)
    window.ignoresMouseEvents = true
    let view = NSView(frame: screen)
    view.wantsLayer = true
    window.contentView = view
    for index in 0..<2 {
        let layer = CALayer()
        layer.contents = blocks(width: Int(screen.width) * 2, height: Int(screen.height) * 2, seed: UInt64(index + 1))
        layer.anchorPoint = .zero
        layer.frame = CGRect(x: 0, y: 0, width: screen.width * 2, height: screen.height * 2)
        layer.opacity = index == 0 ? 1 : 0.5
        let slide = CABasicAnimation(keyPath: "position")
        let far = CGPoint(x: -screen.width, y: -screen.height)
        (slide.fromValue, slide.toValue) = index == 0 ? (CGPoint.zero, far) : (CGPoint(x: far.x, y: 0), CGPoint(x: 0, y: far.y))
        slide.duration = 5
        slide.autoreverses = true
        slide.repeatCount = .infinity
        layer.add(slide, forKey: nil)
        view.layer!.addSublayer(layer)
    }
    window.orderFrontRegardless()
}

/// The same blocks every time, large and small, and never magenta.
func blocks(width: Int, height: Int, seed: UInt64) -> CGImage {
    var state = seed
    func next() -> Int {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return Int(state >> 33)
    }
    let sizes = [64, 16, 4]
    var grids: [[Int]] = []
    for size in sizes {
        let count = (width / size + 1) * (height / size + 1) * 3
        grids.append((0..<count).map { _ in next() % 85 })
    }
    var pixels = [UInt8](repeating: 255, count: width * height * 4)
    for y in 0..<height {
        for x in 0..<width {
            var (red, green, blue) = (0, 0, 0)
            for (size, grid) in zip(sizes, grids) {
                let i = ((y / size) * (width / size + 1) + x / size) * 3
                (red, green, blue) = (red + grid[i], green + grid[i + 1], blue + grid[i + 2])
            }
            let i = (y * width + x) * 4
            (pixels[i], pixels[i + 1], pixels[i + 2]) = (UInt8(min(red, 140)), UInt8(green), UInt8(blue))
        }
    }
    return pixels.withUnsafeMutableBytes { bytes in
        CGContext(data: bytes.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!.makeImage()!
    }
}

@MainActor func show() {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let screen = NSScreen.main!.frame
    let height = screen.height * 0.07
    let window = NSWindow(contentRect: CGRect(x: 0, y: screen.maxY - height, width: screen.width, height: height),
                          styleMask: .borderless, backing: .buffered, defer: false)
    window.level = .screenSaver
    window.ignoresMouseEvents = true
    window.contentView = CodeView()
    window.orderFrontRegardless()
    showMotion(on: screen)
    print("showing on a \(Int(screen.width))x\(Int(screen.height)) screen at \(NSScreen.main!.maximumFramesPerSecond) Hz")
    fflush(stdout)
    app.run()
}

// MARK: Watching

struct Picture {
    let width: Int, height: Int, stride: Int
    let bytes: UnsafePointer<UInt8>  // Blue, green, red, unused.

    func isMagenta(_ x: Int, _ y: Int) -> Bool {
        let p = bytes + y * stride + x * 4
        return p[2] > 150 && p[1] < 110 && p[0] > 150
    }

    func brightness(_ x: Int, _ y: Int) -> Int {
        let p = bytes + y * stride + x * 4
        return (Int(p[0]) + Int(p[1]) + Int(p[2])) / 3
    }

    /// Codes on one row of pixels, as (width, time).
    func codes(row y: Int) -> [(width: Int, time: Int)] {
        var marks: [(start: Int, end: Int)] = []
        var x = 0
        while x < width {
            guard isMagenta(x, y) else { x += 1; continue }
            let start = x
            while x < width, isMagenta(x, y) { x += 1 }
            if x - start >= 4 { marks.append((start, x)) }
        }
        var found: [(Int, Int)] = []
        for (left, right) in zip(marks, marks.dropFirst()) {
            let cell = Double(right.start - left.end) / Double(columns - 2)
            // Both end squares should be about as wide as the ones between them.
            guard cell >= 4, abs(Double(left.end - left.start) - cell) < cell * 0.5, abs(Double(right.end - right.start) - cell) < cell * 0.5 else { continue }
            var code = 0, isClear = true
            for column in 0..<(columns - 2) {
                let light = brightness(left.end + Int((Double(column) + 0.5) * cell), y)
                if (95...160).contains(light) { isClear = false }
                code = code << 1 | (light > 127 ? 1 : 0)
            }
            let check = code & 1
            code >>= 1
            if isClear, code.nonzeroBitCount % 2 == check { found.append((right.end - left.start, plain(code))) }
        }
        return found
    }
}

final class Watcher: NSObject, SCStreamOutput, SCStreamDelegate {
    private var originalRows: [Int] = [], copyRows: [Int] = [], copyWidth = 0
    private var lastSearch = 0.0, begin = 0.0
    private var seen = 0, readable = 0, delays: [Int] = []
    private var lastCopy: Int?, lastChange = 0.0
    private var changes = 0, freezes: [(start: Double, length: Double)] = []

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard let buffer = sample.imageBuffer else { return }
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let picture = Picture(width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer), stride: CVPixelBufferGetBytesPerRow(buffer),
                              bytes: UnsafePointer(CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt8.self)))
        let time = CMSampleBufferGetPresentationTimeStamp(sample).seconds
        if begin == 0 { (begin, lastChange) = (time, time) }
        seen += 1
        if originalRows.isEmpty || copyRows.isEmpty, time - lastSearch > 0.25 { search(picture); lastSearch = time }

        guard let now = vote(picture, originalRows, { $0 > self.copyWidth + 8 }) else { return }
        guard let then = vote(picture, copyRows, { abs($0 - self.copyWidth) <= 8 }), now >= then, now - then < 60_000 else {
            if time - lastChange > 1 { copyRows = [] }  // It may have moved.
            return
        }
        readable += 1
        if let last = lastCopy, then != last {
            changes += 1
            if time - lastChange > 0.1 { freezes.append((lastChange - begin, time - lastChange)) }
            lastChange = time
            delays.append(now - then)
        } else if lastCopy == nil {
            lastChange = time
        }
        lastCopy = then
    }

    private func vote(_ picture: Picture, _ rows: [Int], _ fits: (Int) -> Bool) -> Int? {
        var votes: [Int: Int] = [:]
        for y in rows where y < picture.height { for code in picture.codes(row: y) where fits(code.width) { votes[code.time, default: 0] += 1 } }
        guard let best = votes.max(by: { $0.value < $1.value }), best.value * 2 > rows.count else { return nil }
        return best.key
    }

    private func search(_ picture: Picture) {
        var rows: [Int: [Int]] = [:]
        for y in Swift.stride(from: 0, to: picture.height, by: 2) { for code in picture.codes(row: y) { rows[code.width / 8, default: []].append(y) } }
        let widths = rows.filter { $0.value.count >= 3 }.keys.sorted(by: >)
        guard let original = widths.first else { return }
        originalRows = middle(rows[original]!)
        guard let copy = widths.first(where: { $0 < original - 2 }) else { return }
        copyRows = middle(rows[copy]!)
        copyWidth = copy * 8 + 4
    }

    private func middle(_ rows: [Int]) -> [Int] { Array(rows.sorted().dropFirst(rows.count / 4).prefix(max(3, rows.count / 2)).prefix(7)) }

    func report(end: Double) -> String {
        let total = end - begin
        if end - lastChange > 0.1 { freezes.append((lastChange - begin, end - lastChange)) }
        guard !delays.isEmpty else { return "no readable copy in \(seen) pictures (found the original: \(!originalRows.isEmpty))" }
        delays.sort()
        let long = freezes.filter { $0.length > 0.5 }.map { String(format: "%.1f s at %.1f s", $0.length, $0.start) }
        return String(format: "delay %d ms typical, %d to %d ms for most, %d ms worst; %.1f new pictures a second; frozen %.1f%% of the time, longest %.0f ms; %d of %d readable%@",
                      delays[delays.count / 2], delays[delays.count / 10], delays[delays.count * 9 / 10], delays.last!, Double(changes) / total,
                      100 * freezes.reduce(0) { $0 + $1.length } / total, 1000 * (freezes.map(\.length).max() ?? 0), readable, seen,
                      long.isEmpty ? "" : "; long freezes: " + long.joined(separator: ", "))
    }
}

func watch(seconds: Double) async throws {
    let content = try await SCShareableContent.current
    let configuration = SCStreamConfiguration()
    configuration.width = content.displays[0].width
    configuration.height = content.displays[0].height
    configuration.minimumFrameInterval = CMTime(value: 1, timescale: 60)
    configuration.pixelFormat = kCVPixelFormatType_32BGRA
    configuration.showsCursor = false
    let watcher = Watcher()
    let queue = DispatchQueue(label: "watch", qos: .userInteractive)
    let stream = SCStream(filter: SCContentFilter(display: content.displays[0], excludingWindows: []), configuration: configuration, delegate: watcher)
    try stream.addStreamOutput(watcher, type: .screen, sampleHandlerQueue: queue)
    try await stream.startCapture()
    try await Task.sleep(for: .seconds(seconds))
    let end = CMClockGetTime(CMClockGetHostTimeClock()).seconds
    print(queue.sync { watcher.report(end: end) })
    try? await stream.stopCapture()
}

switch CommandLine.arguments.dropFirst().first {
case "show":
    MainActor.assumeIsolated { show() }
case "watch":
    Task {
        do {
            try await watch(seconds: Double(CommandLine.arguments.dropFirst(2).first ?? "") ?? 10)
            exit(0)
        } catch {
            print("couldn't watch the screen: \(error)")
            exit(1)
        }
    }
    dispatchMain()
default:
    print("Usage: timecode show | timecode watch <seconds>")
}
