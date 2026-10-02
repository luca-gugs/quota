// Renders Quota's app icon into Quota/Assets.xcassets/AppIcon.appiconset. Run with `make icon`.
import AppKit
import SwiftUI

/// A monochrome usage gauge on a black squircle, drawn on Apple's 1024 pt macOS icon grid (824 pt body).
struct QuotaIcon: View {
    static let fraction = 0.72
    private let sweep = 240.0
    private let start = 150.0 // Clockwise from 3 o'clock; the gauge opens at the bottom.

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 185, style: .continuous)
                .fill(LinearGradient(colors: [Color(white: 0.15), .black], startPoint: .top, endPoint: .bottom))
                .overlay {
                    RoundedRectangle(cornerRadius: 185, style: .continuous)
                        .strokeBorder(LinearGradient(colors: [.white.opacity(0.28), .white.opacity(0.03)], startPoint: .top, endPoint: .center),
                                      lineWidth: 4)
                }
                .frame(width: 824, height: 824)
                .shadow(color: .black.opacity(0.35), radius: 16, y: 10)

            ZStack {
                Circle().trim(from: 0, to: sweep / 360)
                    .stroke(.white.opacity(0.16), style: stroke)
                    .rotationEffect(.degrees(start))
                Circle().trim(from: 0, to: sweep / 360 * Self.fraction)
                    .stroke(.white, style: stroke)
                    .shadow(color: .white.opacity(0.25), radius: 18)
                    .rotationEffect(.degrees(start))
                Capsule()
                    .fill(.white)
                    .frame(width: 236, height: 30)
                    .offset(x: 108)
                    .rotationEffect(.degrees(start + sweep * Self.fraction))
                    .shadow(color: .black.opacity(0.5), radius: 8, y: 4)
                Circle().fill(.white).frame(width: 78, height: 78)
                Circle().fill(.black).frame(width: 28, height: 28)
            }
            .frame(width: 540, height: 540)
            .offset(y: 34)
        }
        .frame(width: 1024, height: 1024)
    }

    private var stroke: StrokeStyle { StrokeStyle(lineWidth: 76, lineCap: .round) }
}

@main struct MakeIcon {
    @MainActor static func main() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let catalog = root.appendingPathComponent("Quota/Assets.xcassets")
        let set = catalog.appendingPathComponent("AppIcon.appiconset")
        try FileManager.default.createDirectory(at: set, withIntermediateDirectories: true)

        let renderer = ImageRenderer(content: QuotaIcon())
        renderer.scale = 1
        guard let image = renderer.cgImage else { fatalError("render failed") }
        let master = set.appendingPathComponent("icon_512x512@2x.png")
        try png(image).write(to: master)

        var entries: [[String: String]] = []
        for size in [16, 32, 128, 256, 512] {
            for scale in [1, 2] {
                let name = "icon_\(size)x\(size)\(scale == 2 ? "@2x" : "").png"
                let pixels = size * scale
                if pixels != 1024 {
                    let resize = Process()
                    resize.executableURL = URL(fileURLWithPath: "/usr/bin/sips")
                    resize.arguments = ["-z", "\(pixels)", "\(pixels)", master.path, "--out", set.appendingPathComponent(name).path]
                    resize.standardOutput = FileHandle.nullDevice
                    try resize.run()
                    resize.waitUntilExit()
                }
                entries.append(["idiom": "mac", "size": "\(size)x\(size)", "scale": "\(scale)x", "filename": name])
            }
        }
        let info = ["author": "xcode", "version": 1] as [String: Any]
        try json(["images": entries, "info": info]).write(to: set.appendingPathComponent("Contents.json"))
        try json(["info": info]).write(to: catalog.appendingPathComponent("Contents.json"))
        print("Wrote \(entries.count) icon sizes to \(set.path)")
    }

    static func png(_ image: CGImage) -> Data {
        NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])!
    }

    static func json(_ object: Any) throws -> Data {
        try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
    }
}
