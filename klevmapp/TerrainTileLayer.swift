import UIKit
import GoogleMaps

/// Elevation overlay for the map, rendered on the device from raw height
/// tiles by `TerrainRenderer`.
///
/// Replaces the old OpenTopoMap layer, which was a complete second basemap
/// (its own roads, labels and land colours) at 65% opacity over Google's map:
/// doubled labels and a washed-out picture, with height only readable from
/// faint contours.
final class TerrainTileLayer: GMSTileLayer {
    /// Output tiles are 512 px. At 256 px on a 3x screen, Google Maps asks for
    /// tiles one to two zoom levels deeper than the camera, which multiplies
    /// downloads over mobile data.
    private static let outputSize = 512

    /// Terrain never changes (the data dates from 2017), so tiles are served
    /// from disk whenever present — including with no signal at all. Separate
    /// from the shared cache so map browsing cannot evict them.
    private static let session: URLSession = {
        let config = URLSessionConfiguration.default
        let directory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("TerrainTiles", isDirectory: true)
        config.urlCache = URLCache(memoryCapacity: 16 * 1024 * 1024,
                                   diskCapacity: 300 * 1024 * 1024,
                                   directory: directory)
        config.requestCachePolicy = .returnCacheDataElseLoad
        // Tiles are ~40–100 KB and arrive in bursts. With a few connections
        // each finishes quickly instead of all crawling in parallel; the
        // generous timeout covers a queued request on a weak mobile signal.
        config.httpMaximumConnectionsPerHost = 4
        config.timeoutIntervalForRequest = 30
        config.httpAdditionalHeaders = ["User-Agent": "Klevmapp/1.0 (iOS)"]
        return URLSession(configuration: config)
    }()

    override init() {
        super.init()
        tileSize = Self.outputSize
        fadeIn = true
    }

    /// Rendering runs here, never on the URLSession callback queue: that queue
    /// is serial, and tiles rendering one after another behind it made later
    /// downloads time out.
    private static let renderQueue = DispatchQueue(label: "klevmapp.terrain.render",
                                                   qos: .userInitiated, attributes: .concurrent)

    /// Google Maps only re-requests a failed tile on the next camera move, so
    /// a timeout on a weak signal would leave a hole until then.
    private static let maxAttempts = 3

    override func requestTileFor(x: UInt, y: UInt, zoom: UInt, receiver: GMSTileReceiver) {
        let x = Int(x), y = Int(y), zoom = Int(zoom)
        let sourceZoom = min(zoom, TerrainRenderer.sourceMaxZoom)
        let shift = zoom - sourceZoom
        guard let url = TerrainRenderer.sourceURL(zoom: sourceZoom, x: x >> shift, y: y >> shift) else {
            receiver.receiveTileWith(x: UInt(x), y: UInt(y), zoom: UInt(zoom), image: kGMSTileLayerNoTile)
            return
        }

        func deliver(_ image: UIImage?) {
            receiver.receiveTileWith(x: UInt(x), y: UInt(y), zoom: UInt(zoom), image: image)
        }

        func fetch(attempt: Int) {
            Self.session.dataTask(with: url) { data, response, _ in
                let status = (response as? HTTPURLResponse)?.statusCode
                if let data, status == 200 {
                    Self.renderQueue.async {
                        let image = TerrainRenderer.renderTile(sourceData: data, sourceZoom: sourceZoom,
                                                               x: x, y: y, zoom: zoom,
                                                               outputSize: Self.outputSize)
                        deliver(image.map { UIImage(cgImage: $0) } ?? kGMSTileLayerNoTile)
                    }
                } else if status == 404 {
                    deliver(kGMSTileLayerNoTile)   // outside coverage: stop asking
                } else if attempt < Self.maxAttempts {
                    Self.renderQueue.asyncAfter(deadline: .now() + Double(attempt) * 2) {
                        fetch(attempt: attempt + 1)
                    }
                } else {
                    deliver(nil)                   // still failing: Maps retries on the next camera move
                }
            }.resume()
        }
        fetch(attempt: 1)
    }
}
