// Measures the whole delay from the PC's screen to the streaming app's picture, without asking the app.
//
//   timecode show            Draws the time as a row of black and white squares, at the top of this Mac's screen,
//                            above a moving picture that is about as hard to compress as a busy game.
//   timecode watch <seconds> Records the same screen, and finds that row and the app's smaller copy of it in every picture.
//                            The copy shows an earlier time. The difference is the delay.
import AppKit
import ScreenCaptureKit

let bits = 20
let checkBits = 4
let columns = bits + checkBits + 2  // Magenta, the time, its checksum, yellow. The ends show which way round it is.

func gray(_ value: Int) -> Int { value ^ (value >> 1) }
func plain(_ gray: Int) -> Int {
    var value = gray, shift = 1
    while shift < bits { value ^= value >> shift; shift <<= 1 }
    return value
}

func checksum(_ code: Int) -> Int {
    var (rest, sum) = (code, 5)
    while rest > 0 { sum = (sum * 3 + rest & 15) & 15; rest >>= 4 }
    return sum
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
        let code = gray(time) << checkBits | checksum(gray(time))
        let cell = bounds.width / CGFloat(columns)
        for column in 0..<columns {
            let color: CGColor
            switch column {
            case 0: color = CGColor(srgbRed: 1, green: 0, blue: 1, alpha: 1)
            case columns - 1: color = CGColor(srgbRed: 1, green: 1, blue: 0, alpha: 1)
            default: color = code >> (columns - 2 - column) & 1 == 1 ? .white : .black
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

/// The same blocks every time, large and small, and never red enough to be mistaken for the ends of a code.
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

/// One line of pixels across the picture, or down it when the app is on its side.
struct Line: Hashable {
    let position: Int
    let isDown: Bool
}

struct Picture {
    let width: Int, height: Int, stride: Int
    let bytes: UnsafePointer<UInt8>  // Blue, green, red, unused.

    private func pixel(_ line: Line, _ along: Int) -> UnsafePointer<UInt8> {
        line.isDown ? bytes + along * stride + line.position * 4 : bytes + line.position * stride + along * 4
    }

    /// 1 for magenta, 2 for yellow, 0 for anything else.
    private func end(_ line: Line, _ along: Int) -> Int {
        let p = pixel(line, along)
        guard p[2] > 170 else { return 0 }
        return p[1] < 110 && p[0] > 150 ? 1 : p[1] > 150 && p[0] < 90 ? 2 : 0
    }

    /// Codes on one line, as (length, time).
    func codes(_ line: Line) -> [(length: Int, time: Int)] {
        guard line.position < (line.isDown ? width : height) else { return [] }
        let length = line.isDown ? height : width
        var ends: [(kind: Int, start: Int, end: Int)] = []
        var i = 0
        while i < length {
            let kind = end(line, i)
            guard kind != 0 else { i += 1; continue }
            let start = i
            while i < length, end(line, i) == kind { i += 1 }
            if i - start >= 3 { ends.append((kind, start, i)) }
        }
        var found: [(Int, Int)] = []
        for (first, last) in zip(ends, ends.dropFirst()) where first.kind != last.kind {
            let cell = Double(last.start - first.end) / Double(columns - 2)
            // Both ends should be about as long as the squares between them.
            guard cell >= 3, abs(Double(first.end - first.start) - cell) < cell * 0.5, abs(Double(last.end - last.start) - cell) < cell * 0.5 else { continue }
            var code = 0, isClear = true
            for column in 0..<(columns - 2) {
                let step = (Double(column) + 0.5) * cell
                let p = pixel(line, first.kind == 1 ? first.end + Int(step) : last.start - 1 - Int(step))
                let light = (Int(p[0]) + Int(p[1]) + Int(p[2])) / 3
                if (95...160).contains(light) { isClear = false }
                code = code << 1 | (light > 127 ? 1 : 0)
            }
            let time = code >> checkBits
            if isClear, checksum(time) == code & (1 << checkBits - 1) { found.append((last.end - first.start, plain(time))) }
        }
        return found
    }
}

final class Watcher: NSObject, SCStreamOutput, SCStreamDelegate {
    private var original: [Line] = [], copy: [Line] = [], copyLength = 0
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
        if copy.isEmpty, time - lastSearch > 0.25 { search(picture); lastSearch = time }

        guard let now = vote(picture, original, length: picture.width),
              let then = vote(picture, copy, length: copyLength), now >= then, now - then < 60_000 else {
            if time - lastChange > 1 { copy = [] }  // It may have moved.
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

    /// Something may cover a few of the lines, so most of them have to agree.
    private func vote(_ picture: Picture, _ lines: [Line], length: Int) -> Int? {
        var votes: [Int: Int] = [:]
        for line in lines { for code in picture.codes(line) where abs(code.length - length) <= 12 { votes[code.time, default: 0] += 1 } }
        guard let best = votes.max(by: { $0.value < $1.value }), best.value * 2 > lines.count else { return nil }
        return best.key
    }

    /// The longest code is the original, which spans the screen. The next is the app's copy, and any others are copies of that.
    private func search(_ picture: Picture) {
        var found: [Int: [Line]] = [:]
        let lines = (0..<picture.height).map { Line(position: $0, isDown: false) } + (0..<picture.width).map { Line(position: $0, isDown: true) }
        for line in lines { for code in picture.codes(line) { found[code.length, default: []].append(line) } }
        original = edges(found.filter { $0.key > picture.width - 12 }.flatMap(\.value))
        guard let length = found.filter({ $0.key <= picture.width - 12 && $0.value.count >= 3 }).keys.max() else { return }
        copy = edges(found.filter { abs($0.key - length) <= 6 }.flatMap(\.value))
        copyLength = length
    }

    /// Lines near both sides of the code, because an app's own controls tend to sit in the middle.
    private func edges(_ lines: [Line]) -> [Line] {
        let sorted = Set(lines).sorted { $0.position < $1.position }
        guard sorted.count > 8 else { return sorted }
        let quarter = sorted.count / 4
        return Array(sorted[1...min(quarter, 5)] + sorted[(sorted.count - 1 - min(quarter, 5))..<(sorted.count - 1)])
    }

    func report(end: Double) -> String {
        let total = end - begin
        if end - lastChange > 0.1 { freezes.append((lastChange - begin, end - lastChange)) }
        guard !delays.isEmpty else { return "no readable copy in \(seen) pictures (found the original: \(!original.isEmpty))" }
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
