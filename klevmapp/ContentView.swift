import SwiftUI
import Charts
import GoogleMaps
import CoreLocation
import MapKit

struct HourlyForecastItem: Identifiable {
    let id: Int
    let timeStr: String
    let temp: Double
    let code: Int
    let speed: Double
    let dir: Double
}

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
                guard shift < 64 else { return nil }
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
            var id = UUID()
            let instruction: String
            let length: Double
            let time: Double
            let begin_shape_index: Int
            
            enum CodingKeys: String, CodingKey {
                case instruction, length, time, begin_shape_index
            }
        }
        struct Leg: Decodable {
            let shape: String   // encoded polyline, precision 6
            let maneuvers: [Maneuver]?
        }
        let summary: Summary
        let legs: [Leg]
    }
    struct Alternate: Decodable {
        let trip: Trip
    }
    let trip: Trip
    let alternates: [Alternate]?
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

struct RouteOption: Identifiable {
    let id = UUID()
    let coordinates: [CLLocationCoordinate2D]
    let maneuvers: [ValhallaResponse.Trip.Maneuver]
    let distanceMeters: Double
    let durationSeconds: Double
}

final class RoutingManager: ObservableObject {
    @Published private(set) var alternateRoutes: [RouteOption] = []
    @Published var activeRouteIndex = 0 {
        didSet {
            guard activeRouteIndex >= 0, activeRouteIndex < alternateRoutes.count else { return }
            fetchElevation(for: alternateRoutes[activeRouteIndex].coordinates)
        }
    }
    
    var routeCoordinates: [CLLocationCoordinate2D] {
        guard activeRouteIndex >= 0, activeRouteIndex < alternateRoutes.count else { return [] }
        return alternateRoutes[activeRouteIndex].coordinates
    }
    var distanceMeters: Double? {
        guard activeRouteIndex >= 0, activeRouteIndex < alternateRoutes.count else { return nil }
        return alternateRoutes[activeRouteIndex].distanceMeters
    }
    var durationSeconds: Double? {
        guard activeRouteIndex >= 0, activeRouteIndex < alternateRoutes.count else { return nil }
        return alternateRoutes[activeRouteIndex].durationSeconds
    }
    var maneuvers: [ValhallaResponse.Trip.Maneuver] {
        guard activeRouteIndex >= 0, activeRouteIndex < alternateRoutes.count else { return [] }
        return alternateRoutes[activeRouteIndex].maneuvers
    }

    @Published private(set) var elevationProfile: [ElevationPoint] = []
    @Published private(set) var maneuversOld: [ValhallaResponse.Trip.Maneuver] = [] // keep to avoid breaking any stray references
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
        alternateRoutes = []
        activeRouteIndex = 0
        elevationProfile = []
        totalAscentMeters = nil
        isLoading = false
        errorMessage = nil
    }

    func fetchRoute(mode: TransportMode, locations: [CLLocationCoordinate2D]) {
        // Supersede any in-flight request so a slow older response cannot land
        // after a newer one.
        task?.cancel()

        guard let costing = mode.costing else {
            clear()
            return
        }
        guard locations.count >= 2 else {
            clear()
            return
        }
        guard let url = Self.makeURL(costing: costing, locations: locations) else {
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
                
                var options: [RouteOption] = []
                let trips = [decoded.trip] + (decoded.alternates?.map { $0.trip } ?? [])
                
                for trip in trips {
                    let shape = trip.legs.flatMap {
                        Polyline.decode($0.shape, precision: 1e6)
                    }
                    if !shape.isEmpty {
                        options.append(RouteOption(
                            coordinates: shape,
                            maneuvers: trip.legs.flatMap { $0.maneuvers ?? [] },
                            distanceMeters: trip.summary.length * 1000,
                            durationSeconds: trip.summary.time
                        ))
                    }
                }
                
                guard !options.isEmpty else { throw RouteError.noRoute }

                guard let self, !Task.isCancelled else { return }
                self.alternateRoutes = options
                self.activeRouteIndex = 0 // Setting this will trigger fetchElevation
                self.isLoading = false
            } catch {
                // A cancelled request was replaced on purpose — not an error.
                guard let self, !Task.isCancelled, !error.isCancellation else { return }
                self.clear()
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
                                locations: [CLLocationCoordinate2D]) -> URL? {
        let payload: [String: Any] = [
            "locations": locations.map { ["lat": $0.latitude, "lon": $0.longitude] },
            "costing": costing,
            "alternates": 2,
            "directions_options": ["units": "kilometers", "language": "en-US"],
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

    func clearPinWeather() {
        pinWeather = nil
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
        if !favorites.contains(where: { $0.latitude == coordinate.latitude && $0.longitude == coordinate.longitude }) {
            let place = FavoritePlace(name: name, latitude: coordinate.latitude, longitude: coordinate.longitude)
            favorites.append(place)
            persist()
        }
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
    
    func updateRegion(_ region: MKCoordinateRegion) {
        completer.region = region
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
    case custom = "Touring"
    case hybrid = "Hybrid"
    case satellite = "Satellite"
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
        manager.allowsBackgroundLocationUpdates = true
        manager.showsBackgroundLocationIndicator = true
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
    @Binding var waypoints: [MapPin]
    @Binding var isAddingWaypoint: Bool
    var alternateRoutes: [RouteOption]
    @Binding var activeRouteIndex: Int
    var elevationProfile: [ElevationPoint]
    var mode: TransportMode
    var mapMode: MapMode
    var mapStyleJSON: String
    var speedBumps: [CLLocationCoordinate2D]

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
        } else if mapMode == .satellite {
            mapView.mapType = .satellite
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

        // Update markers
        if context.coordinator.markers.count != waypoints.count {
            context.coordinator.markers.forEach { $0.map = nil }
            context.coordinator.markers = waypoints.map { wp in
                let marker = GMSMarker(position: wp.coordinate)
                marker.icon = GMSMarker.markerImage(with: .red)
                marker.isDraggable = true
                marker.map = uiView
                return marker
            }
            if let last = waypoints.last {
                uiView.animate(toLocation: last.coordinate)
            }
        } else {
            for (i, wp) in waypoints.enumerated() {
                context.coordinator.markers[i].position = wp.coordinate
            }
        }
        
        // Update speed bumps
        if context.coordinator.speedBumpMarkers.count != speedBumps.count {
            context.coordinator.speedBumpMarkers.forEach { $0.map = nil }
            context.coordinator.speedBumpMarkers = speedBumps.map { coord in
                let marker = GMSMarker(position: coord)
                // Use a yellow triangle for bumps, or a small yellow circle
                marker.icon = GMSMarker.markerImage(with: .yellow)
                marker.title = "Speed Bump"
                marker.map = uiView
                return marker
            }
        } else {
            for (i, coord) in speedBumps.enumerated() {
                context.coordinator.speedBumpMarkers[i].position = coord
            }
        }

        // Routes
        let mainRoute = (activeRouteIndex >= 0 && activeRouteIndex < alternateRoutes.count) ? alternateRoutes[activeRouteIndex].coordinates : []
        
        // Remove old alternate lines if count changed
        if context.coordinator.alternateLines.count != alternateRoutes.count {
            context.coordinator.alternateLines.forEach { $0.map = nil }
            context.coordinator.alternateLines = (0..<alternateRoutes.count).map { _ in
                let line = GMSPolyline()
                line.strokeWidth = 5
                line.isTappable = true
                return line
            }
        }
        
        for (i, option) in alternateRoutes.enumerated() {
            let line = context.coordinator.alternateLines[i]
            let path = GMSMutablePath()
            for coord in option.coordinates { path.add(coord) }
            line.path = path
            line.userData = i // store index for tap handling
            
            if i == activeRouteIndex {
                // Main route styling handled separately below
                line.map = nil
            } else {
                line.strokeColor = .systemGray
                line.zIndex = 90
                line.map = uiView
            }
        }
        
        if mainRoute.count >= 2 {
            if context.coordinator.routeLine == nil {
                let line = GMSPolyline()
                line.strokeWidth = 6
                line.zIndex = 100 // above alternates
                context.coordinator.routeLine = line
            }
            guard let line = context.coordinator.routeLine else { return }

            let routeChanged = !(context.coordinator.lastRoute?.elementsEqual(mainRoute, by: { $0.latitude == $1.latitude && $0.longitude == $1.longitude }) ?? false)
            let elevationChanged = context.coordinator.lastElevationProfile?.count != elevationProfile.count
            
            if routeChanged || elevationChanged {
                context.coordinator.lastRoute = mainRoute
                context.coordinator.lastElevationProfile = elevationProfile
                
                let path = GMSMutablePath()
                for coordinate in mainRoute { path.add(coordinate) }
                line.path = path
                
                // Apply elevation color gradient if available
                if !elevationProfile.isEmpty {
                    let minElev = elevationProfile.map { $0.elevation }.min() ?? 0
                    let maxElev = elevationProfile.map { $0.elevation }.max() ?? 100
                    let range = max(maxElev - minElev, 1.0)
                    
                    var spans: [GMSStyleSpan] = []
                    for i in 0..<(mainRoute.count - 1) {
                        let fraction = Double(i) / Double(mainRoute.count - 1)
                        let floatIndex = fraction * Double(elevationProfile.count - 1)
                        let index1 = Int(floor(floatIndex))
                        let index2 = min(Int(ceil(floatIndex)), elevationProfile.count - 1)
                        
                        let e1 = elevationProfile[index1].elevation
                        let e2 = elevationProfile[index2].elevation
                        let weight = floatIndex - Double(index1)
                        let currentElev = e1 * (1 - weight) + e2 * weight
                        
                        // Color mapping: Blue (low) -> Green -> Yellow -> Red (high)
                        let normalized = (currentElev - minElev) / range
                        let color: UIColor
                        if normalized < 0.33 {
                            let t = CGFloat(normalized / 0.33)
                            color = UIColor(red: 0, green: t, blue: 1.0 - t, alpha: 1)
                        } else if normalized < 0.66 {
                            let t = CGFloat((normalized - 0.33) / 0.33)
                            color = UIColor(red: t, green: 1.0, blue: 0, alpha: 1)
                        } else {
                            let t = CGFloat((normalized - 0.66) / 0.34)
                            color = UIColor(red: 1.0, green: 1.0 - t, blue: 0, alpha: 1)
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
            }
            
            line.map = uiView
        } else {
            context.coordinator.routeLine?.map = nil
        }
        
        // Update Map Style
        let targetMapType: GMSMapViewType
        if mapMode == .hybrid {
            targetMapType = .hybrid
        } else if mapMode == .satellite {
            targetMapType = .satellite
        } else {
            targetMapType = .normal
        }
        
        if uiView.mapType != targetMapType {
            uiView.mapType = targetMapType
        }
        
        if mapMode == .custom {
            if context.coordinator.lastMapStyleJSON != mapStyleJSON {
                context.coordinator.lastMapStyleJSON = mapStyleJSON
                if let style = try? GMSMapStyle(jsonString: mapStyleJSON) {
                    uiView.mapStyle = style
                }
            }
        } else {
            uiView.mapStyle = nil
            context.coordinator.lastMapStyleJSON = nil
        }
        
        if isNavigating {
            if let userLoc = userLocation {
                let camera = GMSCameraPosition.camera(
                    withLatitude: userLoc.coordinate.latitude,
                    longitude: userLoc.coordinate.longitude,
                    zoom: 18,
                    bearing: userLoc.course >= 0 ? userLoc.course : uiView.camera.bearing,
                    viewingAngle: 60
                )
                uiView.animate(to: camera)
            }
        } else if context.coordinator.wasNavigating {
            let camera = GMSCameraPosition.camera(
                withLatitude: uiView.camera.target.latitude,
                longitude: uiView.camera.target.longitude,
                zoom: uiView.camera.zoom,
                bearing: 0,
                viewingAngle: 0
            )
            uiView.animate(to: camera)
        }
        context.coordinator.wasNavigating = isNavigating
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    final class Coordinator: NSObject, GMSMapViewDelegate {
        var parent: GoogleMapView
        var topoLayer: GMSURLTileLayer?
        var tempLayer: GMSURLTileLayer?
        var markers: [GMSMarker] = []
        var speedBumpMarkers: [GMSMarker] = []
        var routeLine: GMSPolyline?
        var alternateLines: [GMSPolyline] = []
        var wasNavigating = false
        var lastRoute: [CLLocationCoordinate2D]?
        var lastElevationProfile: [ElevationPoint]?
        var lastMapStyleJSON: String?
        var lastMapMode: MapMode?

        init(_ parent: GoogleMapView) {
            self.parent = parent
        }

        func mapView(_ mapView: GMSMapView, didTapAt coordinate: CLLocationCoordinate2D) {
            if parent.isAddingWaypoint {
                parent.waypoints.append(MapPin(coordinate))
                parent.isAddingWaypoint = false
            } else {
                if parent.waypoints.count <= 1 {
                    parent.waypoints = [MapPin(coordinate)]
                }
            }
        }
        
        func mapView(_ mapView: GMSMapView, didEndDragging marker: GMSMarker) {
            if let index = markers.firstIndex(of: marker) {
                parent.waypoints[index] = MapPin(marker.position)
            }
        }
        
        func mapView(_ mapView: GMSMapView, didTap overlay: GMSOverlay) {
            if let polyline = overlay as? GMSPolyline, let index = polyline.userData as? Int {
                parent.activeRouteIndex = index
            }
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
    @StateObject private var tourRecorder = TourRecorder()
    @StateObject private var speedBumpManager = SpeedBumpManager()

    @State private var showElevation = false
    @State private var showTemperature = false
    @State private var showWind = true
    @State private var showForecast = true

    @State private var waypoints: [MapPin] = []
    @State private var isAddingWaypoint = false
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

    private var mainZStack: some View {
        ZStack(alignment: .topLeading) {
            mapLayer

            if isNavigating, !routingManager.maneuvers.isEmpty {
                navigationOverlay
            }

            if showWind, weatherManager.windGrid.count == 9 {
                WindOverlayView(windGrid: weatherManager.windGrid)
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
            }
            
            if tourRecorder.state != .stopped {
                tourRecorderOverlay
            }

            if !isNavigating {
                nonNavigatingOverlay
                controlsLayer
            }
        }
    }

    var body: some View {
        mainZStack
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
            handleLocationUpdate(newLocation)
        }
        .onChange(of: waypoints) { _, newWaypoints in
            handleWaypointsUpdate(newWaypoints)
        }
        .onChange(of: transportMode) { _, _ in
            calculateRoute()
        }
    }

    private func handleLocationUpdate(_ newLocation: CLLocation?) {
        guard let location = newLocation else { return }
        
        tourRecorder.processNewLocation(location)
        searchManager.updateRegion(MKCoordinateRegion(center: location.coordinate, latitudinalMeters: 50000, longitudinalMeters: 50000))

        if isNavigating, currentManeuverIndex < routingManager.maneuvers.count {
            let maneuver = routingManager.maneuvers[currentManeuverIndex]
            if maneuver.begin_shape_index < routingManager.routeCoordinates.count {
                let coord = routingManager.routeCoordinates[maneuver.begin_shape_index]
                let target = CLLocation(latitude: coord.latitude, longitude: coord.longitude)
                let distance = location.distance(from: target)
                if distance < 25 {
                    if currentManeuverIndex < routingManager.maneuvers.count - 1 {
                        currentManeuverIndex += 1
                    } else {
                        isNavigating = false
                        currentManeuverIndex = 0
                    }
                }
            }
        }

        if !hasDroppedInitialPin, waypoints.isEmpty {
            hasDroppedInitialPin = true
            waypoints = [MapPin(location.coordinate)]
            return
        }

        if transportMode != .none, !waypoints.isEmpty,
           routingManager.routeCoordinates.isEmpty, !routingManager.isLoading {
            calculateRoute()
        }
    }

    private func handleWaypointsUpdate(_ newWaypoints: [MapPin]) {
        guard let last = newWaypoints.last else {
            weatherManager.clearPinWeather()
            routingManager.clear()
            return
        }
        weatherManager.fetchPinWeather(coordinate: last.coordinate)
        
        if transportMode != .none {
            calculateRoute()
        } else {
            routingManager.clear()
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

    private var nonNavigatingOverlay: some View {
        VStack(alignment: .leading, spacing: 0) {
            searchOverlay
                .padding(.bottom, 10)

            transportPicker

            if !waypoints.isEmpty {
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
    }

    private var mapLayer: some View {
        GoogleMapView(
            showElevation: $showElevation,
            showTemperature: $showTemperature,
            showWind: $showWind,
            isNavigating: $isNavigating,
            userLocation: locationManager.location,
            onGridUpdate: { coords in 
                weatherManager.fetchWindGrid(coords: coords)
                speedBumpManager.fetchBumps(in: coords)
            },
            waypoints: $waypoints,
            isAddingWaypoint: $isAddingWaypoint,
            alternateRoutes: routingManager.alternateRoutes,
            activeRouteIndex: $routingManager.activeRouteIndex,
            elevationProfile: routingManager.elevationProfile,
            mode: transportMode,
            mapMode: mapStyleManager.mapMode,
            mapStyleJSON: mapStyleManager.jsonStyle,
            speedBumps: speedBumpManager.bumps
        )
        .edgesIgnoringSafeArea(.all)
    }
    
    private var tourRecorderOverlay: some View {
        VStack {
            HStack {
                Spacer()
                VStack(spacing: 4) {
                    Text(formatDuration(tourRecorder.liveDuration))
                        .font(.title2.bold().monospacedDigit())
                    Text(formatDistance(tourRecorder.liveDistance))
                        .font(.headline)
                }
                .padding()
                .background(Color.black.opacity(0.75))
                .foregroundColor(.white)
                .cornerRadius(12)
                .padding(.top, 50)
                Spacer()
            }
            Spacer()
        }
        .zIndex(2)
    }
    
    private var controlsLayer: some View {
        VStack {
            Spacer()
            HStack(alignment: .bottom) {
                Spacer()
                if showTemperature {
                    temperatureLegend
                        .padding(.trailing, 8)
                }
                
                VStack(spacing: 16) {
                    Button {
                        if let loc = locationManager.location {
                            if tourRecorder.state == .stopped {
                                tourRecorder.startRecording(at: loc)
                            } else if tourRecorder.state == .recording {
                                tourRecorder.pauseRecording()
                            } else {
                                tourRecorder.resumeRecording()
                            }
                        }
                    } label: {
                        Image(systemName: tourRecorder.state == .stopped ? "record.circle" : (tourRecorder.state == .recording ? "pause.circle.fill" : "play.circle.fill"))
                            .font(.title)
                            .frame(width: 50, height: 50)
                            .background(Color.white)
                            .foregroundColor(tourRecorder.state == .recording ? .red : .blue)
                            .clipShape(Circle())
                            .shadow(radius: 4)
                    }
                    
                    if tourRecorder.state != .stopped {
                        Button {
                            tourRecorder.stopRecording()
                        } label: {
                            Image(systemName: "stop.circle.fill")
                                .font(.title)
                                .frame(width: 50, height: 50)
                                .background(Color.white)
                                .foregroundColor(.black)
                                .clipShape(Circle())
                                .shadow(radius: 4)
                        }
                    }
                    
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
            
            HStack {
                attribution
                Spacer()
            }
        }
        .zIndex(1)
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
                .padding(.trailing, 60)

                if !isInfoCardMinimized {
                    if showForecast {
                        if let hourly = weatherManager.pinWeather?.hourly, !hourlyForecastItems.isEmpty {
                            
                            Divider().background(Color.white.opacity(0.3))
                            
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 16) {
                                    ForEach(hourlyForecastItems) { item in
                                        let hour = String(item.timeStr.suffix(5))
                                        
                                        VStack(spacing: 4) {
                                            Text(hour).font(.system(size: 10)).foregroundColor(.white.opacity(0.8))
                                            Image(systemName: hourly.icon(for: item.code)).foregroundColor(.white).font(.system(size: 14))
                                            Text("\(Int(item.temp))°").font(.system(size: 12, weight: .bold)).foregroundColor(.white)
                                            HStack(spacing: 2) {
                                                Image(systemName: "location.north.fill")
                                                    .rotationEffect(.degrees(item.dir - 180))
                                                    .foregroundColor(.white)
                                                    .font(.system(size: 8))
                                                Text("\(Int(item.speed))").font(.system(size: 9)).foregroundColor(.white.opacity(0.8))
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
                          let _ = routingManager.durationSeconds {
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
                            searchManager.searchQuery = ""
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
            
            if !isInfoCardMinimized {
                if !routingManager.elevationProfile.isEmpty {
                    Divider().background(Color.white.opacity(0.3))
                    ElevationGraphView(profile: routingManager.elevationProfile)
                        .frame(height: 100)
                        .padding(.top, 4)
                }
            
            Divider().background(Color.white.opacity(0.3))
            HStack {
                Button {
                    if let last = waypoints.last {
                        favoritesManager.savePlace(name: "Saved Location", coordinate: last.coordinate)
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
                
                Button {
                    isAddingWaypoint = true
                } label: {
                    HStack {
                        Image(systemName: "plus.circle.fill")
                        Text(isAddingWaypoint ? "Tap map..." : "Add Stop")
                    }
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(isAddingWaypoint ? .orange : .white)
                }
                
                Spacer()
                
                if !waypoints.isEmpty {
                    Button {
                        waypoints.removeLast()
                    } label: {
                        HStack {
                            Image(systemName: "arrow.uturn.backward.circle.fill")
                            Text("Undo Stop")
                        }
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(.red)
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
            }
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
                    waypoints = []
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
                        Color(red: 160/255, green: 0/255, blue: 0/255),    // 50 C
                        Color(red: 220/255, green: 20/255, blue: 20/255),  // 40 C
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
                    Text("50°").offset(x: 16, y: -4)
                    Text("30°").offset(x: 16, y: 120 * (2.0/9.0) - 4)
                    Text("10°").offset(x: 16, y: 120 * (5.0/9.0) - 4)
                    Text("-10°").offset(x: 16, y: 120 * (7.0/9.0) - 4)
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
        Text("© OpenStreetMap · OpenTopoMap · Valhalla · OpenWeather")
            .font(.system(size: 9))
            .foregroundColor(.white)
            .lineLimit(1)
            .minimumScaleFactor(0.7)
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
            .background(Color.black.opacity(0.4))
            .cornerRadius(4)
            .padding(.bottom, 24)
            .padding(.leading, 8)
    }
    
    private var navigationOverlay: some View {
        VStack(spacing: 0) {
            let maneuver = routingManager.maneuvers[min(currentManeuverIndex, routingManager.maneuvers.count - 1)]
            HStack {
                VStack(alignment: .leading, spacing: 4) {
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

    // MARK: - Components

    private var statusMessage: String? {
        routingManager.errorMessage ?? locationManager.errorMessage ?? weatherManager.errorMessage
    }

    private func calculateRoute() {
        guard let origin = locationManager.location?.coordinate else {
            // No fix yet; the location onChange will not re-fire for this, so
            // the card explains why via `locationManager.isAuthorized`.
            return
        }
        if waypoints.isEmpty {
            routingManager.clear()
            return
        }
        var locations = [origin]
        locations.append(contentsOf: waypoints.map { $0.coordinate })
        routingManager.fetchRoute(mode: transportMode, locations: locations)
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
            .padding(.top, 16)
            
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
                                waypoints = [MapPin(coordinate)]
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
                        waypoints = [MapPin(place.coordinate)]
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
                
                Section(header: Text("Road Data")) {
                    Toggle("Show Speed Bumps", isOn: $speedBumpManager.isEnabled)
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

    private var hourlyForecastItems: [HourlyForecastItem] {
        guard let hourly = weatherManager.pinWeather?.hourly,
              let times = hourly.time,
              let temps = hourly.temperature_2m,
              let codes = hourly.weathercode,
              let windSpeeds = hourly.wind_speed_10m,
              let windDirs = hourly.wind_direction_10m else { return [] }
        
        let limit = min(times.count, 24)
        return (0..<limit).map { i in
            HourlyForecastItem(
                id: i,
                timeStr: times[i],
                temp: temps[i],
                code: codes[i],
                speed: windSpeeds[i],
                dir: windDirs[i]
            )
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
