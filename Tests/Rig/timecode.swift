// Measures the whole delay from the PC's screen to the streaming app's picture, without asking the app.
//
//   timecode show            Draws the time as a row of black and white squares, at the top of this Mac's screen.
//   timecode read <pictures> Finds that row, and the app's smaller copy of it, in screenshots of the same screen.
//                            The copy shows an earlier time. The difference is the delay.
import AppKit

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

func show() {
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
    print("showing on a \(Int(screen.width))x\(Int(screen.height)) screen at \(NSScreen.main!.maximumFramesPerSecond) Hz")
    fflush(stdout)
    app.run()
}

// MARK: Reading

struct Picture {
    let width: Int, height: Int
    private let bytes: [UInt8]

    init?(path: String) {
        guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        (width, height) = (image.width, image.height)
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let context = CGContext(data: &pixels, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        bytes = pixels
    }

    func isMagenta(_ x: Int, _ y: Int) -> Bool {
        let i = (y * width + x) * 4
        return bytes[i] > 150 && bytes[i + 1] < 110 && bytes[i + 2] > 150
    }

    func brightness(_ x: Int, _ y: Int) -> Int {
        let i = (y * width + x) * 4
        return (Int(bytes[i]) + Int(bytes[i + 1]) + Int(bytes[i + 2])) / 3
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
            let inside = Double(right.start - left.end)
            let cell = inside / Double(columns - 2)
            // Both end squares should be about as wide as the ones between them.
            guard cell >= 4, abs(Double(left.end - left.start) - cell) < cell * 0.5, abs(Double(right.end - right.start) - cell) < cell * 0.5 else { continue }
            var code = 0, isClear = true
            for column in 0..<(columns - 2) {
                let light = brightness(left.end + Int((Double(column) + 0.5) * cell), y)
                if (90...165).contains(light) { isClear = false }
                code = code << 1 | (light > 127 ? 1 : 0)
            }
            let check = code & 1
            code >>= 1
            if isClear, code.nonzeroBitCount % 2 == check { found.append((right.end - left.start, plain(code))) }
        }
        return found
    }
}

func read(_ paths: [String]) {
    var delays: [Int] = [], unread = 0, still = 0
    var lastCopy: Int?
    for path in paths {
        guard let picture = Picture(path: path) else { unread += 1; continue }
        // Votes across rows, so a row caught between two updates is outnumbered.
        var votes: [Int: [Int: Int]] = [:]  // Width to nearest 8, then time, then rows.
        for y in stride(from: 0, to: picture.height, by: 2) {
            for code in picture.codes(row: y) { votes[code.width / 8, default: [:]][code.time, default: 0] += 1 }
        }
        let widths = votes.filter { $0.value.values.max()! >= 2 }.keys.sorted(by: >)
        guard let original = widths.first, let copy = widths.first(where: { $0 < original - 2 }),
              let now = votes[original]!.max(by: { $0.value < $1.value })?.key,
              let then = votes[copy]!.max(by: { $0.value < $1.value })?.key, now >= then, now - then < 5000 else { unread += 1; continue }
        if lastCopy == then { still += 1 }
        lastCopy = then
        delays.append(now - then)
    }
    delays.sort()
    guard !delays.isEmpty else { return print("RESULT delay: no readable pictures out of \(paths.count)") }
    print("RESULT delay from screen to screen: \(delays[delays.count / 2]) ms typical, \(delays[delays.count / 10]) to \(delays[delays.count * 9 / 10]) ms for most, \(delays.last!) ms worst, from \(delays.count) pictures (\(unread) unreadable, \(still) unchanged)")
}

switch CommandLine.arguments.dropFirst().first {
case "show": show()
case "read": read(Array(CommandLine.arguments.dropFirst(2)))
default: print("Usage: timecode show | timecode read <pictures>")
}
