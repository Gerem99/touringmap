import Foundation
import CoreGraphics
import ImageIO

/// Turns raw elevation tiles into a terrain overlay: colour by height
/// (hypsometric tint), light and shadow by slope (hillshade), and contour lines.
///
/// Source data is AWS Open Data "Terrain Tiles" in Terrarium encoding
/// (SRTM-derived, ~30 m): each pixel stores `R * 256 + G + B / 256 - 32768`
/// metres. Unlike a pre-rendered topo map, nothing here duplicates the base
/// map's roads and labels, and the colours mean a fixed height everywhere.
///
/// Kept free of UIKit and GoogleMaps so it can be exercised on its own.
///
/// Performance: the per-pixel loops work on unsafe buffers with no closures
/// or small arrays inside them. Unoptimised (Debug, as installed from Xcode)
/// Swift runs idiomatic array code ~50x slower, which made tiles time out.
enum TerrainRenderer {
    /// Highest zoom the source publishes; deeper tiles are resampled from it.
    static let sourceMaxZoom = 15
    static let sourceTileSize = 256

    // MARK: Colour ramp

    struct Stop {
        let meters: Float
        let r: Float, g: Float, b: Float
    }

    /// Fixed metres → colour, tuned for South Sinai: coast 0 m, plateaus
    /// 800–1600 m, the St Catherine massif up to ~2,640 m.
    ///
    /// Deliberately avoids browns and tans: over satellite imagery of the
    /// desert those vanish, and height could only be read from the contours.
    /// The hue steps fastest where the terrain is, between 1,200 and 2,700 m.
    static let ramp: [Stop] = [
        Stop(meters: 0,    r: 0.15, g: 0.60, b: 0.65),   // teal
        Stop(meters: 400,  r: 0.40, g: 0.78, b: 0.40),   // green
        Stop(meters: 800,  r: 0.95, g: 0.90, b: 0.30),   // yellow
        Stop(meters: 1200, r: 0.98, g: 0.62, b: 0.18),   // orange
        Stop(meters: 1600, r: 0.90, g: 0.30, b: 0.22),   // red
        Stop(meters: 2000, r: 0.72, g: 0.22, b: 0.55),   // magenta
        Stop(meters: 2400, r: 0.50, g: 0.30, b: 0.75),   // violet
        Stop(meters: 2700, r: 0.97, g: 0.97, b: 1.00),   // white peaks
    ]

    static func color(forElevation e: Float) -> (Float, Float, Float) {
        guard let first = ramp.first, let last = ramp.last else { return (0, 0, 0) }
        if e <= first.meters { return (first.r, first.g, first.b) }
        if e >= last.meters { return (last.r, last.g, last.b) }
        for i in 1..<ramp.count where e < ramp[i].meters {
            let a = ramp[i - 1], b = ramp[i]
            let t = (e - a.meters) / (b.meters - a.meters)
            return (a.r + (b.r - a.r) * t, a.g + (b.g - a.g) * t, a.b + (b.b - a.b) * t)
        }
        return (last.r, last.g, last.b)
    }

    /// `color(forElevation:)` for every whole metre up to the top of the ramp,
    /// as flat RGB triples.
    private static let colorLUT: [Float] = {
        let top = Int(ramp.last?.meters ?? 0)
        var lut = [Float](repeating: 0, count: (top + 1) * 3)
        for m in 0...top {
            let (r, g, b) = color(forElevation: Float(m))
            lut[m * 3] = r; lut[m * 3 + 1] = g; lut[m * 3 + 2] = b
        }
        return lut
    }()

    /// Contour spacing in metres, or nil when lines would only be clutter.
    static func contourInterval(forZoom zoom: Int) -> Float? {
        switch zoom {
        case ..<11: return nil
        case 11...12: return 200
        case 13: return 100
        case 14: return 50
        default: return 20
        }
    }

    // MARK: Source tiles

    static func sourceURL(zoom: Int, x: Int, y: Int) -> URL? {
        // The bucket hostname; the path-style s3.amazonaws.com URL 404s for
        // most tiles.
        URL(string: "https://elevation-tiles-prod.s3.amazonaws.com/terrarium/\(zoom)/\(x)/\(y).png")
    }

    /// Decodes a Terrarium PNG into row-major metres, or nil if malformed.
    static func decodeTerrarium(_ data: Data) -> [Float]? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              image.width == sourceTileSize, image.height == sourceTileSize
        else { return nil }

        // The pixels are numbers, not colours: draw 1:1 into a context in the
        // image's own colour space so Core Graphics does no colour conversion.
        let size = sourceTileSize
        let space = image.colorSpace.flatMap { $0.model == .rgb ? $0 : nil }
            ?? CGColorSpace(name: CGColorSpace.sRGB)!
        var pixels = [UInt8](repeating: 0, count: size * size * 4)
        let drawn: Bool = pixels.withUnsafeMutableBytes { buffer in
            guard let context = CGContext(
                data: buffer.baseAddress, width: size, height: size,
                bitsPerComponent: 8, bytesPerRow: size * 4, space: space,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
            ) else { return false }
            context.interpolationQuality = .none
            context.draw(image, in: CGRect(x: 0, y: 0, width: size, height: size))
            return true
        }
        guard drawn else { return nil }

        var meters = [Float](repeating: 0, count: size * size)
        pixels.withUnsafeBufferPointer { px in
            meters.withUnsafeMutableBufferPointer { m in
                for i in 0..<(size * size) {
                    let p = i * 4
                    m[i] = Float(px[p]) * 256 + Float(px[p + 1]) + Float(px[p + 2]) / 256 - 32768
                }
            }
        }
        return meters
    }

    /// Decodes, cleans up and renders one output tile.
    static func renderTile(sourceData: Data, sourceZoom: Int,
                           x: Int, y: Int, zoom: Int, outputSize: Int) -> CGImage? {
        guard var grid = decodeTerrarium(sourceData) else { return nil }

        // The data is ~30 m SRTM stored at up to ~4 m per pixel, i.e. flat
        // terraces several pixels wide that the hillshade renders as blocks.
        // Blur over roughly half the true resolution to recover the slopes.
        let sourceTileY = y >> (zoom - sourceZoom)
        let tiles = pow(2.0, Double(sourceZoom))
        let latitude = atan(sinh(.pi * (1 - 2 * (Double(sourceTileY) + 0.5) / tiles)))
        let sourceMetersPerPixel = 156_543.033_92 * cos(latitude) / tiles
        let radius = Int((15 / sourceMetersPerPixel).rounded())
        if radius > 0 {
            grid = smooth(grid, size: sourceTileSize, radius: radius)
        }

        let output = resample(grid, sourceZoom: sourceZoom, x: x, y: y, zoom: zoom, outputSize: outputSize)
        return render(elevations: output, size: outputSize, zoom: zoom, tileY: y)
    }

    // MARK: Edge handling

    /// Value `k` steps along a line of `count` samples, where `k` may lie up to
    /// `count - 1` beyond either end. Beyond the edge the terrain is continued
    /// with the same slope (odd reflection) rather than repeating the edge
    /// value: repeating would flatten the ground along every tile edge and
    /// draw a seam between tiles.
    @inline(__always)
    private static func extended(_ src: UnsafeBufferPointer<Float>, base: Int, stride: Int,
                                 count: Int, _ k: Int) -> Float {
        if k < 0 {
            return 2 * src[base] - src[base + min(-k, count - 1) * stride]
        }
        if k >= count {
            return 2 * src[base + (count - 1) * stride] - src[base + max(2 * (count - 1) - k, 0) * stride]
        }
        return src[base + k * stride]
    }

    // MARK: Smoothing

    /// Two passes of a separable box blur (close to a Gaussian). Running sums
    /// keep it O(pixels) whatever the radius.
    static func smooth(_ input: [Float], size: Int, radius: Int) -> [Float] {
        var grid = input
        var scratch = [Float](repeating: 0, count: grid.count)
        var line = [Float](repeating: 0, count: size + 2 * radius)
        let width = Float(2 * radius + 1)

        // One blur along every row (stride 1) or every column (stride size).
        func pass(_ src: UnsafeBufferPointer<Float>, _ dst: UnsafeMutableBufferPointer<Float>,
                  _ ext: UnsafeMutableBufferPointer<Float>, alongRows: Bool) {
            let stride = alongRows ? 1 : size
            for l in 0..<size {
                let base = alongRows ? l * size : l
                for k in -radius..<(size + radius) {
                    ext[k + radius] = extended(src, base: base, stride: stride, count: size, k)
                }
                var sum: Float = 0
                for k in 0...(2 * radius) { sum += ext[k] }
                for k in 0..<size {
                    dst[base + k * stride] = sum / width
                    if k + 1 < size { sum += ext[k + 2 * radius + 1] - ext[k] }
                }
            }
        }

        line.withUnsafeMutableBufferPointer { ext in
            for _ in 0..<2 {
                grid.withUnsafeBufferPointer { g in
                    scratch.withUnsafeMutableBufferPointer { s in pass(g, s, ext, alongRows: true) }
                }
                scratch.withUnsafeBufferPointer { s in
                    grid.withUnsafeMutableBufferPointer { g in pass(s, g, ext, alongRows: false) }
                }
            }
        }
        return grid
    }

    // MARK: Resampling

    /// Catmull-Rom weights for fractional position `t` between taps 1 and 2.
    @inline(__always)
    private static func cubicWeights(_ t: Float) -> (Float, Float, Float, Float) {
        let t2 = t * t, t3 = t2 * t
        return ((-t3 + 2 * t2 - t) / 2,
                (3 * t3 - 5 * t2 + 2) / 2,
                (-3 * t3 + 4 * t2 + t) / 2,
                (t3 - t2) / 2)
    }

    /// Samples the part of a source tile that output tile (`x`, `y`, `zoom`)
    /// covers, at `outputSize` pixels square.
    ///
    /// Catmull-Rom rather than bilinear: bilinear gives a surface of flat
    /// facets, and the hillshade turns those into visible blocks when zoomed
    /// past the source resolution.
    static func resample(_ source: [Float], sourceZoom: Int,
                         x: Int, y: Int, zoom: Int, outputSize: Int) -> [Float] {
        let n = sourceTileSize
        let scale = 1 << (zoom - sourceZoom)                   // output tiles per source tile, per axis
        let span = Double(n) / Double(scale)                    // source pixels this tile covers
        let originX = Double(x % scale) * span
        let originY = Double(y % scale) * span
        let step = span / Double(outputSize)

        // Pad by 2 pixels on every side with the slope continued past the edge,
        // so edge samples are not flattened by repeated values.
        let pad = 2, padded = n + 2 * pad
        var grid = [Float](repeating: 0, count: padded * padded)
        source.withUnsafeBufferPointer { src in
            grid.withUnsafeMutableBufferPointer { g in
                for row in 0..<n {
                    for k in -pad..<(n + pad) {
                        g[(row + pad) * padded + k + pad] = extended(src, base: row * n, stride: 1, count: n, k)
                    }
                }
                // Top and bottom padding rows, extended vertically from the
                // already widened rows (the corners come out right too).
                for k in [-2, -1, n, n + 1] {
                    let (edge, mirror) = k < 0 ? (0, -k) : (n - 1, 2 * (n - 1) - k)
                    for col in 0..<padded {
                        g[(k + pad) * padded + col] = 2 * g[(edge + pad) * padded + col]
                            - g[(mirror + pad) * padded + col]
                    }
                }
            }
        }

        // Index of the first of the four taps for a sample position, and the
        // fraction past tap 1.
        func tapStart(_ position: Double) -> (Int, Float) {
            let p = min(max(position, -1), Double(n))
            let base = floor(p)
            return (Int(base) - 1 + pad, Float(p - base))
        }
        func clampIndex(_ i: Int) -> Int { min(max(i, 0), padded - 1) }

        var colIndex = [Int](repeating: 0, count: outputSize * 4)
        var colWeight = [Float](repeating: 0, count: outputSize * 4)
        for col in 0..<outputSize {
            let (start, t) = tapStart(originX + (Double(col) + 0.5) * step - 0.5)
            let w = cubicWeights(t)
            for i in 0..<4 { colIndex[col * 4 + i] = clampIndex(start + i) }
            colWeight[col * 4] = w.0; colWeight[col * 4 + 1] = w.1
            colWeight[col * 4 + 2] = w.2; colWeight[col * 4 + 3] = w.3
        }

        var out = [Float](repeating: 0, count: outputSize * outputSize)
        grid.withUnsafeBufferPointer { g in
            colIndex.withUnsafeBufferPointer { ci in
                colWeight.withUnsafeBufferPointer { cw in
                    out.withUnsafeMutableBufferPointer { o in
                        for row in 0..<outputSize {
                            let (start, t) = tapStart(originY + (Double(row) + 0.5) * step - 0.5)
                            let rw = cubicWeights(t)
                            let r0 = clampIndex(start) * padded, r1 = clampIndex(start + 1) * padded
                            let r2 = clampIndex(start + 2) * padded, r3 = clampIndex(start + 3) * padded
                            for col in 0..<outputSize {
                                let c = col * 4
                                let i0 = ci[c], i1 = ci[c + 1], i2 = ci[c + 2], i3 = ci[c + 3]
                                let w0 = cw[c], w1 = cw[c + 1], w2 = cw[c + 2], w3 = cw[c + 3]
                                let s0 = g[r0 + i0] * w0 + g[r0 + i1] * w1 + g[r0 + i2] * w2 + g[r0 + i3] * w3
                                let s1 = g[r1 + i0] * w0 + g[r1 + i1] * w1 + g[r1 + i2] * w2 + g[r1 + i3] * w3
                                let s2 = g[r2 + i0] * w0 + g[r2 + i1] * w1 + g[r2 + i2] * w2 + g[r2 + i3] * w3
                                let s3 = g[r3 + i0] * w0 + g[r3 + i1] * w1 + g[r3 + i2] * w2 + g[r3 + i3] * w3
                                o[row * outputSize + col] = s0 * rw.0 + s1 * rw.1 + s2 * rw.2 + s3 * rw.3
                            }
                        }
                    }
                }
            }
        }
        return out
    }

    // MARK: Rendering

    /// Heights at or below this are drawn as sea. The source stores open water
    /// as 0 m with fractional noise of a few centimetres (up to ~2 m right at
    /// the shore), which would otherwise speckle the sea with land colour.
    static let seaLevel: Float = 1.0

    /// Renders a square grid of metres as a premultiplied RGBA overlay.
    /// Sea is left transparent so the base map's water shows through.
    static func render(elevations: [Float], size: Int, zoom: Int, tileY: Int) -> CGImage? {
        guard elevations.count == size * size else { return nil }

        // Ground size of one output pixel at this tile's latitude.
        let tiles = pow(2.0, Double(zoom))
        let latitude = atan(sinh(.pi * (1 - 2 * (Double(tileY) + 0.5) / tiles)))
        let metersPerPixel = Float(156_543.033_92 * cos(latitude) / tiles * Double(sourceTileSize) / Double(size))

        // Sun from the north-west, 45° up: the cartographic convention, so
        // ridges read as raised rather than as valleys.
        let azimuth: Float = 315 * .pi / 180, altitude: Float = 45 * .pi / 180
        let lightX = sin(azimuth) * cos(altitude)   // east
        let lightY = cos(azimuth) * cos(altitude)   // north
        let lightZ = sin(altitude)
        let exaggeration: Float = 1.6
        let tintAlpha: Float = 0.6

        let interval = contourInterval(forZoom: zoom)
        let drawContours = interval != nil
        let spacing = interval ?? 1
        let lutTop = colorLUT.count / 3 - 1

        var rgba = [UInt8](repeating: 0, count: size * size * 4)
        elevations.withUnsafeBufferPointer { e in
            colorLUT.withUnsafeBufferPointer { lut in
                rgba.withUnsafeMutableBufferPointer { out in
                    for row in 0..<size {
                        let up = max(row - 1, 0), down = min(row + 1, size - 1)
                        for col in 0..<size {
                            let i = row * size + col
                            let h = e[i]
                            if h <= seaLevel { continue }

                            // Slope from neighbours (one-sided at tile edges).
                            let left = max(col - 1, 0), right = min(col + 1, size - 1)
                            let dzEast = (e[row * size + right] - e[row * size + left])
                                / (Float(right - left) * metersPerPixel)
                            let dzNorth = (e[up * size + col] - e[down * size + col])
                                / (Float(down - up) * metersPerPixel)
                            let nx = -dzEast * exaggeration, ny = -dzNorth * exaggeration
                            let lit = (nx * lightX + ny * lightY + lightZ) / (nx * nx + ny * ny + 1).squareRoot()
                            let brightness = 0.55 + 0.45 * max(0, lit) / lightZ   // 1.0 on flat ground

                            let m = min(Int(h.rounded()), lutTop) * 3
                            var r = min(1, lut[m] * brightness)
                            var g = min(1, lut[m + 1] * brightness)
                            var b = min(1, lut[m + 2] * brightness)
                            var alpha = tintAlpha

                            if drawContours {
                                let k = floor(h / spacing)
                                var crossed: Float = -1
                                if col + 1 < size {
                                    let v = e[i + 1]
                                    if v > seaLevel, floor(v / spacing) != k { crossed = max(k, floor(v / spacing)) }
                                }
                                if row + 1 < size {
                                    let v = e[i + size]
                                    if v > seaLevel, floor(v / spacing) != k { crossed = max(k, floor(v / spacing)) }
                                }
                                if crossed >= 0 {
                                    r = 0.30; g = 0.17; b = 0.08
                                    // Every fifth line is an index contour, drawn stronger.
                                    alpha = crossed.truncatingRemainder(dividingBy: 5) == 0 ? 0.9 : 0.6
                                }
                            }

                            let o = i * 4
                            out[o]     = UInt8(r * alpha * 255)
                            out[o + 1] = UInt8(g * alpha * 255)
                            out[o + 2] = UInt8(b * alpha * 255)
                            out[o + 3] = UInt8(alpha * 255)
                        }
                    }
                }
            }
        }

        guard let provider = CGDataProvider(data: Data(rgba) as CFData) else { return nil }
        return CGImage(
            width: size, height: size, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: size * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
        )
    }
}
