import Foundation
import CoreLocation

struct OverpassResponse: Decodable {
    struct Element: Decodable {
        let lat: Double
        let lon: Double
    }
    let elements: [Element]
}

@MainActor
final class SpeedBumpManager: ObservableObject {
    @Published private(set) var bumps: [CLLocationCoordinate2D] = []
    @Published var isEnabled: Bool = false {
        didSet {
            if !isEnabled {
                bumps = []
                task?.cancel()
            }
        }
    }
    
    private var task: Task<Void, Never>?
    private var lastFetchTime = Date.distantPast
    
    func fetchBumps(in gridCoords: [CLLocationCoordinate2D]) {
        guard isEnabled, !gridCoords.isEmpty else { return }
        
        let now = Date()
        guard now.timeIntervalSince(lastFetchTime) > 2.0 else { return } // Debounce 2 seconds
        lastFetchTime = now
        
        task?.cancel()
        
        let lats = gridCoords.map { $0.latitude }
        let lons = gridCoords.map { $0.longitude }
        guard let minLat = lats.min(), let maxLat = lats.max(),
              let minLon = lons.min(), let maxLon = lons.max() else { return }
        
        // Expand bounding box slightly for smoother panning
        let s = minLat - 0.01
        let w = minLon - 0.01
        let n = maxLat + 0.01
        let e = maxLon + 0.01
        
        // Prevent massive queries if zoomed too far out
        guard (n - s) < 1.0 && (e - w) < 1.0 else {
            bumps = []
            return
        }
        
        let query = """
        [out:json];
        node(\(s),\(w),\(n),\(e))["traffic_calming"~"bump|hump"];
        out body;
        """
        
        guard let url = URL(string: "https://overpass-api.de/api/interpreter") else { return }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = query.data(using: .utf8)
        
        task = Task {
            do {
                let (data, response) = try await URLSession.shared.data(for: request)
                guard !Task.isCancelled else { return }
                guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else { return }
                
                let decoded = try JSONDecoder().decode(OverpassResponse.self, from: data)
                guard !Task.isCancelled else { return }
                
                self.bumps = decoded.elements.map { CLLocationCoordinate2D(latitude: $0.lat, longitude: $0.lon) }
            } catch {
                // Ignore API failures quietly so it doesn't disrupt user experience
            }
        }
    }
}
