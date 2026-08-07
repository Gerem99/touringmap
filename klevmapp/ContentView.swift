import SwiftUI
import Charts
import GoogleMaps
import CoreLocation
import MapKit

// MARK: - Value types

/// A dropped pin. Used instead of putting a retroactive `Equatable` conformance
/// on `CLLocationCoordinate2D` (a type we do not own, on a protocol we do not
/// own — that breaks the day Apple adds its own conformance).
struct MapPin: Equatable {
    var latitude: Double
    var longitude: Double

    init(_ coordinate: CLLocationCoordinate2D) {
        latitude = coordinate.latitude
        longitude = coordinate.longitude
    }

    var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }
}

enum TransportMode: String, CaseIterable, Identifiable {
    case none = "None"
    case driving = "driving"
    case walking = "walking"
    case cycling = "cycling"

    var id: String { rawValue }

    var icon: String {
        switch self {
        case .none: return "xmark"
        case .driving: return "car.fill"
        case .walking: return "figure.walk"
        case .cycling: return "bicycle"
        }
    }

    /// Valhalla costing model. `nil` means "no routing".
    var costing: String? {
        switch self {
        case .none: return nil
        case .driving: return "auto"
        case .walking: return "pedestrian"
        case .cycling: return "bicycle"
        }
    }
}

// MARK: - Encoded polyline

enum Polyline {
    /// Decodes a Google-style encoded polyline.
    /// Valhalla encodes at precision 6 (1e6); Google and OSRM use 5 (1e5).
    static func decode(_ encoded: String, precision: Double) -> [CLLocationCoordinate2D] {
        let bytes = Array(encoded.utf8)
        var coordinates: [CLLocationCoordinate2D] = []
        var index = 0
        var lat = 0
        var lon = 0

        // Reads one zigzag-encoded varint delta, or nil if the input runs out
        // or is malformed.
        func nextDelta() -> Int? {
            var result = 0
            var shift = 0
            while index < bytes.count {
                let chunk = Int(bytes[index]) - 63
                index += 1
                guard chunk >= 0 else { return nil }
                result |= (chunk & 0x1F) << shift
                shift += 5
                if chunk < 0x20 {
                    return (result & 1) != 0 ? ~(result >> 1) : (result >> 1)
                }
                guard shift <= 30 else { return nil }
            }
            return nil
        }

        while index < bytes.count {
            guard let deltaLat = nextDelta(), let deltaLon = nextDelta() else { break }
            lat += deltaLat
            lon += deltaLon
            coordinates.append(
                CLLocationCoordinate2D(latitude: Double(lat) / precision,
                                       longitude: Double(lon) / precision)
            )
        }
        return coordinates
    }
}

// MARK: - Routing (Valhalla)

// The previous implementation used http://router.project-osrm.org. That had two
// fatal problems: the cleartext URL is blocked outright by App Transport
// Security, and the OSRM demo server ignores the profile in the path — it
// answers every request with car routing, so "walking" and "cycling" returned
// driving times. Valhalla's public OSM instance honours the costing model.

struct ValhallaResponse: Decodable {
    struct Trip: Decodable {
        struct Summary: Decodable {
            let length: Double  // kilometres, as requested via directions_options
            let time: Double    // seconds
        }
        struct Maneuver: Decodable, Identifiable {
            var id: UUID { UUID() } // Dynamic ID for Identifiable
            let instruction: String
            let length: Double
            let time: Double
            
            enum CodingKeys: String, CodingKey {
                case instruction, length, time
            }
        }
        struct Leg: Decodable {
            let shape: String   // encoded polyline, precision 6
            let maneuvers: [Maneuver]?
        }
        let summary: Summary
        let legs: [Leg]
    }
    let trip: Trip
}

// MARK: - Elevation Models

struct ElevationResponse: Decodable {
    let elevation: [Double]
}

struct ElevationPoint: Identifiable {
    let id = UUID()
    let distance: Double // distance along route
    let elevation: Double // altitude in meters
}

final class RoutingManager: ObservableObject {
    @Published private(set) var routeCoordinates: [CLLocationCoordinate2D] = []
    @Published private(set) var distanceMeters: Double?
    @Published private(set) var durationSeconds: Double?
    @Published private(set) var elevationProfile: [ElevationPoint] = []
    @Published private(set) var maneuvers: [ValhallaResponse.Trip.Maneuver] = []
    @Published private(set) var totalAscentMeters: Double?
    @Published private(set) var isLoading = false
    @Published private(set) var errorMessage: String?

    private var task: Task<Void, Never>?
    private var elevationTask: Task<Void, Never>?

    deinit { 
        task?.cancel() 
        elevationTask?.cancel()
    }

    func clear() {
        task?.cancel()
        elevationTask?.cancel()
        task = nil
        elevationTask = nil
        routeCoordinates = []
        distanceMeters = nil
        durationSeconds = nil
        elevationProfile = []
        maneuvers = []
        totalAscentMeters = nil
        isLoading = false
        errorMessage = nil
    }

    func fetchRoute(mode: TransportMode,
                    origin: CLLocationCoordinate2D,
                    destination: CLLocationCoordinate2D) {
        // Supersede any in-flight request so a slow older response cannot land
        // after a newer one.
        task?.cancel()

        guard let costing = mode.costing else {
            clear()
            return
        }
        guard let url = Self.makeURL(costing: costing, origin: origin, destination: destination) else {
            errorMessage = "Could not build the route request."
            return
        }

        isLoading = true
        errorMessage = nil

        task = Task { @MainActor [weak self] in
            do {
                let (data, response) = try await URLSession.shared.data(from: url)
                guard !Task.isCancelled else { return }

                guard let http = response as? HTTPURLResponse else {
                    throw URLError(.badServerResponse)
                }
                guard (200..<300).contains(http.statusCode) else {
                    throw RouteError.server(status: http.statusCode)
                }

                let decoded = try JSONDecoder().decode(ValhallaResponse.self, from: data)
                let shape = decoded.trip.legs.flatMap {
                    Polyline.decode($0.shape, precision: 1e6)
                }
                guard !shape.isEmpty else { throw RouteError.noRoute }

                guard let self, !Task.isCancelled else { return }
                self.routeCoordinates = shape
                self.maneuvers = decoded.trip.legs.flatMap { $0.maneuvers ?? [] }
                self.distanceMeters = decoded.trip.summary.length * 1000
                self.durationSeconds = decoded.trip.summary.time
                self.isLoading = false
                self.fetchElevation(for: shape)
            } catch {
                // A cancelled request was replaced on purpose — not an error.
                guard let self, !Task.isCancelled, !error.isCancellation else { return }
                self.routeCoordinates = []
                self.distanceMeters = nil
                self.durationSeconds = nil
                self.elevationProfile = []
                self.maneuvers = []
                self.totalAscentMeters = nil
                self.isLoading = false
                self.errorMessage = RouteError.describe(error)
            }
        }
    }

    private func fetchElevation(for route: [CLLocationCoordinate2D]) {
        elevationTask?.cancel()
        elevationProfile = []
        totalAscentMeters = nil
        
        // Sample max 50 points to avoid URL length limits
        let sampleCount = min(50, route.count)
        guard sampleCount > 0 else { return }
        
        let step = Double(route.count - 1) / Double(max(1, sampleCount - 1))
        var sampledCoords: [CLLocationCoordinate2D] = []
        for i in 0..<sampleCount {
            let index = min(Int(round(Double(i) * step)), route.count - 1)
            sampledCoords.append(route[index])
        }
        
        let lats = sampledCoords.map { String($0.latitude) }.joined(separator: ",")
        let lons = sampledCoords.map { String($0.longitude) }.joined(separator: ",")
        
        guard let url = URL(string: "https://api.open-meteo.com/v1/elevation?latitude=\(lats)&longitude=\(lons)") else { return }
        
        elevationTask = Task { @MainActor [weak self] in
            do {
                let (data, response) = try await URLSession.shared.data(from: url)
                guard !Task.isCancelled else { return }
                guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { return }
                
                let decoded = try JSONDecoder().decode(ElevationResponse.self, from: data)
                
                guard let self, !Task.isCancelled else { return }
                
                // 1. Smooth the data (3-point moving average)
                let rawElevs = decoded.elevation
                var smoothedElevs: [Double] = []
                for i in 0..<rawElevs.count {
                    let start = max(0, i - 1)
                    let end = min(rawElevs.count - 1, i + 1)
                    var sum = 0.0
                    for j in start...end { sum += rawElevs[j] }
                    smoothedElevs.append(sum / Double(end - start + 1))
                }
                
                // 2. Calculate Total Ascent
                var ascent = 0.0
                for i in 1..<smoothedElevs.count {
                    let diff = smoothedElevs[i] - smoothedElevs[i-1]
                    if diff > 0 { ascent += diff }
                }
                self.totalAscentMeters = ascent
                
                // 3. Create graph points
                var points: [ElevationPoint] = []
                let totalDist = self.distanceMeters ?? 0
                for (i, elev) in smoothedElevs.enumerated() {
                    let fraction = Double(i) / Double(max(1, sampleCount - 1))
                    points.append(ElevationPoint(distance: totalDist * fraction, elevation: elev))
                }
                
                self.elevationProfile = points
            } catch {
                // Ignore elevation errors, just don't show the graph
            }
        }
    }

    private static func makeURL(costing: String,
                                origin: CLLocationCoordinate2D,
                                destination: CLLocationCoordinate2D) -> URL? {
        let payload: [String: Any] = [
            "locations": [
                ["lat": origin.latitude, "lon": origin.longitude],
                ["lat": destination.latitude, "lon": destination.longitude],
            ],
            "costing": costing,
            "directions_options": ["units": "kilometers"],
        ]
        guard let body = try? JSONSerialization.data(withJSONObject: payload),
              var components = URLComponents(string: "https://valhalla1.openstreetmap.de/route")
        else { return nil }
        components.queryItems = [
            URLQueryItem(name: "json", value: String(decoding: body, as: UTF8.self))
        ]
        return components.url
    }

    enum RouteError: Error {
        case server(status: Int)
        case noRoute

        static func describe(_ error: Error) -> String {
            switch error {
            case RouteError.noRoute:
                return "No route found between those points."
            case RouteError.server(let status) where status == 400:
                return "No route found between those points."
            case RouteError.server(let status):
                return "Routing service error (\(status))."
            case let urlError as URLError where urlError.code == .notConnectedToInternet:
                return "No internet connection."
            case is DecodingError:
                return "Unexpected response from the routing service."
            default:
                return "Could not fetch the route."
            }
        }
    }
}

private extension Error {
    var isCancellation: Bool {
        self is CancellationError || (self as? URLError)?.code == .cancelled
    }
}

// MARK: - Weather (Open-Meteo)

struct WeatherData: Codable {
    let elevation: Double?
    let current: CurrentWeather?
    let hourly: HourlyWeather?
}

struct HourlyWeather: Codable {
    let time: [String]?
    let temperature_2m: [Double]?
    let weathercode: [Int]?
    let wind_speed_10m: [Double]?
    let wind_direction_10m: [Double]?

    func icon(for code: Int) -> String {
        switch code {
        case 0: return "sun.max.fill"
        case 1, 2: return "cloud.sun.fill"
        case 3: return "cloud.fill"
        case 45, 48: return "cloud.fog.fill"
        case 51...57: return "cloud.drizzle.fill"
        case 61...67, 80...82: return "cloud.rain.fill"
        case 71...77, 85, 86: return "cloud.snow.fill"
        case 95, 96, 99: return "cloud.bolt.rain.fill"
        default: return "cloud.fill"
        }
    }
}

struct CurrentWeather: Codable {
    let temperature_2m: Double?
    let wind_speed_10m: Double?
    let wind_direction_10m: Double?
}

final class WeatherManager: ObservableObject {
    @Published private(set) var pinWeather: WeatherData?
    @Published private(set) var windGrid: [WeatherData] = []   // 9 points
    @Published private(set) var errorMessage: String?

    private var pinTask: Task<Void, Never>?
    private var gridTask: Task<Void, Never>?

    /// Panning fires `idleAt` constantly; without this the app would hammer
    /// Open-Meteo and get rate-limited.
    private let gridDebounce = Duration.milliseconds(400)

    deinit {
        pinTask?.cancel()
        gridTask?.cancel()
    }

    func fetchPinWeather(coordinate: CLLocationCoordinate2D) {
        pinTask?.cancel()
        let query = "latitude=\(coordinate.latitude)&longitude=\(coordinate.longitude)"
        guard let url = URL(string: "https://api.open-meteo.com/v1/forecast?\(query)"
                            + "&current=temperature_2m,wind_speed_10m,wind_direction_10m"
                            + "&hourly=temperature_2m,weathercode,wind_speed_10m,wind_direction_10m&forecast_hours=24") else { return }

        pinTask = Task { @MainActor [weak self] in
            do {
                let decoded: WeatherData = try await Self.load(url)
                guard let self, !Task.isCancelled else { return }
                self.pinWeather = decoded
                self.errorMessage = nil
            } catch {
                guard let self, !Task.isCancelled, !error.isCancellation else { return }
                self.errorMessage = "Could not load weather for this pin."
            }
        }
    }

    func fetchWindGrid(coords: [CLLocationCoordinate2D]) {
        gridTask?.cancel()
        guard coords.count == 9 else { return }

        // Clamp to valid global ranges so extreme zoom-out cannot produce an
        // out-of-range (or NaN) coordinate in the query.
        let lats = coords.map { String(max(-90, min(90, $0.latitude))) }
            .joined(separator: ",")
        let lons = coords.map { String(max(-180, min(180, $0.longitude))) }
            .joined(separator: ",")
        guard let url = URL(string: "https://api.open-meteo.com/v1/forecast?"
                            + "latitude=\(lats)&longitude=\(lons)"
                            + "&current=temperature_2m,wind_speed_10m,wind_direction_10m") else { return }

        gridTask = Task { @MainActor [weak self] in
            guard let debounce = self?.gridDebounce else { return }
            try? await Task.sleep(for: debounce)
            guard !Task.isCancelled else { return }
            do {
                // Open-Meteo returns an array when several locations are queried.
                let decoded: [WeatherData] = try await Self.load(url)
                guard let self, !Task.isCancelled, decoded.count == 9 else { return }
                self.windGrid = decoded
            } catch {
                // The wind layer is ambient; a failed refresh just keeps the
                // previous field rather than interrupting the user.
            }
        }
    }

    private static func load<T: Decodable>(_ url: URL) async throws -> T {
        let (data, response) = try await URLSession.shared.data(from: url)
        guard let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode) else {
            throw URLError(.badServerResponse)
        }
        return try JSONDecoder().decode(T.self, from: data)
    }
}

// MARK: - Favorites Models

struct FavoritePlace: Codable, Identifiable {
    var id = UUID()
    var name: String
    var latitude: Double
    var longitude: Double
    
    var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }
}

final class FavoritesManager: ObservableObject {
    @Published var favorites: [FavoritePlace] = []
    
    init() {
        load()
    }
    
    func savePlace(name: String, coordinate: CLLocationCoordinate2D) {
        let place = FavoritePlace(name: name, latitude: coordinate.latitude, longitude: coordinate.longitude)
        favorites.append(place)
        persist()
    }
    
    func deletePlace(at offsets: IndexSet) {
        favorites.remove(atOffsets: offsets)
        persist()
    }
    
    private func load() {
        if let data = UserDefaults.standard.data(forKey: "FavoritePlaces"),
           let decoded = try? JSONDecoder().decode([FavoritePlace].self, from: data) {
            favorites = decoded
        }
    }
    
    private func persist() {
        if let encoded = try? JSONEncoder().encode(favorites) {
            UserDefaults.standard.set(encoded, forKey: "FavoritePlaces")
        }
    }
}

// MARK: - Search Manager

final class LocationSearchManager: NSObject, ObservableObject, MKLocalSearchCompleterDelegate {
    @Published var searchQuery = "" {
        didSet {
            completer.queryFragment = searchQuery
        }
    }
    @Published var completions: [MKLocalSearchCompletion] = []
    
    private let completer = MKLocalSearchCompleter()
    
    override init() {
        super.init()
        completer.delegate = self
        completer.resultTypes = [.address, .pointOfInterest]
    }
    
    func completerDidUpdateResults(_ completer: MKLocalSearchCompleter) {
        self.completions = completer.results
    }
    
    func completer(_ completer: MKLocalSearchCompleter, didFailWithError error: Error) {
        // Handle error silently
    }
    
    func search(for completion: MKLocalSearchCompletion, completionHandler: @escaping (CLLocationCoordinate2D?) -> Void) {
        let searchRequest = MKLocalSearch.Request(completion: completion)
        let search = MKLocalSearch(request: searchRequest)
        search.start { response, error in
            guard let coordinate = response?.mapItems.first?.placemark.coordinate else {
                completionHandler(nil)
                return
            }
            completionHandler(coordinate)
        }
    }
}

// MARK: - Map Styling

enum MapMode: String, CaseIterable, Identifiable {
    case hybrid = "Satellite"
    case custom = "Standard Map"
    var id: String { rawValue }
}

final class MapStyleManager: ObservableObject {
    @Published var mapMode: MapMode = .hybrid
    @Published var showCities = true
    @Published var showRoads = true
    @Published var showPOIs = true
    
    var jsonStyle: String {
        var stylers: [[String: Any]] = []
        
        // Dynamic visibility
        stylers.append([
            "featureType": "administrative.locality",
            "elementType": "labels",
            "stylers": [["visibility": showCities ? "on" : "off"]]
        ])
        
        stylers.append([
            "featureType": "road",
            "elementType": "all",
            "stylers": [["visibility": showRoads ? "on" : "off"]]
        ])
        
        stylers.append([
            "featureType": "poi",
            "elementType": "all",
            "stylers": [["visibility": showPOIs ? "on" : "off"]]
        ])
        
        if showPOIs {
            // Re-enable icons if POIs are on
            stylers.append([
                "featureType": "poi",
                "elementType": "labels.icon",
                "stylers": [["visibility": "on"]]
            ])
        }

        guard let data = try? JSONSerialization.data(withJSONObject: stylers),
              let json = String(data: data, encoding: .utf8) else {
            return "[]"
        }
        return json
    }
}

// MARK: - Location

final class LocationManager: NSObject, ObservableObject, CLLocationManagerDelegate {
    private let manager = CLLocationManager()

    // CLLocationManager delivers callbacks on the queue it was created on; this
    // is constructed from the main queue by ContentView's @StateObject.
    @Published private(set) var location: CLLocation?
    @Published private(set) var authorizationStatus: CLAuthorizationStatus = .notDetermined
    @Published private(set) var errorMessage: String?

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyBest
        // Was 1000 m, which let the routing origin drift up to a kilometre from
        // where the user actually is.
        manager.distanceFilter = 25
        authorizationStatus = manager.authorizationStatus
        manager.requestWhenInUseAuthorization()
    }

    var isAuthorized: Bool {
        authorizationStatus == .authorizedWhenInUse || authorizationStatus == .authorizedAlways
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        authorizationStatus = manager.authorizationStatus
        switch authorizationStatus {
        case .authorizedWhenInUse, .authorizedAlways:
            errorMessage = nil
            manager.startUpdatingLocation()
        case .denied, .restricted:
            manager.stopUpdatingLocation()
            location = nil
            errorMessage = "Location access is off, so routes have no starting point. Enable it in Settings."
        case .notDetermined:
            break
        @unknown default:
            break
        }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let latest = locations.last else { return }
        location = latest
        errorMessage = nil
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        guard (error as? CLError)?.code != .locationUnknown else { return }  // transient
        errorMessage = "Could not determine your location."
    }
}

// MARK: - Google Map wrapper

struct GoogleMapView: UIViewRepresentable {
    @Binding var showElevation: Bool
    @Binding var showTemperature: Bool
    @Binding var showWind: Bool
    @Binding var isNavigating: Bool
    var userLocation: CLLocation?
    var onGridUpdate: ([CLLocationCoordinate2D]) -> Void
    @Binding var pin: MapPin?
    var route: [CLLocationCoordinate2D]
    var elevationProfile: [ElevationPoint]
    var mode: TransportMode
    var mapMode: MapMode
    var mapStyleJSON: String

    func makeUIView(context: Context) -> GMSMapView {
        let options = GMSMapViewOptions()
        options.camera = GMSCameraPosition.camera(withLatitude: 29.9792, longitude: 31.1342, zoom: 14.0)

        let mapView = GMSMapView(options: options)
        mapView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        mapView.isMyLocationEnabled = true
        mapView.settings.myLocationButton = true
        
        // Initial setup
        if mapMode == .hybrid {
            mapView.mapType = .hybrid
        } else {
            mapView.mapType = .normal
            if let style = try? GMSMapStyle(jsonString: mapStyleJSON) {
                mapView.mapStyle = style
            }
        }

        // OpenTopoMap elevation layer. Their tiles stop at z17; asking for more
        // just returns 404s, so don't.
        let topoLayer = GMSURLTileLayer { x, y, zoom in
            guard zoom <= 17 else { return nil }
            return URL(string: "https://a.tile.opentopomap.org/\(zoom)/\(x)/\(y).png")
        }
        topoLayer.zIndex = 100
        topoLayer.opacity = 0.65
        context.coordinator.topoLayer = topoLayer

        // OpenWeatherMap temperature layer.
        let tempLayer = GMSURLTileLayer { x, y, zoom in
            URL(string: "https://tile.openweathermap.org/map/temp_new/\(zoom)/\(x)/\(y).png"
                + "?appid=\(APIKeys.openWeatherMap)")
        }
        tempLayer.zIndex = 101
        tempLayer.opacity = 0.95
        context.coordinator.tempLayer = tempLayer

        mapView.delegate = context.coordinator
        return mapView
    }

    func updateUIView(_ uiView: GMSMapView, context: Context) {
        context.coordinator.parent = self
        context.coordinator.topoLayer?.map = showElevation ? uiView : nil
        context.coordinator.tempLayer?.map = showTemperature ? uiView : nil

        // Pin
        if let pin {
            if context.coordinator.pinMarker == nil {
                let marker = GMSMarker()
                marker.icon = GMSMarker.markerImage(with: .red)
                context.coordinator.pinMarker = marker
            }
            let currentPos = context.coordinator.pinMarker?.position
            let isNewPin = currentPos?.latitude != pin.coordinate.latitude || currentPos?.longitude != pin.coordinate.longitude
            
            context.coordinator.pinMarker?.position = pin.coordinate
            context.coordinator.pinMarker?.map = uiView
            
            if isNewPin {
                uiView.animate(toLocation: pin.coordinate)
            }
        } else {
            context.coordinator.pinMarker?.map = nil
        }

        // Route
        if route.count >= 2 {
            if context.coordinator.routeLine == nil {
                let line = GMSPolyline()
                line.strokeWidth = 6
                context.coordinator.routeLine = line
            }
            guard let line = context.coordinator.routeLine else { return }

            let path = GMSMutablePath()
            for coordinate in route { path.add(coordinate) }
            line.path = path
            
            // Apply elevation color gradient if available
            if !elevationProfile.isEmpty {
                let minElev = elevationProfile.map { $0.elevation }.min() ?? 0
                let maxElev = elevationProfile.map { $0.elevation }.max() ?? 100
                let range = max(maxElev - minElev, 1.0)
                
                var spans: [GMSStyleSpan] = []
                for i in 0..<(route.count - 1) {
                    let fraction = Double(i) / Double(route.count - 1)
                    let floatIndex = fraction * Double(elevationProfile.count - 1)
                    let idx1 = Int(floor(floatIndex))
                    let idx2 = min(Int(ceil(floatIndex)), elevationProfile.count - 1)
                    let rem = floatIndex - Double(idx1)
                    
                    let e1 = elevationProfile[idx1].elevation
                    let e2 = elevationProfile[idx2].elevation
                    let elev = e1 * (1 - rem) + e2 * rem
                    
                    let normalized = (elev - minElev) / range
                    // Green to Yellow to Red
                    let color: UIColor
                    if normalized < 0.5 {
                        let t = normalized * 2.0 // 0 to 1
                        color = UIColor(red: CGFloat(t), green: 1.0, blue: 0, alpha: 1)
                    } else {
                        let t = (normalized - 0.5) * 2.0 // 0 to 1
                        color = UIColor(red: 1.0, green: CGFloat(1.0 - t), blue: 0, alpha: 1)
                    }
                    spans.append(GMSStyleSpan(color: color))
                }
                line.spans = spans
            } else {
                line.spans = nil
                switch mode {
                case .driving: line.strokeColor = .systemBlue
                case .walking: line.strokeColor = .systemGreen
                case .cycling: line.strokeColor = .systemOrange
                case .none: break
                }
            }
            
            line.map = uiView
        } else {
            context.coordinator.routeLine?.map = nil
        }
        
        // Update Map Style
        if uiView.mapType != (mapMode == .hybrid ? .hybrid : .normal) {
            uiView.mapType = mapMode == .hybrid ? .hybrid : .normal
        }
        
        if mapMode == .custom {
            if let style = try? GMSMapStyle(jsonString: mapStyleJSON) {
                uiView.mapStyle = style
            }
        } else {
            uiView.mapStyle = nil
        }
        
        if isNavigating != context.coordinator.wasNavigating {
            context.coordinator.wasNavigating = isNavigating
            if isNavigating {
                if let userLoc = userLocation {
                    let camera = GMSCameraPosition.camera(
                        withLatitude: userLoc.coordinate.latitude,
                        longitude: userLoc.coordinate.longitude,
                        zoom: 18,
                        bearing: userLoc.course > 0 ? userLoc.course : 0,
                        viewingAngle: 60
                    )
                    uiView.animate(to: camera)
                }
            } else {
                let camera = GMSCameraPosition.camera(
                    withLatitude: uiView.camera.target.latitude,
                    longitude: uiView.camera.target.longitude,
                    zoom: uiView.camera.zoom,
                    bearing: 0,
                    viewingAngle: 0
                )
                uiView.animate(to: camera)
            }
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    final class Coordinator: NSObject, GMSMapViewDelegate {
        var parent: GoogleMapView
        var topoLayer: GMSURLTileLayer?
        var tempLayer: GMSURLTileLayer?
        var pinMarker: GMSMarker?
        var routeLine: GMSPolyline?
        var wasNavigating = false

        init(_ parent: GoogleMapView) {
            self.parent = parent
        }

        func mapView(_ mapView: GMSMapView, didTapAt coordinate: CLLocationCoordinate2D) {
            parent.pin = MapPin(coordinate)
        }
        
        func mapView(_ mapView: GMSMapView, didTapMyLocation location: CLLocationCoordinate2D) {
            parent.pin = MapPin(location)
        }
        
        func didTapMyLocationButton(for mapView: GMSMapView) -> Bool {
            if let loc = mapView.myLocation?.coordinate {
                parent.pin = MapPin(loc)
            }
            return false
        }

        func mapView(_ mapView: GMSMapView, idleAt position: GMSCameraPosition) {
            let size = mapView.bounds.size
            guard size.width > 0, size.height > 0 else { return }

            var gridCoords: [CLLocationCoordinate2D] = []
            for row in 0..<3 {
                for col in 0..<3 {
                    let point = CGPoint(x: CGFloat(col) * (size.width / 2.0),
                                        y: CGFloat(row) * (size.height / 2.0))
                    gridCoords.append(mapView.projection.coordinate(for: point))
                }
            }
            parent.onGridUpdate(gridCoords)
        }
    }
}

// MARK: - Main UI

struct ContentView: View {
    @StateObject private var locationManager = LocationManager()
    @StateObject private var weatherManager = WeatherManager()
    @StateObject private var routingManager = RoutingManager()
    @StateObject private var searchManager = LocationSearchManager()
    @StateObject private var favoritesManager = FavoritesManager()
    @StateObject private var mapStyleManager = MapStyleManager()

    @State private var showElevation = false
    @State private var showTemperature = false
    @State private var showWind = true
    @State private var showForecast = true

    @State private var pin: MapPin?
    @State private var transportMode: TransportMode = .none
    @State private var hasDroppedInitialPin = false

    @State private var showingFavorites = false
    @State private var showingDirections = false
    @State private var showingMapSettings = false
    
    @State private var isNavigating = false
    @State private var currentManeuverIndex = 0
    @State private var isInfoCardMinimized = false

    @State private var showingShareSheet = false
    @State private var sharedFileURL: URL?

    var body: some View {
        ZStack(alignment: .topLeading) {
            GoogleMapView(
                showElevation: $showElevation,
                showTemperature: $showTemperature,
                showWind: $showWind,
                isNavigating: $isNavigating,
                userLocation: locationManager.location,
                onGridUpdate: { weatherManager.fetchWindGrid(coords: $0) },
                pin: $pin,
                route: routingManager.routeCoordinates,
                elevationProfile: routingManager.elevationProfile,
                mode: transportMode,
                mapMode: mapStyleManager.mapMode,
                mapStyleJSON: mapStyleManager.jsonStyle
            )
            .ignoresSafeArea()

            if isNavigating, !routingManager.maneuvers.isEmpty {
                VStack(spacing: 0) {
                    let maneuver = routingManager.maneuvers[min(currentManeuverIndex, routingManager.maneuvers.count - 1)]
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(maneuver.instruction)
                                .font(.system(size: 20, weight: .bold))
                                .foregroundColor(.white)
                                .fixedSize(horizontal: false, vertical: true)
                            HStack {
                                Text(formatDistance(maneuver.length * 1000))
                                Text("•")
                                Text(formatDuration(maneuver.time))
                            }
                            .font(.subheadline)
                            .foregroundColor(.white.opacity(0.8))
                        }
                        Spacer()
                        VStack(spacing: 12) {
                            Button {
                                if currentManeuverIndex < routingManager.maneuvers.count - 1 {
                                    currentManeuverIndex += 1
                                }
                            } label: {
                                Image(systemName: "arrow.right.circle.fill")
                                    .font(.system(size: 32))
                                    .foregroundColor(.white)
                            }
                            Button {
                                isNavigating = false
                            } label: {
                                Text("Exit")
                                    .font(.caption.bold())
                                    .foregroundColor(.red)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                                    .background(Color.white)
                                    .cornerRadius(10)
                            }
                        }
                    }
                    .padding()
                    .background(Color.green.opacity(0.95))
                    .cornerRadius(16)
                    .shadow(radius: 10)
                    .padding(.horizontal, 16)
                    .padding(.top, 50)
                    
                    Spacer()
                }
                .transition(.move(edge: .top))
                .zIndex(2)
            }

            if showWind, weatherManager.windGrid.count == 9 {
                WindOverlayView(windGrid: weatherManager.windGrid)
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
            }

            if !isNavigating {
                VStack(alignment: .leading, spacing: 0) {
                    searchOverlay
                        .padding(.bottom, 10)

                    transportPicker

                    if pin != nil {
                        infoCard
                            .frame(width: 300)
                            .padding(.top, 10)
                            .padding(.leading, 16)
                    } else {
                        hint
                    }

                    if let message = statusMessage {
                        Text(message)
                            .font(.caption)
                            .foregroundColor(.white)
                            .padding(8)
                            .background(Color.red.opacity(0.75), in: RoundedRectangle(cornerRadius: 8))
                            .frame(maxWidth: 300, alignment: .leading)
                            .padding(.top, 8)
                            .padding(.leading, 16)
                    }

                    Spacer()
                }
                .zIndex(0)
                
                VStack {
                    Spacer()
                    HStack(alignment: .bottom) {
                        attribution
                        Spacer()
                        if showTemperature {
                            temperatureLegend
                                .padding(.trailing, 8)
                        }
                        
                        VStack(spacing: 16) {
                            Button {
                                showingMapSettings = true
                            } label: {
                                Image(systemName: "map.fill")
                                    .font(.title2)
                                    .frame(width: 50, height: 50)
                                    .background(Color.white)
                                    .foregroundColor(.blue)
                                    .clipShape(Circle())
                                    .shadow(radius: 4)
                            }
                            .accessibilityLabel("Map Settings")
                            
                            Button {
                                showingFavorites = true
                            } label: {
                                Image(systemName: "star.circle.fill")
                                    .font(.title2)
                                    .frame(width: 50, height: 50)
                                    .background(Color.white)
                                    .foregroundColor(.yellow)
                                    .clipShape(Circle())
                                    .shadow(radius: 4)
                            }
                            .accessibilityLabel("Favorites")
                        }
                    }
                    .padding(.leading, 16)
                    .padding(.trailing, 16)
                    .padding(.bottom, 120)
                }
                .zIndex(1)
            }
        }
        .ignoresSafeArea(.keyboard, edges: .bottom)
        .sheet(isPresented: $showingFavorites) {
            favoritesSheet
        }
        .sheet(isPresented: $showingDirections) {
            directionsSheet
        }
        .sheet(isPresented: $showingMapSettings) {
            mapSettingsSheet
        }
        .onChange(of: locationManager.location) { _, newLocation in
            guard let location = newLocation else { return }

            // Drop a pin at the user's position once, so the card has something
            // to show on launch.
            if !hasDroppedInitialPin, pin == nil {
                hasDroppedInitialPin = true
                pin = MapPin(location.coordinate)
                return
            }

            // A mode chosen before the first fix arrived left routing with no
            // origin; this is the point where it becomes possible.
            if transportMode != .none, pin != nil,
               routingManager.routeCoordinates.isEmpty, !routingManager.isLoading {
                calculateRoute()
            }
        }
        .onChange(of: pin) { _, newPin in
            guard let newPin else {
                routingManager.clear()
                return
            }
            weatherManager.fetchPinWeather(coordinate: newPin.coordinate)
            calculateRoute()
        }
        .onChange(of: transportMode) { _, _ in
            calculateRoute()
        }
    }

    // MARK: Subviews

    private var transportPicker: some View {
        HStack(spacing: 12) {
            ForEach(TransportMode.allCases) { mode in
                Button {
                    transportMode = mode
                } label: {
                    Image(systemName: mode.icon)
                        .font(.system(size: 18, weight: .bold))
                        .frame(width: 44, height: 44)
                        .background(transportMode == mode ? Color.blue : Color.black.opacity(0.6))
                        .foregroundColor(.white)
                        .clipShape(Circle())
                }
                .accessibilityLabel(mode == .none ? "No route" : mode.rawValue.capitalized)
            }
        }
        .padding(.top, 10)
        .padding(.leading, 16)
    }

    private var hint: some View {
        Text("Tap map to drop pin")
            .font(.caption)
            .padding(8)
            .background(Color.black.opacity(0.4))
            .foregroundColor(.white)
            .cornerRadius(8)
            .padding(.top, 10)
            .padding(.leading, 16)
    }

    private var infoCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let weather = weatherManager.pinWeather?.current {
                HStack {
                    Text("\(Int(weather.temperature_2m ?? 0))°C")
                        .font(.system(size: 16, weight: .black))
                        .foregroundColor(.white)

                    Spacer()

                    Text("\(String(format: "%.1f", weather.wind_speed_10m ?? 0)) km/h")
                        .font(.system(size: 14, weight: .bold))
                        .foregroundColor(.white.opacity(0.9))

                    HStack(spacing: 4) {
                        Image(systemName: "safari.fill")
                            .foregroundColor(.gray)
                            .font(.system(size: 12))

                        // Wind direction is where the wind comes *from*, so the
                        // arrow is flipped to show where it blows *to*.
                        Image(systemName: "location.north.fill")
                            .rotationEffect(.degrees((weather.wind_direction_10m ?? 0) - 180))
                            .foregroundColor(.white)
                            .font(.system(size: 10))

                        Text("\(Int(weather.wind_direction_10m ?? 0))°")
                            .font(.system(size: 12))
                            .foregroundColor(.white.opacity(0.8))
                            .fixedSize()
                    }
                }
                // Reserve room for the close and minimize buttons.
                .padding(.trailing, 60)

                if !isInfoCardMinimized {
                    if showForecast {
                        if let hourly = weatherManager.pinWeather?.hourly,
                           let times = hourly.time,
                           let temps = hourly.temperature_2m,
                           let codes = hourly.weathercode,
                           let windSpeeds = hourly.wind_speed_10m,
                           let windDirs = hourly.wind_direction_10m {
                            
                            Divider().background(Color.white.opacity(0.3))
                            
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 16) {
                                    let items = Array(zip(times, zip(temps, zip(codes, zip(windSpeeds, windDirs)))))
                                    ForEach(items, id: \.0) { item in
                                        let timeStr = item.0
                                        let temp = item.1.0
                                        let code = item.1.1.0
                                        let speed = item.1.1.1.0
                                        let dir = item.1.1.1.1
                                        let hour = String(timeStr.suffix(5))
                                        
                                        VStack(spacing: 4) {
                                            Text(hour).font(.system(size: 10)).foregroundColor(.white.opacity(0.8))
                                            Image(systemName: hourly.icon(for: code)).foregroundColor(.white).font(.system(size: 14))
                                            Text("\(Int(temp))°").font(.system(size: 12, weight: .bold)).foregroundColor(.white)
                                            HStack(spacing: 2) {
                                                Image(systemName: "location.north.fill")
                                                    .rotationEffect(.degrees(dir - 180))
                                                    .foregroundColor(.white)
                                                    .font(.system(size: 8))
                                                Text("\(Int(speed))").font(.system(size: 9)).foregroundColor(.white.opacity(0.8))
                                            }
                                        }
                                    }
                                }
                            }
                            .padding(.bottom, 2)
                        } else {
                            Text("Loading forecast…")
                                .font(.system(size: 13))
                                .foregroundColor(.white.opacity(0.7))
                        }
                    }
                }
            } else {
                Text("Loading weather…")
                    .font(.system(size: 13))
                    .foregroundColor(.white.opacity(0.7))
            }

            if transportMode != .none {
                Divider().background(Color.white.opacity(0.3))

                if routingManager.isLoading {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small).tint(.white)
                        Text("Finding route…")
                            .font(.system(size: 13))
                            .foregroundColor(.white.opacity(0.8))
                    }
                } else if let distance = routingManager.distanceMeters,
                          let duration = routingManager.durationSeconds {
                    HStack {
                        Image(systemName: transportMode.icon)
                            .foregroundColor(.blue)
                        Text(formatDistance(distance))
                            .font(.system(size: 14, weight: .bold))
                            .foregroundColor(.white)
                        
                        if let ascent = routingManager.totalAscentMeters {
                            Spacer()
                            HStack(spacing: 2) {
                                Image(systemName: "arrow.up.right")
                                Text("\(Int(ascent)) m")
                            }
                            .font(.system(size: 14, weight: .bold))
                            .foregroundColor(.orange)
                        }
                        
                        
                        Button {
                            isNavigating = true
                            currentManeuverIndex = 0
                            searchManager.searchQuery = "" // clear search overlay
                        } label: {
                            Text("Start")
                                .font(.system(size: 14, weight: .bold))
                                .foregroundColor(.white)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 8)
                                .background(Color.blue)
                                .cornerRadius(12)
                        }
                    }
                } else if !locationManager.isAuthorized {
                    Text("Needs your location to route from.")
                        .font(.system(size: 13))
                        .foregroundColor(.white.opacity(0.8))
                }
            }
            } // End of !isInfoCardMinimized
            
            if !routingManager.elevationProfile.isEmpty {
                Divider().background(Color.white.opacity(0.3))
                ElevationGraphView(profile: routingManager.elevationProfile)
                    .frame(height: 100)
                    .padding(.top, 4)
            }
            
            if !isInfoCardMinimized {
            Divider().background(Color.white.opacity(0.3))
            HStack {
                Button {
                    if let pin {
                        favoritesManager.savePlace(name: "Saved Location", coordinate: pin.coordinate)
                    }
                } label: {
                    HStack {
                        Image(systemName: "star.fill")
                        Text("Save")
                    }
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(.yellow)
                }
                
                Spacer()
                
                if !routingManager.routeCoordinates.isEmpty, let dist = routingManager.distanceMeters, let dur = routingManager.durationSeconds {
                    Button {
                        do {
                            let fitUrl = try FitFileGenerator.generateFitFile(
                                route: routingManager.routeCoordinates,
                                elevationProfile: routingManager.elevationProfile,
                                distanceMeters: dist,
                                durationSeconds: dur,
                                mode: transportMode
                            )
                            sharedFileURL = fitUrl
                            showingShareSheet = true
                        } catch {
                            print("FIT Generation Error: \(error)")
                        }
                    } label: {
                        HStack {
                            Image(systemName: "square.and.arrow.up")
                            Text("Export FIT")
                        }
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(.green)
                    }
                }
                
                Spacer()
                
                if !routingManager.maneuvers.isEmpty {
                    Button {
                        showingDirections = true
                    } label: {
                        HStack {
                            Image(systemName: "list.bullet")
                            Text("Directions")
                        }
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(.blue)
                    }
                }
            }
            } // End of !isInfoCardMinimized
        }
        .padding(12)
        .background(Color.black.opacity(0.7), in: RoundedRectangle(cornerRadius: 12))
        .sheet(isPresented: $showingShareSheet) {
            if let url = sharedFileURL {
                ActivityView(activityItems: [url])
            }
        }
        .overlay(alignment: .topTrailing) {
            HStack(spacing: 0) {
                Button {
                    withAnimation {
                        isInfoCardMinimized.toggle()
                    }
                } label: {
                    Image(systemName: isInfoCardMinimized ? "chevron.down" : "chevron.up")
                        .font(.system(size: 14, weight: .bold))
                        .foregroundColor(.white.opacity(0.8))
                        .padding(8)
                }
                .accessibilityLabel(isInfoCardMinimized ? "Expand info card" : "Minimize info card")
                
                Button {
                    pin = nil
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 14, weight: .bold))
                        .foregroundColor(.white.opacity(0.8))
                        .padding(8)
                }
                .accessibilityLabel("Clear pin")
            }
        }
    }

    private var temperatureLegend: some View {
        VStack(spacing: 2) {
            Text("Temp")
                .font(.system(size: 10, weight: .bold))
                .foregroundColor(.white)
            
            HStack(spacing: 4) {
                LinearGradient(
                    gradient: Gradient(colors: [
                        Color(red: 252/255, green: 128/255, blue: 20/255), // 30 C
                        Color(red: 255/255, green: 194/255, blue: 40/255), // 25 C
                        Color(red: 255/255, green: 240/255, blue: 40/255), // 20 C
                        Color(red: 194/255, green: 255/255, blue: 40/255), // 10 C
                        Color(red: 35/255, green: 221/255, blue: 221/255), // 0 C
                        Color(red: 32/255, green: 196/255, blue: 232/255), // -10 C
                        Color(red: 32/255, green: 140/255, blue: 236/255), // -20 C
                        Color(red: 130/255, green: 22/255, blue: 146/255)  // -40 C
                    ]),
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(width: 12, height: 120)
                .cornerRadius(6)
                .overlay(alignment: .topLeading) {
                    Text("30°").offset(x: 16, y: -4)
                    Text("20°").offset(x: 16, y: 120 * (2.0/7.0) - 4)
                    Text("0°").offset(x: 16, y: 120 * (4.0/7.0) - 4)
                    Text("-40°").offset(x: 16, y: 120 - 4)
                }
            }
            .font(.system(size: 9, weight: .medium))
            .foregroundColor(.white)
            .padding(.trailing, 16)
        }
        .padding(8)
        .background(Color.black.opacity(0.65))
        .cornerRadius(12)
    }

    private var attribution: some View {
        Text("© OpenStreetMap contributors · OpenTopoMap · Valhalla · Open-Meteo")
            .font(.system(size: 9))
            .foregroundColor(.white)
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(Color.black.opacity(0.45), in: RoundedRectangle(cornerRadius: 4))
            .frame(maxWidth: 190, alignment: .leading)
    }

    // MARK: Helpers

    private var statusMessage: String? {
        routingManager.errorMessage ?? locationManager.errorMessage ?? weatherManager.errorMessage
    }

    private func calculateRoute() {
        guard let destination = pin?.coordinate else {
            routingManager.clear()
            return
        }
        guard transportMode != .none else {
            routingManager.clear()
            return
        }
        guard let origin = locationManager.location?.coordinate else {
            // No fix yet; the location onChange will not re-fire for this, so
            // the card explains why via `locationManager.isAuthorized`.
            return
        }
        routingManager.fetchRoute(mode: transportMode, origin: origin, destination: destination)
    }

    private func formatDistance(_ meters: Double) -> String {
        meters < 1000
            ? "\(Int(meters)) m"
            : String(format: "%.1f km", meters / 1000.0)
    }

    private func formatDuration(_ seconds: Double) -> String {
        let minutes = Int(seconds) / 60
        if minutes < 60 { return "\(minutes) min" }
        return "\(minutes / 60)h \(minutes % 60)m"
    }
    
    // MARK: - Search & Favorites Subviews
    
    private var searchOverlay: some View {
        VStack(spacing: 0) {
            HStack {
                Image(systemName: "magnifyingglass")
                    .foregroundColor(.gray)
                TextField("Search for a place...", text: $searchManager.searchQuery)
                    .foregroundColor(.primary)
                if !searchManager.searchQuery.isEmpty {
                    Button {
                        searchManager.searchQuery = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundColor(.gray)
                    }
                }
            }
            .padding(10)
            .background(Color(UIColor.systemBackground))
            .cornerRadius(10)
            .shadow(radius: 5)
            .padding(.horizontal, 16)
            .padding(.top, 60)
            
            if !searchManager.completions.isEmpty && !searchManager.searchQuery.isEmpty {
                List(searchManager.completions, id: \.title) { completion in
                    VStack(alignment: .leading) {
                        Text(completion.title).font(.headline)
                        Text(completion.subtitle).font(.subheadline).foregroundColor(.gray)
                    }
                    .contentShape(Rectangle())
                    .onTapGesture {
                        searchManager.search(for: completion) { coordinate in
                            if let coordinate = coordinate {
                                pin = MapPin(coordinate)
                            }
                            searchManager.searchQuery = ""
                            searchManager.completions = []
                        }
                    }
                }
                .listStyle(PlainListStyle())
                .frame(maxHeight: 250)
                .background(Color(UIColor.systemBackground))
                .cornerRadius(10)
                .shadow(radius: 5)
                .padding(.horizontal, 16)
                .padding(.top, 4)
            }
        }
    }
    
    private var favoritesSheet: some View {
        NavigationView {
            List {
                ForEach(favoritesManager.favorites) { place in
                    VStack(alignment: .leading) {
                        Text(place.name).font(.headline)
                        Text("Lat: \(String(format: "%.4f", place.latitude)), Lon: \(String(format: "%.4f", place.longitude))")
                            .font(.caption)
                            .foregroundColor(.gray)
                    }
                    .contentShape(Rectangle())
                    .onTapGesture {
                        pin = MapPin(place.coordinate)
                        showingFavorites = false
                    }
                }
                .onDelete { offsets in
                    favoritesManager.deletePlace(at: offsets)
                }
            }
            .navigationTitle("Favorites")
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Done") {
                        showingFavorites = false
                    }
                }
            }
        }
    }
    
    private var directionsSheet: some View {
        NavigationView {
            List(routingManager.maneuvers) { maneuver in
                VStack(alignment: .leading, spacing: 4) {
                    Text(maneuver.instruction)
                        .font(.headline)
                    HStack {
                        Text("\(String(format: "%.1f", maneuver.length)) km")
                        Text("•")
                        Text("\(Int(maneuver.time / 60)) min")
                    }
                    .font(.caption)
                    .foregroundColor(.gray)
                }
                .padding(.vertical, 4)
            }
            .navigationTitle("Directions")
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Done") {
                        showingDirections = false
                    }
                }
            }
        }
    }
    
    private var mapSettingsSheet: some View {
        NavigationView {
            Form {
                Section(header: Text("Weather Layers")) {
                    Toggle("Temperature Heatmap", isOn: $showTemperature)
                    Toggle("Elevation Layer", isOn: $showElevation)
                    Toggle("Wind Particles", isOn: $showWind)
                    Toggle("Hourly Forecast", isOn: $showForecast)
                }
                
                Section(header: Text("Map Type")) {
                    Picker("Mode", selection: $mapStyleManager.mapMode) {
                        ForEach(MapMode.allCases) { mode in
                            Text(mode.rawValue).tag(mode)
                        }
                    }
                    .pickerStyle(SegmentedPickerStyle())
                }
                
                if mapStyleManager.mapMode == .custom {
                    Section(header: Text("Custom Labels")) {
                        Toggle("Show Cities & Neighborhoods", isOn: $mapStyleManager.showCities)
                        Toggle("Show Roads & Highways", isOn: $mapStyleManager.showRoads)
                        Toggle("Show Gas, Hotels & POIs", isOn: $mapStyleManager.showPOIs)
                    }
                } else {
                    Section(footer: Text("Custom label filtering is only available in Standard Map mode. Satellite mode will always show all labels.")) {
                        EmptyView()
                    }
                }
            }
            .navigationTitle("Map Settings")
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Done") {
                        showingMapSettings = false
                    }
                }
            }
        }
    }
}

// MARK: - Elevation Graph

struct ElevationGraphView: View {
    let profile: [ElevationPoint]
    
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Elevation")
                .font(.system(size: 12, weight: .bold))
                .foregroundColor(.white.opacity(0.8))
            
            Chart(profile) { point in
                LineMark(
                    x: .value("Distance", point.distance),
                    y: .value("Elevation", point.elevation)
                )
                .foregroundStyle(.blue)
                
                AreaMark(
                    x: .value("Distance", point.distance),
                    y: .value("Elevation", point.elevation)
                )
                .foregroundStyle(
                    LinearGradient(
                        colors: [.blue.opacity(0.5), .blue.opacity(0.0)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
            }
            .chartXAxis(.hidden)
            .chartYAxis {
                AxisMarks(position: .leading) { _ in
                    AxisValueLabel()
                        .foregroundStyle(.white.opacity(0.6))
                        .font(.system(size: 10))
                }
            }
            // Domain starts at min elevation to exaggerate the curve like Strava
            .chartYScale(domain: .automatic(includesZero: false))
        }
    }
}

// MARK: - Wind particle engine

struct Particle {
    var x: Double
    var y: Double
    var life: Double
    var maxLife: Double
    var localSpeed: Double = 0
    var localDir: Double = 0
}

final class ParticleEngine {
    private(set) var particles: [Particle] = []
    private var lastUpdate: Date?
    private var seededSize: CGSize = .zero

    private let count = 300
    /// Screen points travelled per second per km/h of wind.
    private let pointsPerSecondPerKmh = 4.0
    /// Longest simulated step; a slow frame advances at most this much instead
    /// of freezing the field (the old code skipped any frame over 100 ms).
    private let maxStep = 1.0 / 30.0

    func update(at date: Date, size: CGSize, grid: [WeatherData]) {
        guard size.width > 0, size.height > 0, grid.count == 9 else { return }

        if particles.isEmpty || seededSize != size {
            seed(in: size)
            seededSize = size
        }

        let dt = min(date.timeIntervalSince(lastUpdate ?? date), maxStep)
        lastUpdate = date
        guard dt > 0 else { return }

        for i in particles.indices {
            particles[i].life += dt

            let outOfBounds = particles[i].x < 0 || particles[i].x > size.width
                || particles[i].y < 0 || particles[i].y > size.height

            if particles[i].life > particles[i].maxLife || outOfBounds {
                particles[i].x = Double.random(in: 0...Double(size.width))
                particles[i].y = Double.random(in: 0...Double(size.height))
                particles[i].life = 0
                continue
            }

            let (speed, direction) = sample(x: particles[i].x, y: particles[i].y,
                                            size: size, grid: grid)

            // Meteorological direction is where the wind comes from; -180 turns
            // it into the heading it blows towards, -90 converts a compass
            // bearing into screen space (y grows downwards).
            let radians = (direction - 180 - 90) * .pi / 180.0
            let velocity = speed * pointsPerSecondPerKmh

            particles[i].x += cos(radians) * velocity * dt
            particles[i].y += sin(radians) * velocity * dt
            particles[i].localSpeed = speed
            particles[i].localDir = direction
        }
    }

    private func seed(in size: CGSize) {
        particles = (0..<count).map { _ in
            Particle(x: Double.random(in: 0...Double(size.width)),
                     y: Double.random(in: 0...Double(size.height)),
                     life: Double.random(in: 0...2),
                     maxLife: Double.random(in: 1.5...3.0))
        }
    }

    /// Bilinear interpolation over the 3x3 grid. Grid index is `row * 3 + col`,
    /// matching the sampling order in `Coordinator.mapView(_:idleAt:)`.
    private func sample(x: Double, y: Double,
                        size: CGSize, grid: [WeatherData]) -> (speed: Double, direction: Double) {
        let nx = max(0, min(x / Double(size.width), 1))
        let ny = max(0, min(y / Double(size.height), 1))

        let cx = min(Int(nx * 2.0), 1)
        let cy = min(Int(ny * 2.0), 1)
        let fx = (nx * 2.0) - Double(cx)
        let fy = (ny * 2.0) - Double(cy)

        let topLeft = cy * 3 + cx
        let topRight = topLeft + 1
        let bottomLeft = (cy + 1) * 3 + cx
        let bottomRight = bottomLeft + 1

        func speed(_ i: Int) -> Double { grid[i].current?.wind_speed_10m ?? 0 }
        func direction(_ i: Int) -> Double { grid[i].current?.wind_direction_10m ?? 0 }

        let topSpeed = speed(topLeft) * (1 - fx) + speed(topRight) * fx
        let bottomSpeed = speed(bottomLeft) * (1 - fx) + speed(bottomRight) * fx

        let topDir = direction(topLeft) * (1 - fx) + direction(topRight) * fx
        let bottomDir = direction(bottomLeft) * (1 - fx) + direction(bottomRight) * fx

        return (topSpeed * (1 - fy) + bottomSpeed * fy,
                topDir * (1 - fy) + bottomDir * fy)
    }
}

struct WindOverlayView: View {
    // Plain reference type: TimelineView drives redraws, so there is nothing
    // for SwiftUI to observe.
    @State private var engine = ParticleEngine()
    var windGrid: [WeatherData]

    var body: some View {
        TimelineView(.animation) { timeline in
            Canvas { context, size in
                // Advancing the simulation inside the draw pass keeps it in
                // lockstep with the frame clock.
                engine.update(at: timeline.date, size: size, grid: windGrid)

                for particle in engine.particles {
                    let opacity = sin((particle.life / particle.maxLife) * .pi)
                    let radians = (particle.localDir - 180 - 90) * .pi / 180.0
                    let tailLength = particle.localSpeed * 1.5

                    let head = CGPoint(x: particle.x, y: particle.y)
                    let tail = CGPoint(x: particle.x - cos(radians) * tailLength,
                                       y: particle.y - sin(radians) * tailLength)

                    var path = Path()
                    path.move(to: head)
                    path.addLine(to: tail)

                    let gradient = Gradient(colors: [
                        .white.opacity(opacity * 0.9), // Head
                        .white.opacity(0.0)            // Tail
                    ])
                    
                    context.stroke(path,
                                   with: .linearGradient(gradient, startPoint: head, endPoint: tail),
                                   lineWidth: 1.5)
                }
            }
        }
    }
}

// MARK: - ActivityView (Share Sheet)
struct ActivityView: UIViewControllerRepresentable {
    var activityItems: [Any]
    var applicationActivities: [UIActivity]? = nil
    
    func makeUIViewController(context: UIViewControllerRepresentableContext<ActivityView>) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: activityItems, applicationActivities: applicationActivities)
        return controller
    }
    
    func updateUIViewController(_ uiViewController: UIActivityViewController, context: UIViewControllerRepresentableContext<ActivityView>) {}
}

#Preview {
    ContentView()
}
