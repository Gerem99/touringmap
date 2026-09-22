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
    case parkAndWalk = "park_and_walk"
    case walking = "walking"
    case cycling = "cycling"

    var id: String { rawValue }

    var icon: String {
        switch self {
        case .none: return "xmark"
        case .driving: return "car.fill"
        case .parkAndWalk: return "figure.walk.arrival" // Shows a person arriving (looks like a park and walk)
        case .walking: return "figure.walk"
        case .cycling: return "bicycle"
        }
    }
    


    /// Valhalla costing model. `nil` means "no routing".
    var costing: String? {
        switch self {
        case .none: return nil
        case .driving: return "auto"
        case .parkAndWalk: return "auto" // Initially auto, we manually branch it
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
            let type: Int?
            
            enum CodingKeys: String, CodingKey {
                case instruction, length, time, begin_shape_index, type
            }
            
            var systemImageName: String {
                guard let t = type else { return "arrow.up" }
                switch t {
                case 4, 5, 6: return "mappin.circle.fill"
                case 9, 18, 20, 23: return "arrow.up.right"
                case 10, 11: return "arrow.turn.up.right"
                case 12: return "arrow.uturn.right"
                case 13: return "arrow.uturn.left"
                case 14, 15: return "arrow.turn.up.left"
                case 16, 19, 21, 24: return "arrow.up.left"
                case 26, 27: return "arrow.2.squarepath"
                default: return "arrow.up"
                }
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

struct OSRMResponse: Decodable {
    struct Route: Decodable {
        struct Leg: Decodable {
            struct Step: Decodable {
                struct Maneuver: Decodable {
                    let type: String?
                    let modifier: String?
                }
                let maneuver: Maneuver?
                let name: String?
                let distance: Double
                let duration: Double
                let geometry: GeoJSONGeometry?
                
                struct GeoJSONGeometry: Decodable {
                    let coordinates: [[Double]]
                }
            }
            let steps: [Step]?
            let distance: Double
            let duration: Double
        }
        struct Geometry: Decodable {
            let coordinates: [[Double]]
        }
        let legs: [Leg]
        let distance: Double
        let duration: Double
        let geometry: Geometry?
    }
    let code: String
    let routes: [Route]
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

@MainActor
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
    @Published private(set) var totalAscentMeters: Double?
    @Published private(set) var remainingDistanceMeters: Double?
    @Published private(set) var remainingDurationSeconds: Double?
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
        remainingDistanceMeters = nil
        remainingDurationSeconds = nil
        isLoading = false
        errorMessage = nil
    }

    func updateProgress(userLocation: CLLocation) {
        let coords = routeCoordinates
        guard coords.count >= 2,
              let totalDist = distanceMeters,
              let totalDuration = durationSeconds,
              totalDist > 0 else {
            remainingDistanceMeters = nil
            remainingDurationSeconds = nil
            return
        }
        
        // Find closest point along the route polyline
        var minDistance = Double.infinity
        var closestIndex = 0
        
        for (i, coord) in coords.enumerated() {
            let loc = CLLocation(latitude: coord.latitude, longitude: coord.longitude)
            let d = userLocation.distance(from: loc)
            if d < minDistance {
                minDistance = d
                closestIndex = i
            }
        }
        
        // If user is within reasonable corridor of the route (< 500m)
        if minDistance < 500 {
            var remainingDist: Double = 0
            if closestIndex < coords.count - 1 {
                for i in closestIndex..<(coords.count - 1) {
                    let p1 = CLLocation(latitude: coords[i].latitude, longitude: coords[i].longitude)
                    let p2 = CLLocation(latitude: coords[i+1].latitude, longitude: coords[i+1].longitude)
                    remainingDist += p1.distance(from: p2)
                }
            }
            
            // Check arrival proximity to destination
            if let dest = coords.last {
                let destLoc = CLLocation(latitude: dest.latitude, longitude: dest.longitude)
                if userLocation.distance(from: destLoc) < 30 {
                    remainingDist = 0
                }
            }
            
            let clampedRemainingDist = max(0, min(remainingDist, totalDist))
            let fraction = clampedRemainingDist / totalDist
            let remainingDuration = max(0, totalDuration * fraction)
            
            self.remainingDistanceMeters = clampedRemainingDist
            self.remainingDurationSeconds = remainingDuration
        }
    }

    private static var routeCache: [String: [RouteOption]] = [:]
    private static var elevationCache: [String: [ElevationPoint]] = [:]

    private static func makeRequest(url: URL, timeout: TimeInterval = 8.0) -> URLRequest {
        var request = URLRequest(url: url)
        request.timeoutInterval = timeout
        request.cachePolicy = .useProtocolCachePolicy
        request.setValue("Klevmapp/1.0 (iOS)", forHTTPHeaderField: "User-Agent")
        request.setValue("gzip, deflate", forHTTPHeaderField: "Accept-Encoding")
        return request
    }

    private static func routeCacheKey(mode: TransportMode, locations: [CLLocationCoordinate2D]) -> String {
        let locs = locations.map { String(format: "%.4f,%.4f", $0.latitude, $0.longitude) }.joined(separator: ":")
        return "\(mode.rawValue)_\(locs)"
    }

    private func fetchRouteOptions(mode: TransportMode, locations: [CLLocationCoordinate2D]) async throws -> [RouteOption] {
        guard let costing = mode.costing else { throw RouteError.noRoute }
        let key = Self.routeCacheKey(mode: mode, locations: locations)
        
        // 1. Check in-memory route cache (instant in poor coverage)
        if let cached = Self.routeCache[key], !cached.isEmpty {
            return cached
        }
        
        // 2. Try Valhalla first
        do {
            let options = try await fetchValhallaOptions(costing: costing, locations: locations)
            Self.routeCache[key] = options
            return options
        } catch {
            guard !Task.isCancelled else { throw error }
            // 3. Fallback to OSRM
            do {
                let options = try await fetchOSRMOptions(mode: mode, locations: locations)
                Self.routeCache[key] = options
                return options
            } catch {
                // If network failed but we have any older cache for these endpoints, return it
                if let cached = Self.routeCache[key] {
                    return cached
                }
                throw error
            }
        }
    }

    func fetchRoute(mode: TransportMode, locations: [CLLocationCoordinate2D]) {
        // Supersede any in-flight request so a slow older response cannot land
        // after a newer one.
        task?.cancel()

        guard mode.costing != nil else {
            clear()
            return
        }
        guard locations.count >= 2 else {
            clear()
            return
        }

        isLoading = true
        errorMessage = nil

        task = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                if mode == .parkAndWalk {
                    // Step 1: Auto Route
                    let autoOptions = try await self.fetchRouteOptions(mode: .driving, locations: locations)
                    guard let primaryAuto = autoOptions.first else { throw RouteError.noRoute }
                    guard let parkingCoord = primaryAuto.coordinates.last else { throw RouteError.noRoute }
                    
                    // Step 2: Pedestrian Route from Parking to final destination
                    let pedestrianOptions = try await self.fetchRouteOptions(mode: .walking, locations: [parkingCoord, locations.last!])
                    guard let primaryPedestrian = pedestrianOptions.first else { throw RouteError.noRoute }
                    
                    // Step 3: Combine
                    let combinedCoordinates = primaryAuto.coordinates + primaryPedestrian.coordinates
                    
                    let parkManeuver = ValhallaResponse.Trip.Maneuver(
                        id: UUID(),
                        instruction: "Park your car and continue on foot",
                        length: 0,
                        time: 0,
                        begin_shape_index: primaryAuto.coordinates.count - 1,
                        type: 4 // destination icon
                    )
                    
                    let adjustedPedestrianManeuvers = primaryPedestrian.maneuvers.map { m -> ValhallaResponse.Trip.Maneuver in
                        return ValhallaResponse.Trip.Maneuver(
                            id: UUID(),
                            instruction: m.instruction,
                            length: m.length,
                            time: m.time,
                            begin_shape_index: m.begin_shape_index + primaryAuto.coordinates.count,
                            type: m.type
                        )
                    }
                    
                    let combinedManeuvers = primaryAuto.maneuvers + [parkManeuver] + adjustedPedestrianManeuvers
                    
                    let combinedOption = RouteOption(
                        coordinates: combinedCoordinates,
                        maneuvers: combinedManeuvers,
                        distanceMeters: primaryAuto.distanceMeters + primaryPedestrian.distanceMeters,
                        durationSeconds: primaryAuto.durationSeconds + primaryPedestrian.durationSeconds
                    )
                    
                    guard !Task.isCancelled else { return }
                    self.alternateRoutes = [combinedOption]
                    self.activeRouteIndex = 0
                    self.isLoading = false
                    
                } else {
                    let options = try await self.fetchRouteOptions(mode: mode, locations: locations)
                    
                    guard !Task.isCancelled else { return }
                    self.alternateRoutes = options
                    self.activeRouteIndex = 0 // Setting this will trigger fetchElevation
                    self.isLoading = false
                }
            } catch {
                // A cancelled request was replaced on purpose — not an error.
                guard !Task.isCancelled, !error.isCancellation else { return }
                self.isLoading = false
                self.errorMessage = RouteError.describe(error)
                if self.alternateRoutes.isEmpty {
                    self.clear()
                }
            }
        }
    }

    private func fetchValhallaOptions(costing: String, locations: [CLLocationCoordinate2D]) async throws -> [RouteOption] {
        guard let url = Self.makeURL(costing: costing, locations: locations) else {
            throw URLError(.badURL)
        }
        
        let request = Self.makeRequest(url: url, timeout: 8.0)
        let (data, response) = try await URLSession.shared.data(for: request)
        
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
        return options
    }

    private func fetchOSRMOptions(mode: TransportMode, locations: [CLLocationCoordinate2D]) async throws -> [RouteOption] {
        let profile: String
        switch mode {
        case .walking: profile = "routed-foot"
        case .cycling: profile = "routed-bike"
        default: profile = "routed-car"
        }
        
        let coordsString = locations.map { "\($0.longitude),\($0.latitude)" }.joined(separator: ";")
        guard let url = URL(string: "https://routing.openstreetmap.de/\(profile)/route/v1/driving/\(coordsString)?overview=full&geometries=geojson&steps=true&alternatives=true") else {
            throw URLError(.badURL)
        }
        
        let request = Self.makeRequest(url: url, timeout: 12.0)
        let (data, response) = try await URLSession.shared.data(for: request)
        
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw RouteError.server(status: (response as? HTTPURLResponse)?.statusCode ?? -1)
        }
        
        let decoded = try JSONDecoder().decode(OSRMResponse.self, from: data)
        guard decoded.code == "Ok", !decoded.routes.isEmpty else {
            throw RouteError.noRoute
        }
        
        var options: [RouteOption] = []
        for route in decoded.routes {
            var coords: [CLLocationCoordinate2D] = []
            if let geoCoords = route.geometry?.coordinates {
                coords = geoCoords.compactMap { pair in
                    guard pair.count >= 2 else { return nil }
                    return CLLocationCoordinate2D(latitude: pair[1], longitude: pair[0])
                }
            }
            
            var maneuvers: [ValhallaResponse.Trip.Maneuver] = []
            var currentShapeIndex = 0
            
            for leg in route.legs {
                if let steps = leg.steps {
                    for step in steps {
                        let (instruction, vType) = Self.makeOSRMInstruction(maneuver: step.maneuver, name: step.name)
                        let maneuver = ValhallaResponse.Trip.Maneuver(
                            id: UUID(),
                            instruction: instruction,
                            length: step.distance / 1000.0,
                            time: step.duration,
                            begin_shape_index: currentShapeIndex,
                            type: vType
                        )
                        maneuvers.append(maneuver)
                        if let stepCoords = step.geometry?.coordinates {
                            currentShapeIndex += stepCoords.count
                        }
                    }
                }
            }
            
            if !coords.isEmpty {
                options.append(RouteOption(
                    coordinates: coords,
                    maneuvers: maneuvers,
                    distanceMeters: route.distance,
                    durationSeconds: route.duration
                ))
            }
        }
        
        guard !options.isEmpty else { throw RouteError.noRoute }
        return options
    }

    private static func makeOSRMInstruction(maneuver: OSRMResponse.Route.Leg.Step.Maneuver?, name: String?) -> (String, Int) {
        let type = maneuver?.type ?? ""
        let modifier = maneuver?.modifier ?? ""
        let street = (name?.isEmpty == false) ? " onto \(name!)" : ""
        
        var instruction = "Continue"
        var valhallaType = 0
        
        if type == "depart" {
            instruction = "Head \(modifier)" + street
            valhallaType = 1
        } else if type == "arrive" {
            instruction = "You have arrived at your destination"
            valhallaType = 4
        } else if type == "turn" {
            if modifier.contains("left") {
                instruction = "Turn left" + street
                valhallaType = 15
            } else if modifier.contains("right") {
                instruction = "Turn right" + street
                valhallaType = 10
            } else if modifier.contains("uturn") {
                instruction = "Make a U-turn" + street
                valhallaType = 12
            } else {
                instruction = "Turn \(modifier)" + street
                valhallaType = 10
            }
        } else if type == "new name" || type == "continue" {
            instruction = "Continue" + street
            valhallaType = 8
        } else {
            instruction = "\(type.capitalized) \(modifier)" + street
            valhallaType = 0
        }
        return (instruction.trimmingCharacters(in: .whitespaces), valhallaType)
    }

    private func fetchElevation(for route: [CLLocationCoordinate2D]) {
        elevationTask?.cancel()
        elevationProfile = []
        totalAscentMeters = nil
        
        // Sample 25 points to cut data transfer by 50% while preserving smoothness
        let sampleCount = min(25, route.count)
        guard sampleCount > 0 else { return }
        
        let step = Double(route.count - 1) / Double(max(1, sampleCount - 1))
        var sampledCoords: [CLLocationCoordinate2D] = []
        for i in 0..<sampleCount {
            let index = min(Int(round(Double(i) * step)), route.count - 1)
            sampledCoords.append(route[index])
        }
        
        let lats = sampledCoords.map { String(format: "%.4f", $0.latitude) }.joined(separator: ",")
        let lons = sampledCoords.map { String(format: "%.4f", $0.longitude) }.joined(separator: ",")
        let cacheKey = "\(lats)|\(lons)"
        
        if let cached = Self.elevationCache[cacheKey] {
            self.elevationProfile = cached
            calculateTotalAscent(from: cached)
            return
        }
        
        guard let url = URL(string: "https://api.open-meteo.com/v1/elevation?latitude=\(lats)&longitude=\(lons)") else { return }
        
        elevationTask = Task { @MainActor [weak self] in
            do {
                let request = Self.makeRequest(url: url, timeout: 8.0)
                let (data, response) = try await URLSession.shared.data(for: request)
                guard !Task.isCancelled else { return }
                guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { return }
                
                let decoded = try JSONDecoder().decode(ElevationResponse.self, from: data)
                guard let self, !Task.isCancelled else { return }
                
                // Smooth the data (3-point moving average)
                let rawElevs = decoded.elevation
                var smoothedElevs: [Double] = []
                for i in 0..<rawElevs.count {
                    let start = max(0, i - 1)
                    let end = min(rawElevs.count - 1, i + 1)
                    var sum = 0.0
                    for j in start...end { sum += rawElevs[j] }
                    smoothedElevs.append(sum / Double(end - start + 1))
                }
                
                var points: [ElevationPoint] = []
                let totalDist = self.distanceMeters ?? 0
                for (i, elev) in smoothedElevs.enumerated() {
                    let fraction = Double(i) / Double(max(1, sampleCount - 1))
                    points.append(ElevationPoint(distance: totalDist * fraction, elevation: elev))
                }
                
                Self.elevationCache[cacheKey] = points
                self.elevationProfile = points
                self.calculateTotalAscent(from: points)
            } catch {
                // Keep UI smooth even in poor coverage
            }
        }
    }

    private func calculateTotalAscent(from points: [ElevationPoint]) {
        var ascent = 0.0
        for i in 1..<points.count {
            let diff = points[i].elevation - points[i-1].elevation
            if diff > 0 { ascent += diff }
        }
        self.totalAscentMeters = ascent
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

@MainActor
final class WeatherManager: ObservableObject {
    @Published private(set) var pinWeather: WeatherData?
    @Published private(set) var windGrid: [WeatherData] = []   // 9 points
    /// The pin's weather could not be loaded, even after retrying. Shown in
    /// the info card with a retry button rather than in the red status banner,
    /// which is for problems that stop routing.
    @Published private(set) var pinWeatherFailed = false

    /// Last pin asked for, so the card's retry button can ask again.
    private var pinCoordinate: CLLocationCoordinate2D?

    private var pinTask: Task<Void, Never>?
    private var gridTask: Task<Void, Never>?

    // In-memory caches to minimize data consumption in poor coverage
    private var pinWeatherCache: [String: (data: WeatherData, timestamp: Date)] = [:]
    private var lastGridCenter: CLLocationCoordinate2D?
    private var lastGridTime: Date = .distantPast

    private let gridDebounce = Duration.milliseconds(1200)

    deinit {
        pinTask?.cancel()
        gridTask?.cancel()
    }

    func clearPinWeather() {
        pinTask?.cancel()
        pinWeather = nil
        pinWeatherFailed = false
        pinCoordinate = nil
    }

    func retryPinWeather() {
        guard let coordinate = pinCoordinate else { return }
        fetchPinWeather(coordinate: coordinate)
    }

    func fetchPinWeather(coordinate: CLLocationCoordinate2D) {
        pinTask?.cancel()
        pinCoordinate = coordinate
        pinWeatherFailed = false
        let cacheKey = String(format: "%.3f,%.3f", coordinate.latitude, coordinate.longitude)
        
        // Return cached pin weather if fetched within last 20 minutes (0 network bytes)
        if let cached = pinWeatherCache[cacheKey], Date().timeIntervalSince(cached.timestamp) < 1200 {
            self.pinWeather = cached.data
            return
        }
        
        let query = "latitude=\(String(format: "%.4f", coordinate.latitude))&longitude=\(String(format: "%.4f", coordinate.longitude))"
        guard let url = URL(string: "https://api.open-meteo.com/v1/forecast?\(query)"
                            + "&current=temperature_2m,wind_speed_10m,wind_direction_10m"
                            + "&hourly=temperature_2m,weathercode,wind_speed_10m,wind_direction_10m&forecast_hours=24"
                            // Hourly times in the pin's local time; without this they are
                            // UTC, and every label was 3 hours early in Egypt.
                            + "&timezone=auto") else { return }

        pinTask = Task { @MainActor [weak self] in
            do {
                let decoded: WeatherData = try await Self.loadRetrying(url)
                guard let self, !Task.isCancelled else { return }
                self.pinWeatherCache[cacheKey] = (decoded, Date())
                self.pinWeather = decoded
            } catch {
                guard let self, !Task.isCancelled, !error.isCancellation else { return }
                if let cached = self.pinWeatherCache[cacheKey] {
                    self.pinWeather = cached.data
                } else {
                    self.pinWeatherFailed = true
                }
            }
        }
    }

    func fetchWindGrid(coords: [CLLocationCoordinate2D]) {
        gridTask?.cancel()
        guard coords.count == 9 else { return }

        let center = coords[4]
        let now = Date()
        
        // Skip network fetch if user is in roughly the same area (< 15 km) and updated < 15 mins ago
        if let last = lastGridCenter, !windGrid.isEmpty {
            let loc1 = CLLocation(latitude: last.latitude, longitude: last.longitude)
            let loc2 = CLLocation(latitude: center.latitude, longitude: center.longitude)
            if loc1.distance(from: loc2) < 15000 && now.timeIntervalSince(lastGridTime) < 900 {
                return
            }
        }

        let lats = coords.map { String(format: "%.3f", max(-90, min(90, $0.latitude))) }
            .joined(separator: ",")
        let lons = coords.map { String(format: "%.3f", max(-180, min(180, $0.longitude))) }
            .joined(separator: ",")
        guard let url = URL(string: "https://api.open-meteo.com/v1/forecast?"
                            + "latitude=\(lats)&longitude=\(lons)"
                            + "&current=temperature_2m,wind_speed_10m,wind_direction_10m") else { return }

        gridTask = Task { @MainActor [weak self] in
            guard let debounce = self?.gridDebounce else { return }
            try? await Task.sleep(for: debounce)
            guard !Task.isCancelled else { return }
            do {
                let decoded: [WeatherData] = try await Self.loadRetrying(url)
                guard let self, !Task.isCancelled, decoded.count == 9 else { return }
                self.windGrid = decoded
                self.lastGridCenter = center
                self.lastGridTime = Date()
            } catch {
                // Keep ambient layer without interrupting user
            }
        }
    }

    /// `load`, retried after 2 s and then 6 s on network failures.
    ///
    /// At launch this request competes with map, terrain and speed-bump
    /// downloads, and on a weak signal the first TLS handshake alone takes
    /// seconds; a single short attempt regularly failed. Cancellation (a newer
    /// request superseded this one) and bad data are not retried.
    private static func loadRetrying<T: Decodable>(_ url: URL, attempts: Int = 3) async throws -> T {
        var delay = Duration.seconds(2)
        var attempt = 1
        while true {
            do {
                return try await load(url)
            } catch {
                guard attempt < attempts, !error.isCancellation, !(error is DecodingError) else { throw error }
                try await Task.sleep(for: delay)   // throws if the task is cancelled meanwhile
                delay *= 3
                attempt += 1
            }
        }
    }

    private static func load<T: Decodable>(_ url: URL) async throws -> T {
        var request = URLRequest(url: url)
        request.timeoutInterval = 20.0
        request.cachePolicy = .useProtocolCachePolicy
        request.setValue("Klevmapp/1.0 (iOS)", forHTTPHeaderField: "User-Agent")
        request.setValue("gzip, deflate", forHTTPHeaderField: "Accept-Encoding")
        let (data, response) = try await URLSession.shared.data(for: request)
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

@MainActor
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

// MARK: - Location History Models & Manager

struct HistoryItem: Codable, Identifiable {
    var id = UUID()
    var name: String
    var latitude: Double
    var longitude: Double
    var date: Date
    
    var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }
}

@MainActor
final class LocationHistoryManager: ObservableObject {
    @Published var history: [HistoryItem] = []
    
    init() {
        load()
    }
    
    func addEntry(name: String, coordinate: CLLocationCoordinate2D) {
        // Avoid adding duplicate entries for the same location within 50 meters
        if let first = history.first,
           abs(first.latitude - coordinate.latitude) < 0.0005 && abs(first.longitude - coordinate.longitude) < 0.0005 {
            return
        }
        let item = HistoryItem(name: name, latitude: coordinate.latitude, longitude: coordinate.longitude, date: Date())
        history.insert(item, at: 0)
        if history.count > 50 {
            history = Array(history.prefix(50))
        }
        persist()
    }
    
    func deleteEntry(at offsets: IndexSet) {
        history.remove(atOffsets: offsets)
        persist()
    }
    
    func clearAll() {
        history.removeAll()
        persist()
    }
    
    private func load() {
        if let data = UserDefaults.standard.data(forKey: "LocationHistoryItems"),
           let decoded = try? JSONDecoder().decode([HistoryItem].self, from: data) {
            history = decoded
        }
    }
    
    private func persist() {
        if let encoded = try? JSONEncoder().encode(history) {
            UserDefaults.standard.set(encoded, forKey: "LocationHistoryItems")
        }
    }
}

// MARK: - Search Manager

@MainActor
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
        manager.desiredAccuracy = kCLLocationAccuracyBestForNavigation
        manager.distanceFilter = 5.0
        manager.allowsBackgroundLocationUpdates = true
        manager.showsBackgroundLocationIndicator = true
        manager.activityType = .automotiveNavigation
        authorizationStatus = manager.authorizationStatus
        manager.requestWhenInUseAuthorization()
    }

    /// While navigating, iOS must not pause updates when the car stops (a
    /// checkpoint, a queue): once paused in the background they only resume
    /// when the app is brought to the foreground. Outside navigation, letting
    /// iOS pause saves battery.
    func setNavigating(_ navigating: Bool) {
        manager.pausesLocationUpdatesAutomatically = !navigating
        if navigating {
            manager.startUpdatingLocation()
        }
    }

    var isAuthorized: Bool {
        authorizationStatus == .authorizedWhenInUse || authorizationStatus == .authorizedAlways
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        authorizationStatus = manager.authorizationStatus
        switch authorizationStatus {
        case .authorizedWhenInUse:
            errorMessage = nil
            manager.startUpdatingLocation()
            // Escalate to Always so background updates (allowsBackgroundLocationUpdates,
            // declared here and in Info.plist) can actually take effect. Apple's
            // recommended pattern is to request When-In-Use first, then ask for
            // Always once it's granted; the system silently ignores this call if
            // the user has already made a permanent choice.
            manager.requestAlwaysAuthorization()
        case .authorizedAlways:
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

// MARK: - Speed Bump Hazard Pin Factory

struct SpeedBumpIconFactory {
    /// High-visibility teardrop hazard pin for speed bumps directly along the active route
    static let routePinImage: UIImage = {
        let size = CGSize(width: 32, height: 42)
        let renderer = UIGraphicsImageRenderer(size: size)
        return renderer.image { ctx in
            let cgCtx = ctx.cgContext
            
            // Drop shadow for crisp contrast against any map surface or route polyline
            cgCtx.saveGState()
            cgCtx.setShadow(
                offset: CGSize(width: 0, height: 2.5),
                blur: 3.5,
                color: UIColor.black.withAlphaComponent(0.45).cgColor
            )
            
            // Teardrop map pin path
            let path = UIBezierPath()
            path.move(to: CGPoint(x: 16, y: 39)) // bottom needle tip
            path.addCurve(to: CGPoint(x: 3, y: 16), controlPoint1: CGPoint(x: 10, y: 30), controlPoint2: CGPoint(x: 3, y: 22))
            path.addArc(withCenter: CGPoint(x: 16, y: 16), radius: 13, startAngle: .pi, endAngle: 0, clockwise: true)
            path.addCurve(to: CGPoint(x: 16, y: 39), controlPoint1: CGPoint(x: 29, y: 22), controlPoint2: CGPoint(x: 22, y: 30))
            path.close()
            
            // Fill with high-contrast safety amber-orange
            UIColor(red: 1.0, green: 0.52, blue: 0.0, alpha: 1.0).setFill()
            path.fill()
            cgCtx.restoreGState()
            
            // Thick white border
            UIColor.white.setStroke()
            path.lineWidth = 2.2
            path.stroke()
            
            // Inner speed bump road sign symbol
            let bumpPath = UIBezierPath()
            bumpPath.move(to: CGPoint(x: 9, y: 18))
            bumpPath.addQuadCurve(to: CGPoint(x: 23, y: 18), controlPoint: CGPoint(x: 16, y: 9))
            bumpPath.move(to: CGPoint(x: 7, y: 21))
            bumpPath.addLine(to: CGPoint(x: 25, y: 21))
            
            UIColor.white.setStroke()
            bumpPath.lineWidth = 2.4
            bumpPath.lineCapStyle = .round
            bumpPath.stroke()
        }
    }()
    
    /// Standard hazard pin for general speed bumps around the area
    static let standardPinImage: UIImage = {
        let size = CGSize(width: 26, height: 34)
        let renderer = UIGraphicsImageRenderer(size: size)
        return renderer.image { ctx in
            let cgCtx = ctx.cgContext
            
            cgCtx.saveGState()
            cgCtx.setShadow(
                offset: CGSize(width: 0, height: 2),
                blur: 3,
                color: UIColor.black.withAlphaComponent(0.35).cgColor
            )
            
            let path = UIBezierPath()
            path.move(to: CGPoint(x: 13, y: 32))
            path.addCurve(to: CGPoint(x: 2, y: 13), controlPoint1: CGPoint(x: 8, y: 24), controlPoint2: CGPoint(x: 2, y: 18))
            path.addArc(withCenter: CGPoint(x: 13, y: 13), radius: 11, startAngle: .pi, endAngle: 0, clockwise: true)
            path.addCurve(to: CGPoint(x: 13, y: 32), controlPoint1: CGPoint(x: 24, y: 18), controlPoint2: CGPoint(x: 18, y: 24))
            path.close()
            
            UIColor(red: 0.95, green: 0.60, blue: 0.05, alpha: 0.95).setFill()
            path.fill()
            cgCtx.restoreGState()
            
            UIColor.white.setStroke()
            path.lineWidth = 1.8
            path.stroke()
            
            let bumpPath = UIBezierPath()
            bumpPath.move(to: CGPoint(x: 7, y: 15))
            bumpPath.addQuadCurve(to: CGPoint(x: 19, y: 15), controlPoint: CGPoint(x: 13, y: 7))
            bumpPath.move(to: CGPoint(x: 6, y: 17))
            bumpPath.addLine(to: CGPoint(x: 20, y: 17))
            
            UIColor.white.setStroke()
            bumpPath.lineWidth = 2.0
            bumpPath.lineCapStyle = .round
            bumpPath.stroke()
        }
    }()
    
    static var sharedImage: UIImage {
        routePinImage
    }
}

// MARK: - Spatial Route Proximity Utilities

fileprivate func distanceToSegmentMeters(
    p: CLLocationCoordinate2D,
    a: CLLocationCoordinate2D,
    b: CLLocationCoordinate2D
) -> Double {
    let latRad = a.latitude * .pi / 180.0
    let metersPerDegLat = 110540.0
    let metersPerDegLon = 111320.0 * cos(latRad)
    
    let dx = (b.longitude - a.longitude) * metersPerDegLon
    let dy = (b.latitude - a.latitude) * metersPerDegLat
    let px = (p.longitude - a.longitude) * metersPerDegLon
    let py = (p.latitude - a.latitude) * metersPerDegLat
    
    let l2 = dx * dx + dy * dy
    if l2 < 0.001 {
        return sqrt(px * px + py * py)
    }
    
    let t = max(0.0, min(1.0, (px * dx + py * dy) / l2))
    let projX = t * dx
    let projY = t * dy
    let rx = px - projX
    let ry = py - projY
    return sqrt(rx * rx + ry * ry)
}

/// Flat-earth distance; accurate to well under 1% over a single route segment.
fileprivate func approximateDistanceMeters(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D) -> Double {
    let metersPerDegLon = 111320.0 * cos(a.latitude * .pi / 180.0)
    let dx = (b.longitude - a.longitude) * metersPerDegLon
    let dy = (b.latitude - a.latitude) * 110540.0
    return sqrt(dx * dx + dy * dy)
}

/// Finds the route segment closest to `coord`, searching forward from
/// `fromSegment` for at most `windowMeters` of route. Returns the segment index
/// (segment `i` runs from `route[i]` to `route[i + 1]`) and the distance to it.
fileprivate func matchToRoute(
    _ coord: CLLocationCoordinate2D,
    route: [CLLocationCoordinate2D],
    fromSegment: Int,
    windowMeters: Double
) -> (segmentIndex: Int, distance: Double)? {
    guard route.count >= 2 else { return nil }
    var best: (segmentIndex: Int, distance: Double)?
    var searched = 0.0
    var i = min(max(0, fromSegment), route.count - 2)
    while i < route.count - 1 {
        let d = distanceToSegmentMeters(p: coord, a: route[i], b: route[i + 1])
        if d < (best?.distance ?? .infinity) {
            best = (i, d)
        }
        searched += approximateDistanceMeters(route[i], route[i + 1])
        if searched > windowMeters { break }
        i += 1
    }
    return best
}

fileprivate func isCoordinateNearRoute(
    _ coord: CLLocationCoordinate2D,
    route: [CLLocationCoordinate2D],
    thresholdMeters: Double
) -> Bool {
    guard route.count >= 2 else { return false }
    
    let latPadding = thresholdMeters / 110540.0
    let lonPadding = thresholdMeters / (111320.0 * cos(coord.latitude * .pi / 180.0))
    
    for i in 0..<(route.count - 1) {
        let p1 = route[i]
        let p2 = route[i + 1]
        
        let minLat = min(p1.latitude, p2.latitude) - latPadding
        let maxLat = max(p1.latitude, p2.latitude) + latPadding
        let minLon = min(p1.longitude, p2.longitude) - lonPadding
        let maxLon = max(p1.longitude, p2.longitude) + lonPadding
        
        if coord.latitude >= minLat && coord.latitude <= maxLat &&
           coord.longitude >= minLon && coord.longitude <= maxLon {
            let dist = distanceToSegmentMeters(p: coord, a: p1, b: p2)
            if dist <= thresholdMeters {
                return true
            }
        }
    }
    return false
}

// MARK: - Google Map wrapper

struct GoogleMapView: UIViewRepresentable {
    @Binding var showElevation: Bool
    @Binding var showTemperature: Bool
    @Binding var showWind: Bool
    @Binding var isTrackingUser: Bool
    @Binding var mapBearing: Double
    var userLocation: CLLocation?
    var onGridUpdate: ([CLLocationCoordinate2D]) -> Void
    var onWaypointAdd: (MapPin) -> Void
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

        // Elevation layer, rendered on device from raw height data. Tile layers
        // share z-order with polylines, so both overlays sit below the routes
        // (alternates 90, main route 100) instead of painting over them.
        let terrainLayer = TerrainTileLayer()
        terrainLayer.zIndex = 10
        context.coordinator.terrainLayer = terrainLayer

        // OpenWeatherMap temperature layer.
        let tempLayer = GMSURLTileLayer { x, y, zoom in
            URL(string: "https://tile.openweathermap.org/map/temp_new/\(zoom)/\(x)/\(y).png"
                + "?appid=\(APIKeys.openWeatherMap)")
        }
        tempLayer.zIndex = 11
        tempLayer.opacity = 0.95
        context.coordinator.tempLayer = tempLayer

        mapView.delegate = context.coordinator
        return mapView
    }

    func updateUIView(_ uiView: GMSMapView, context: Context) {
        context.coordinator.parent = self
        context.coordinator.terrainLayer?.map = showElevation ? uiView : nil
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
        
        // Routes
        let mainRoute = (activeRouteIndex >= 0 && activeRouteIndex < alternateRoutes.count) ? alternateRoutes[activeRouteIndex].coordinates : []

        // Update speed bumps with smooth incremental marker caching & high-visibility hazard pins
        if !speedBumps.isEmpty {
            let currentCoordsSet = Set(speedBumps.map { String(format: "%.5f,%.5f", locale: Locale(identifier: "en_US_POSIX"), $0.latitude, $0.longitude) })
            
            // Remove markers no longer in list
            context.coordinator.speedBumpMarkersByCoord = context.coordinator.speedBumpMarkersByCoord.filter { key, marker in
                if currentCoordsSet.contains(key) {
                    return true
                } else {
                    marker.map = nil
                    return false
                }
            }
            
            // Bounding box pre-filter for active route
            let mainRouteBBox: (minLat: Double, maxLat: Double, minLon: Double, maxLon: Double)? = {
                guard mainRoute.count >= 2 else { return nil }
                var minLat = Double.infinity, maxLat = -Double.infinity
                var minLon = Double.infinity, maxLon = -Double.infinity
                for pt in mainRoute {
                    minLat = min(minLat, pt.latitude)
                    maxLat = max(maxLat, pt.latitude)
                    minLon = min(minLon, pt.longitude)
                    maxLon = max(maxLon, pt.longitude)
                }
                let pad = 0.001 // ~110m margin
                return (minLat - pad, maxLat + pad, minLon - pad, maxLon + pad)
            }()
            
            // Add or update markers for bump coordinates
            for coord in speedBumps {
                let key = String(format: "%.5f,%.5f", locale: Locale(identifier: "en_US_POSIX"), coord.latitude, coord.longitude)
                let isInRouteBBox = mainRouteBBox.map { coord.latitude >= $0.minLat && coord.latitude <= $0.maxLat && coord.longitude >= $0.minLon && coord.longitude <= $0.maxLon } ?? false
                let isOnRoute = isInRouteBBox && isCoordinateNearRoute(coord, route: mainRoute, thresholdMeters: 35.0)
                let pinImage = isOnRoute ? SpeedBumpIconFactory.routePinImage : SpeedBumpIconFactory.standardPinImage
                let zIndex: Int32 = isOnRoute ? 250 : 150
                let title = isOnRoute ? "Speed Bump on Route" : "Speed Bump"
                
                if let existingMarker = context.coordinator.speedBumpMarkersByCoord[key] {
                    existingMarker.icon = pinImage
                    existingMarker.groundAnchor = CGPoint(x: 0.5, y: 1.0)
                    existingMarker.zIndex = zIndex
                    existingMarker.title = title
                    existingMarker.snippet = "Caution · Slow down"
                    if existingMarker.map != uiView {
                        existingMarker.map = uiView
                    }
                } else {
                    let marker = GMSMarker(position: coord)
                    marker.icon = pinImage
                    marker.groundAnchor = CGPoint(x: 0.5, y: 1.0)
                    marker.zIndex = zIndex
                    marker.title = title
                    marker.snippet = "Caution · Slow down"
                    marker.map = uiView
                    context.coordinator.speedBumpMarkersByCoord[key] = marker
                }
            }
        } else {
            if !context.coordinator.speedBumpMarkersByCoord.isEmpty {
                context.coordinator.speedBumpMarkersByCoord.values.forEach { $0.map = nil }
                context.coordinator.speedBumpMarkersByCoord.removeAll()
            }
        }
        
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
        
        // Paths are rebuilt only when the routes change, not on every location fix.
        let alternateIDs = alternateRoutes.map { $0.id }
        let alternatesChanged = context.coordinator.lastAlternateIDs != alternateIDs
        context.coordinator.lastAlternateIDs = alternateIDs

        for (i, option) in alternateRoutes.enumerated() {
            let line = context.coordinator.alternateLines[i]
            if alternatesChanged {
                let path = GMSMutablePath()
                for coord in option.coordinates { path.add(coord) }
                line.path = path
            }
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
            let routeChanged = !(context.coordinator.lastRoute?.elementsEqual(mainRoute, by: { $0.latitude == $1.latitude && $0.longitude == $1.longitude }) ?? false)
            let elevationChanged = context.coordinator.lastElevationProfile?.count != elevationProfile.count
            let polylineNeedsSetup = context.coordinator.mainPolyline == nil || context.coordinator.mainPolyline?.map != uiView
            
            if routeChanged || elevationChanged || polylineNeedsSetup {
                context.coordinator.lastRoute = mainRoute
                context.coordinator.lastElevationProfile = elevationProfile
                
                let line = context.coordinator.mainPolyline ?? GMSPolyline()
                context.coordinator.mainPolyline = line
                
                let path = GMSMutablePath()
                for coord in mainRoute { path.add(coord) }
                line.path = path
                line.strokeWidth = 7.0
                line.zIndex = 100 // above alternates
                
                if !elevationProfile.isEmpty {
                    line.spans = Self.elevationSpans(routePointCount: mainRoute.count, profile: elevationProfile)
                } else {
                    line.spans = nil
                    let color: UIColor
                    switch mode {
                    case .driving: color = .systemBlue
                    case .parkAndWalk: color = .systemTeal
                    case .walking: color = .systemGreen
                    case .cycling: color = .systemOrange
                    case .none: color = .systemBlue
                    }
                    line.strokeColor = color
                }
                
                line.map = uiView
            }
        } else {
            context.coordinator.mainPolyline?.map = nil
            context.coordinator.mainPolyline = nil
            context.coordinator.lastRoute = nil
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
        
        if isTrackingUser {
            if let userLoc = userLocation {
                let camera = GMSCameraPosition.camera(
                    withLatitude: userLoc.coordinate.latitude,
                    longitude: userLoc.coordinate.longitude,
                    zoom: uiView.camera.zoom,
                    bearing: uiView.camera.bearing,
                    viewingAngle: uiView.camera.viewingAngle
                )
                uiView.animate(to: camera)
            }
        }
        
        uiView.delegate = context.coordinator
        
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    /// Colours the route by height with a few gradient spans instead of one
    /// span per road segment. A long route has thousands of segments; a span
    /// each made the line render as hatching when zoomed out and slowed the map.
    ///
    /// The profile's samples sit at the same route indices RoutingManager
    /// sampled them from, so each gap between two samples becomes gradients
    /// over exactly the segments between them.
    static func elevationSpans(routePointCount: Int, profile: [ElevationPoint]) -> [GMSStyleSpan] {
        let segmentCount = routePointCount - 1
        guard segmentCount > 0, profile.count >= 2 else { return [] }

        let elevations = profile.map { $0.elevation }
        let minElev = elevations.min() ?? 0
        let maxElev = elevations.max() ?? 100
        func color(_ elev: Double) -> UIColor {
            ElevationColorUtility.color(for: elev, minElev: minElev, maxElev: maxElev)
        }

        let step = Double(segmentCount) / Double(profile.count - 1)
        let sampleIndex = (0..<profile.count).map { min(Int((Double($0) * step).rounded()), segmentCount) }

        var spans: [GMSStyleSpan] = []
        for i in 0..<(profile.count - 1) {
            let segments = sampleIndex[i + 1] - sampleIndex[i]
            guard segments > 0 else { continue }
            let from = elevations[i], to = elevations[i + 1]
            // The colour ramp bends through green and yellow; a single gradient
            // would cut straight across it, so split each gap into a few parts.
            let parts = min(4, segments)
            var used = 0
            for part in 0..<parts {
                let end = segments * (part + 1) / parts
                let t0 = Double(part) / Double(parts), t1 = Double(part + 1) / Double(parts)
                let style = GMSStrokeStyle.gradient(from: color(from + (to - from) * t0),
                                                    to: color(from + (to - from) * t1))
                spans.append(GMSStyleSpan(style: style, segments: Double(end - used)))
                used = end
            }
        }
        return spans
    }

    final class Coordinator: NSObject, GMSMapViewDelegate {
        var parent: GoogleMapView
        var terrainLayer: TerrainTileLayer?
        var tempLayer: GMSURLTileLayer?
        var markers: [GMSMarker] = []
        var speedBumpMarkersByCoord: [String: GMSMarker] = [:]
        var mainPolyline: GMSPolyline?
        var alternateLines: [GMSPolyline] = []
        var lastAlternateIDs: [UUID] = []
        var lastRoute: [CLLocationCoordinate2D]?
        var lastElevationProfile: [ElevationPoint]?
        var lastMapStyleJSON: String?

        init(_ parent: GoogleMapView) {
            self.parent = parent
        }

        func mapView(_ mapView: GMSMapView, didChange position: GMSCameraPosition) {
            if abs(parent.mapBearing - position.bearing) > 1.0 {
                DispatchQueue.main.async {
                    self.parent.mapBearing = position.bearing
                }
            }
        }
        
        func mapView(_ mapView: GMSMapView, willMove gesture: Bool) {
            // Do not auto-disable follow mode on gestures (e.g. pinch zoom or pan).
            // Follow mode stays on until user explicitly taps the follow button.
        }

        func mapView(_ mapView: GMSMapView, didTapAt coordinate: CLLocationCoordinate2D) {
            if parent.isAddingWaypoint {
                parent.onWaypointAdd(MapPin(coordinate))
                parent.isAddingWaypoint = false
            } else {
                if parent.waypoints.count <= 1 {
                    parent.waypoints = [MapPin(coordinate)]
                }
            }
            // Let the parent handle calculateRoute() after waypoint updates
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
    @StateObject private var locationHistoryManager = LocationHistoryManager()
    @StateObject private var mapStyleManager = MapStyleManager()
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
    @State private var selectedSavedTab = 0
    @State private var showingMapSettings = false
    
    @State private var isInfoCardMinimized = false

    @State private var showingShareSheet = false
    @State private var sharedFileURL: URL?
    @State private var isTrackingUser = false
    @State private var lastAddedWaypointIndex: Int?
    @State private var mapBearing: Double = 0.0

    private var mainZStack: some View {
        ZStack(alignment: .topLeading) {
            mapLayer


            if showWind, weatherManager.windGrid.count == 9 {
                WindOverlayView(windGrid: weatherManager.windGrid, mapBearing: mapBearing)
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
            }
            
            nonNavigatingOverlay
            controlsLayer

            speedBumpAlertOverlay
        }
    }

    var body: some View {
        mainZStack
            .ignoresSafeArea(.keyboard, edges: .bottom)
            .sheet(isPresented: $showingFavorites) {
                favoritesSheet
            }
            .sheet(isPresented: $showingMapSettings) {
                mapSettingsSheet
            }
        .onChange(of: isTrackingUser) { _, tracking in
            // A locked screen while following hides the speed-bump alert card.
            UIApplication.shared.isIdleTimerDisabled = tracking
            locationManager.setNavigating(tracking)
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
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
        .onChange(of: routingManager.activeRouteIndex) { _, _ in
            if speedBumpManager.isEnabled {
                Task {
                    await speedBumpManager.fetchBumpsAlongRoute(coordinates: routingManager.routeCoordinates)
                }
            }
        }
        .onChange(of: routingManager.alternateRoutes.map { $0.id }) { _, _ in
            if speedBumpManager.isEnabled {
                Task {
                    await speedBumpManager.fetchBumpsAlongRoute(coordinates: routingManager.routeCoordinates)
                }
            }
        }
        .onChange(of: speedBumpManager.isEnabled) { _, enabled in
            if enabled {
                let center = locationManager.location?.coordinate ?? CLLocationCoordinate2D(latitude: 29.9792, longitude: 31.1342)
                speedBumpManager.fetchBumpsAround(coordinate: center)
                if !routingManager.routeCoordinates.isEmpty {
                    Task {
                        await speedBumpManager.fetchBumpsAlongRoute(coordinates: routingManager.routeCoordinates)
                    }
                }
            }
        }
        .onAppear {
            if speedBumpManager.isEnabled && speedBumpManager.bumps.isEmpty {
                let center = locationManager.location?.coordinate ?? CLLocationCoordinate2D(latitude: 29.9792, longitude: 31.1342)
                speedBumpManager.fetchBumpsAround(coordinate: center)
            }
        }
    }

    private func handleLocationUpdate(_ newLocation: CLLocation?) {
        guard let location = newLocation else { return }
        
        routingManager.updateProgress(userLocation: location)
        
        searchManager.updateRegion(MKCoordinateRegion(center: location.coordinate, latitudinalMeters: 50000, longitudinalMeters: 50000))

        if speedBumpManager.isEnabled && speedBumpManager.bumps.isEmpty {
            speedBumpManager.fetchBumpsAround(coordinate: location.coordinate)
        }

        // In-drive speed bump proximity warning
        if isTrackingUser && speedBumpManager.isEnabled {
            speedBumpManager.checkProximityAlert(
                userLocation: location,
                userHeading: location.course >= 0 ? location.course : nil,
                activeRouteCoords: routingManager.routeCoordinates
            )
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
    
    func insertWaypointOptimally(_ newPin: MapPin) {
        guard let start = locationManager.location?.coordinate else {
            waypoints.append(newPin)
            return
        }
        
        if waypoints.isEmpty {
            waypoints.append(newPin)
            return
        }
        
        var bestIndex = waypoints.count
        var minExtraDistance = Double.infinity
        
        let allPoints = [start] + waypoints.map { $0.coordinate }
        
        for i in 1...allPoints.count {
            let prev = allPoints[i-1]
            let next = (i < allPoints.count) ? allPoints[i] : nil
            
            let prevLoc = CLLocation(latitude: prev.latitude, longitude: prev.longitude)
            let newLoc = CLLocation(latitude: newPin.coordinate.latitude, longitude: newPin.coordinate.longitude)
            let distToNew = prevLoc.distance(from: newLoc)
            
            var distFromNew: Double = 0
            var originalDist: Double = 0
            
            if let n = next {
                let nextLoc = CLLocation(latitude: n.latitude, longitude: n.longitude)
                distFromNew = newLoc.distance(from: nextLoc)
                originalDist = prevLoc.distance(from: nextLoc)
            }
            
            let extra = distToNew + distFromNew - originalDist
            if extra < minExtraDistance {
                minExtraDistance = extra
                bestIndex = i - 1
            }
        }
        
        lastAddedWaypointIndex = bestIndex
        waypoints.insert(newPin, at: bestIndex)
    }

    private func handleWaypointsUpdate(_ newWaypoints: [MapPin]) {
        guard let last = newWaypoints.last else {
            weatherManager.clearPinWeather()
            routingManager.clear()
            return
        }
        weatherManager.fetchPinWeather(coordinate: last.coordinate)
        locationHistoryManager.addEntry(name: "Destination Pin", coordinate: last.coordinate)
        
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
            isTrackingUser: $isTrackingUser,
            mapBearing: $mapBearing,
            userLocation: locationManager.location,
            onGridUpdate: { coords in 
                weatherManager.fetchWindGrid(coords: coords)
                speedBumpManager.fetchBumps(in: coords)
            },
            onWaypointAdd: { pin in
                insertWaypointOptimally(pin)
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
    
    private var controlsLayer: some View {
        VStack {
            Spacer()
            HStack(alignment: .bottom) {
                Spacer()
                VStack(spacing: 16) {
                    Button {
                        isTrackingUser.toggle()
                    } label: {
                        Image(systemName: isTrackingUser ? "location.fill" : "location")
                            .font(.title2)
                            .frame(width: 50, height: 50)
                            .background(Color.white)
                            .foregroundColor(isTrackingUser ? .blue : .gray)
                            .clipShape(Circle())
                            .shadow(radius: 4)
                    }
                    .accessibilityLabel("Follow Me")
                    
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
                    
                    if speedBumpManager.isEnabled {
                        Button {
                            let loc = locationManager.location?.coordinate ?? CLLocationCoordinate2D(latitude: 29.9792, longitude: 31.1342)
                            speedBumpManager.rescan(around: loc)
                        } label: {
                            ZStack {
                                Circle()
                                    .fill(Color.white)
                                    .frame(width: 50, height: 50)
                                    .shadow(radius: 4)
                                
                                if speedBumpManager.isLoading {
                                    ProgressView()
                                        .scaleEffect(0.9)
                                } else {
                                    VStack(spacing: 1) {
                                        Image(systemName: "exclamationmark.triangle.fill")
                                            .font(.system(size: 14))
                                            .foregroundColor(.orange)
                                        Text("\(speedBumpManager.bumps.count)")
                                            .font(.system(size: 11, weight: .bold))
                                            .foregroundColor(.black)
                                    }
                                }
                            }
                        }
                        .accessibilityLabel("Speed Bumps Status - Tap to refresh")
                    }
                }
            }
            .padding(.leading, 16)
            .padding(.trailing, 16)
            .padding(.bottom, 100)

            VStack(spacing: 4) {
                if showElevation {
                    terrainStrip
                }
                if showTemperature {
                    temperatureStrip
                }
            }
            .padding(.horizontal, 8)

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
            } else if weatherManager.pinWeatherFailed {
                Button {
                    weatherManager.retryPinWeather()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "cloud.slash")
                        Text("Weather unavailable · Tap to retry")
                    }
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(.orange)
                }
                .padding(.trailing, 60)   // clear of the minimise / close buttons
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
                } else if let origDistance = routingManager.distanceMeters,
                          let origDuration = routingManager.durationSeconds {
                    let distance = routingManager.remainingDistanceMeters ?? origDistance
                    let duration = routingManager.remainingDurationSeconds ?? origDuration
                    
                    HStack(spacing: 8) {
                        Image(systemName: transportMode.icon)
                            .foregroundColor(.blue)
                        Text(formatDistance(distance))
                            .font(.system(size: 14, weight: .bold))
                            .foregroundColor(.white)
                        
                        Text("·")
                            .foregroundColor(.white.opacity(0.6))
                        
                        Text(formatDuration(duration))
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundColor(.white.opacity(0.9))
                        
                        Text("·")
                            .foregroundColor(.white.opacity(0.6))
                        
                        Text("ETA \(formatETA(duration))")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundColor(.cyan)
                        
                        if let ascent = routingManager.totalAscentMeters {
                            Spacer()
                            HStack(spacing: 2) {
                                Image(systemName: "arrow.up.right")
                                Text("\(Int(ascent)) m")
                            }
                            .font(.system(size: 13, weight: .bold))
                            .foregroundColor(.orange)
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
                
                if !waypoints.isEmpty {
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

                        if waypoints.count > 1 {
                            Button {
                                if let idx = lastAddedWaypointIndex, idx < waypoints.count {
                                    waypoints.remove(at: idx)
                                    lastAddedWaypointIndex = nil
                                } else {
                                    waypoints.removeLast()
                                }
                            } label: {
                                HStack {
                                    Image(systemName: "arrow.uturn.backward.circle.fill")
                                    Text("Undo Stop")
                                }
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundColor(.red)
                            }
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

    /// Windfinder-style key: a thin horizontal colour bar with the values
    /// printed on it, so a layer's legend costs one line of screen.
    private func legendStrip(icon: String,
                             stops: [Gradient.Stop],
                             labels: [(text: String, location: CGFloat)]) -> some View {
        HStack(spacing: 0) {
            Image(systemName: icon)
                .font(.system(size: 10, weight: .bold))
                .foregroundColor(.white)
                .frame(width: 24, height: 18)
                .background(Color.black.opacity(0.65))

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    LinearGradient(stops: stops, startPoint: .leading, endPoint: .trailing)
                    ForEach(labels, id: \.text) { label in
                        Text(label.text)
                            .font(.system(size: 9, weight: .bold))
                            .foregroundColor(.white)
                            .shadow(color: .black.opacity(0.8), radius: 1)
                            .fixedSize()
                            .position(x: geo.size.width * label.location, y: geo.size.height / 2)
                    }
                }
            }
            .frame(height: 18)
        }
        .clipShape(RoundedRectangle(cornerRadius: 5))
        .allowsHitTesting(false)
    }

    /// Colour key for the terrain layer, built from the renderer's own ramp.
    private var terrainStrip: some View {
        let ramp = TerrainRenderer.ramp
        let top = CGFloat(ramp.last?.meters ?? 1)
        let stops = ramp.map { stop in
            Gradient.Stop(color: Color(red: Double(stop.r), green: Double(stop.g), blue: Double(stop.b)),
                          location: CGFloat(stop.meters) / top)
        }
        let labels = [400, 800, 1200, 1600, 2000, 2400].map { meters in
            (text: "\(meters)m", location: CGFloat(meters) / top)
        }
        return legendStrip(icon: "mountain.2.fill", stops: stops, labels: labels)
    }

    /// Colour key for the temperature tiles. The colours are evenly spaced
    /// but the degrees between them are not, so each label sits on its colour.
    private var temperatureStrip: some View {
        let scale: [(celsius: Int, color: Color)] = [
            (-40, Color(red: 130/255, green: 22/255, blue: 146/255)),
            (-20, Color(red: 32/255, green: 140/255, blue: 236/255)),
            (-10, Color(red: 32/255, green: 196/255, blue: 232/255)),
            (0, Color(red: 35/255, green: 221/255, blue: 221/255)),
            (10, Color(red: 194/255, green: 255/255, blue: 40/255)),
            (20, Color(red: 255/255, green: 240/255, blue: 40/255)),
            (25, Color(red: 255/255, green: 194/255, blue: 40/255)),
            (30, Color(red: 252/255, green: 128/255, blue: 20/255)),
            (40, Color(red: 220/255, green: 20/255, blue: 20/255)),
            (50, Color(red: 160/255, green: 0/255, blue: 0/255))
        ]
        let step = 1 / CGFloat(scale.count - 1)
        let stops = scale.enumerated().map { i, entry in
            Gradient.Stop(color: entry.color, location: CGFloat(i) * step)
        }
        // The two ends are left unlabelled so no label is clipped by the bar's edge.
        let labels = scale.enumerated().dropFirst().dropLast().map { i, entry in
            (text: "\(entry.celsius)°", location: CGFloat(i) * step)
        }
        return legendStrip(icon: "thermometer.medium", stops: stops, labels: labels)
    }

    private var attribution: some View {
        Text("© OpenStreetMap · Valhalla · OpenWeather · Terrain: Mapzen/AWS, SRTM")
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
    
    private var speedBumpAlertOverlay: some View {
        VStack(spacing: 0) {
            if let alert = speedBumpManager.activeAlert {
                HStack(spacing: 12) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 26, weight: .bold))
                        .foregroundColor(.white)
                    
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Speed Bump Ahead")
                            .font(.system(size: 15, weight: .bold))
                            .foregroundColor(.white)
                        Text("In \(alert.formattedDistance) · Reduce speed")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundColor(.white.opacity(0.95))
                    }
                    Spacer()
                }
                .padding(12)
                .background(Color.orange.opacity(0.95))
                .cornerRadius(14)
                .shadow(radius: 8)
                .frame(maxWidth: 400)
                .padding(.horizontal, 16)
                .padding(.top, 50)
                .transition(.move(edge: .top).combined(with: .opacity))
            }
            
            Spacer()
        }
        .frame(maxWidth: .infinity)
        .animation(.easeInOut(duration: 0.3), value: speedBumpManager.activeAlert)
        .allowsHitTesting(false)
        .zIndex(2)
    }

    // MARK: - Components

    private var statusMessage: String? {
        routingManager.errorMessage ?? locationManager.errorMessage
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
        let secs = Int(max(0, seconds))
        let minutes = Int(ceil(Double(secs) / 60.0))
        if secs < 30 { return "< 1 min" }
        if minutes < 60 { return "\(minutes) min" }
        return "\(minutes / 60)h \(minutes % 60)m"
    }

    private func formatETA(_ seconds: Double) -> String {
        let arrival = Date().addingTimeInterval(max(0, seconds))
        let formatter = DateFormatter()
        formatter.timeStyle = .short
        return formatter.string(from: arrival)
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
                                locationHistoryManager.addEntry(name: completion.title, coordinate: coordinate)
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
            VStack(spacing: 0) {
                Picker("Category", selection: $selectedSavedTab) {
                    Label("Favorites", systemImage: "star.fill").tag(0)
                    Label("History", systemImage: "clock.fill").tag(1)
                }
                .pickerStyle(SegmentedPickerStyle())
                .padding(.horizontal, 16)
                .padding(.top, 10)
                .padding(.bottom, 6)
                
                if selectedSavedTab == 0 {
                    List {
                        if favoritesManager.favorites.isEmpty {
                            VStack(spacing: 8) {
                                Image(systemName: "star.slash")
                                    .font(.system(size: 36))
                                    .foregroundColor(.gray)
                                Text("No saved favorites yet.\nTap 'Save' on any route to bookmark places.")
                                    .font(.subheadline)
                                    .foregroundColor(.gray)
                                    .multilineTextAlignment(.center)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 30)
                        } else {
                            ForEach(favoritesManager.favorites) { place in
                                HStack {
                                    Image(systemName: "star.fill")
                                        .foregroundColor(.yellow)
                                        .font(.title3)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(place.name).font(.headline)
                                        Text("Lat: \(String(format: "%.4f", place.latitude)), Lon: \(String(format: "%.4f", place.longitude))")
                                            .font(.caption)
                                            .foregroundColor(.gray)
                                    }
                                    Spacer()
                                    Image(systemName: "arrow.triangle.turn.up.right.diamond.fill")
                                        .foregroundColor(.blue)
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
                    }
                } else {
                    List {
                        if locationHistoryManager.history.isEmpty {
                            VStack(spacing: 8) {
                                Image(systemName: "clock.arrow.circlepath")
                                    .font(.system(size: 36))
                                    .foregroundColor(.gray)
                                Text("No location history yet.\nSearched places and destinations will appear here.")
                                    .font(.subheadline)
                                    .foregroundColor(.gray)
                                    .multilineTextAlignment(.center)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 30)
                        } else {
                            ForEach(locationHistoryManager.history) { item in
                                HStack {
                                    Image(systemName: "mappin.circle.fill")
                                        .foregroundColor(.orange)
                                        .font(.title3)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(item.name).font(.headline)
                                        HStack(spacing: 6) {
                                            Text(formatHistoryDate(item.date))
                                                .font(.caption)
                                                .foregroundColor(.secondary)
                                            Text("•")
                                                .font(.caption)
                                                .foregroundColor(.secondary)
                                            Text("\(String(format: "%.4f", item.latitude)), \(String(format: "%.4f", item.longitude))")
                                                .font(.caption2)
                                                .foregroundColor(.gray)
                                        }
                                    }
                                    Spacer()
                                    Image(systemName: "arrow.triangle.turn.up.right.diamond.fill")
                                        .foregroundColor(.blue)
                                }
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    waypoints = [MapPin(item.coordinate)]
                                    showingFavorites = false
                                }
                            }
                            .onDelete { offsets in
                                locationHistoryManager.deleteEntry(at: offsets)
                            }
                        }
                    }
                }
            }
            .navigationTitle(selectedSavedTab == 0 ? "Favorites" : "Location History")
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    if selectedSavedTab == 1 && !locationHistoryManager.history.isEmpty {
                        Button(role: .destructive) {
                            locationHistoryManager.clearAll()
                        } label: {
                            Text("Clear")
                                .foregroundColor(.red)
                        }
                    }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Done") {
                        showingFavorites = false
                    }
                }
            }
        }
    }
    
    private func formatHistoryDate(_ date: Date) -> String {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        return formatter.localizedString(for: date, relativeTo: Date())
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
                
                Section(header: Text("Road Data"), footer: Text(speedBumpManager.isEnabled ? "Scans OpenStreetMap for speed bumps, humps, and tables with offline caching and proximity warnings." : "")) {
                    Toggle("Show Speed Bumps", isOn: $speedBumpManager.isEnabled)
                    
                    if speedBumpManager.isEnabled {
                        Toggle("In-Drive Warnings (Audio/Haptic)", isOn: $speedBumpManager.audioAlertsEnabled)
                        
                        HStack(spacing: 10) {
                            if speedBumpManager.isLoading {
                                ProgressView()
                                    .scaleEffect(0.8)
                            } else {
                                Image(systemName: speedBumpManager.bumps.isEmpty ? "info.circle" : "checkmark.circle.fill")
                                    .foregroundColor(speedBumpManager.bumps.isEmpty ? .orange : .green)
                            }
                            
                            VStack(alignment: .leading, spacing: 2) {
                                Text(speedBumpManager.statusDescription)
                                    .font(.subheadline)
                                    .foregroundColor(.primary)
                                if let scanTime = speedBumpManager.lastScanTime {
                                    Text("Last scan: \(scanTime.formatted(date: .omitted, time: .standard))")
                                        .font(.caption2)
                                        .foregroundColor(.secondary)
                                }
                            }
                        }
                        .padding(.vertical, 2)
                        
                        Button {
                            let loc = locationManager.location?.coordinate ?? CLLocationCoordinate2D(latitude: 29.9792, longitude: 31.1342)
                            speedBumpManager.rescan(around: loc)
                        } label: {
                            HStack {
                                Image(systemName: "arrow.clockwise")
                                Text(speedBumpManager.isLoading ? "Scanning..." : "Re-scan / Refresh Area")
                            }
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundColor(.blue)
                        }
                        .disabled(speedBumpManager.isLoading)
                    }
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

// MARK: - Elevation Color Utility

struct ElevationColorUtility {
    static func color(for elevation: Double, minElev: Double, maxElev: Double) -> UIColor {
        let range = max(maxElev - minElev, 1.0)
        let normalized = max(0.0, min(1.0, (elevation - minElev) / range))
        if normalized < 0.33 {
            let t = CGFloat(normalized / 0.33)
            return UIColor(red: 0, green: t, blue: 1.0 - t, alpha: 1) // Blue -> Cyan
        } else if normalized < 0.66 {
            let t = CGFloat((normalized - 0.33) / 0.33)
            return UIColor(red: t, green: 1.0, blue: 0, alpha: 1) // Cyan/Green -> Yellow
        } else {
            let t = CGFloat((normalized - 0.66) / 0.34)
            return UIColor(red: 1.0, green: 1.0 - t, blue: 0, alpha: 1) // Yellow -> Red
        }
    }
}

// MARK: - Elevation Graph

struct ElevationGraphView: View {
    let profile: [ElevationPoint]
    
    var body: some View {
        let minElev = profile.map { $0.elevation }.min() ?? 0
        let maxElev = profile.map { $0.elevation }.max() ?? 0
        let maxDist = profile.last?.distance ?? 1.0
        
        // Build synchronized color gradient matching the exact route line colors along distance
        let stops: [Gradient.Stop] = profile.map { point in
            let loc = maxDist > 0 ? point.distance / maxDist : 0
            let uiCol = ElevationColorUtility.color(for: point.elevation, minElev: minElev, maxElev: maxElev)
            return Gradient.Stop(color: Color(uiCol), location: CGFloat(loc))
        }
        let lineGradient = LinearGradient(
            stops: stops.isEmpty ? [Gradient.Stop(color: .cyan, location: 0)] : stops,
            startPoint: .leading,
            endPoint: .trailing
        )
        
        let areaStops: [Gradient.Stop] = profile.map { point in
            let loc = maxDist > 0 ? point.distance / maxDist : 0
            let uiCol = ElevationColorUtility.color(for: point.elevation, minElev: minElev, maxElev: maxElev).withAlphaComponent(0.35)
            return Gradient.Stop(color: Color(uiCol), location: CGFloat(loc))
        }
        let areaGradient = LinearGradient(
            stops: areaStops.isEmpty ? [Gradient.Stop(color: .cyan.opacity(0.3), location: 0)] : areaStops,
            startPoint: .leading,
            endPoint: .trailing
        )
        
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                HStack(spacing: 4) {
                    Image(systemName: "mountain.2.fill")
                        .font(.system(size: 10))
                    Text("Elevation Profile")
                        .font(.system(size: 12, weight: .bold))
                }
                .foregroundColor(.white.opacity(0.9))
                Spacer()
                Text("Min: \(Int(minElev))m · Max: \(Int(maxElev))m")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundColor(.white.opacity(0.7))
            }
            
            Chart(profile) { point in
                LineMark(
                    x: .value("Distance", point.distance),
                    y: .value("Elevation", point.elevation)
                )
                .foregroundStyle(lineGradient)
                .lineStyle(StrokeStyle(lineWidth: 2.5))
                
                AreaMark(
                    x: .value("Distance", point.distance),
                    y: .value("Elevation", point.elevation)
                )
                .foregroundStyle(areaGradient)
            }
            .chartXAxis {
                AxisMarks(values: .automatic(desiredCount: 4)) { value in
                    if let dist = value.as(Double.self) {
                        AxisValueLabel {
                            Text(formatDistKm(dist))
                                .foregroundStyle(.white.opacity(0.5))
                                .font(.system(size: 9))
                        }
                    }
                }
            }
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
    
    private func formatDistKm(_ meters: Double) -> String {
        if meters >= 1000 {
            return String(format: "%.0f km", meters / 1000)
        } else {
            return "\(Int(meters))m"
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

    func update(at date: Date, size: CGSize, grid: [WeatherData], mapBearing: Double) {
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
            // bearing into screen space (y grows downwards). We also subtract
            // mapBearing so the particles flow correctly when the map is rotated.
            let radians = (direction - 180 - 90 - mapBearing) * .pi / 180.0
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
    var mapBearing: Double

    var body: some View {
        TimelineView(.animation) { timeline in
            Canvas { context, size in
                // Advancing the simulation inside the draw pass keeps it in
                // lockstep with the frame clock.
                engine.update(at: timeline.date, size: size, grid: windGrid, mapBearing: mapBearing)

                for particle in engine.particles {
                    let opacity = sin((particle.life / particle.maxLife) * .pi)
                    let radians = (particle.localDir - 180 - 90 - mapBearing) * .pi / 180.0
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
