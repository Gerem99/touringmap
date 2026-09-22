import Foundation
import CoreLocation
import AVFoundation
import UIKit

// MARK: - Overpass Response Models

struct OverpassResponse: Decodable {
    struct Element: Decodable {
        let type: String?
        let id: Int?
        let lat: Double?
        let lon: Double?
        let center: Center?
        let tags: [String: String]?
        
        struct Center: Decodable {
            let lat: Double
            let lon: Double
        }
        
        var coordinate: CLLocationCoordinate2D? {
            if let lat = lat, let lon = lon {
                return CLLocationCoordinate2D(latitude: lat, longitude: lon)
            }
            if let center = center {
                return CLLocationCoordinate2D(latitude: center.lat, longitude: center.lon)
            }
            return nil
        }
    }
    let elements: [Element]
}

// MARK: - Cached Disk Sector Model

struct CodableCoordinate: Codable {
    let latitude: Double
    let longitude: Double
    
    var clCoordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }
}

struct CachedSector: Codable {
    let key: String
    let timestamp: Date
    let coordinates: [CodableCoordinate]
}

// MARK: - Proximity Alert Model

struct SpeedBumpAlert: Equatable {
    let coordinate: CLLocationCoordinate2D
    let distanceMeters: Double
    let formattedDistance: String
    let timestamp: Date
    
    static func == (lhs: SpeedBumpAlert, rhs: SpeedBumpAlert) -> Bool {
        abs(lhs.coordinate.latitude - rhs.coordinate.latitude) < 0.0001 &&
        abs(lhs.coordinate.longitude - rhs.coordinate.longitude) < 0.0001 &&
        abs(lhs.distanceMeters - rhs.distanceMeters) < 5
    }
}

// MARK: - Voice Prompts

/// Speaks navigation prompts the way a driving app must: audible with the
/// Ring/Silent switch on silent, while the screen is locked (needs the `audio`
/// background mode), and ducking music only while speaking.
///
/// The default audio session category (`soloAmbient`) fails all three.
///
/// `@unchecked Sendable`: only used from SpeedBumpManager on the main actor, and
/// AVSpeechSynthesizer calls its delegate on the main thread.
final class VoicePrompter: NSObject, AVSpeechSynthesizerDelegate, @unchecked Sendable {
    private let synthesizer = AVSpeechSynthesizer()

    override init() {
        super.init()
        synthesizer.delegate = self
    }

    func speak(_ text: String) {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .voicePrompt,
                                    options: [.duckOthers, .interruptSpokenAudioAndMixWithOthers])
            try session.setActive(true)
        } catch {
            // Still try to speak with whatever session we have.
        }

        let utterance = AVSpeechUtterance(string: text)
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate
        utterance.voice = AVSpeechSynthesisVoice(language: "en-US")
        synthesizer.stopSpeaking(at: .immediate)
        synthesizer.speak(utterance)
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        releaseSession()
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        releaseSession()
    }

    /// Lets ducked music return to full volume.
    private func releaseSession() {
        guard !synthesizer.isSpeaking else { return }
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}

// MARK: - SpeedBumpManager

@MainActor
final class SpeedBumpManager: ObservableObject {
    @Published private(set) var bumps: [CLLocationCoordinate2D] = []
    @Published var isLoading: Bool = false
    @Published var statusDescription: String = "Ready to scan"
    @Published var lastScanTime: Date? = nil
    
    // In-Drive Proximity Alerts
    @Published var activeAlert: SpeedBumpAlert? = nil
    @Published var audioAlertsEnabled: Bool = UserDefaults.standard.object(forKey: "speed_bumps_audio_enabled") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(audioAlertsEnabled, forKey: "speed_bumps_audio_enabled")
        }
    }
    
    @Published var isEnabled: Bool = UserDefaults.standard.object(forKey: "speed_bumps_enabled") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(isEnabled, forKey: "speed_bumps_enabled")
            if !isEnabled {
                bumps = []
                fetchedSectorKeys.removeAll()
                inFlightKeys.removeAll()
                sectorBumps.removeAll()
                isLoading = false
                activeAlert = nil
                statusDescription = "Disabled"
            } else {
                statusDescription = "Enabled · Ready to scan"
            }
        }
    }
    
    // Fixed geographic sector grid step: 0.04 degrees ≈ 4.4 km
    private let sectorStep = 0.04
    private var fetchedSectorKeys = Set<String>()
    private var inFlightKeys = Set<String>()
    private var sectorBumps: [String: [CLLocationCoordinate2D]] = [:]
    
    // Disk Cache (14-day TTL)
    private let cacheTTL: TimeInterval = 14 * 86400 // 14 days
    private let cacheDirectory: URL? = {
        let fileManager = FileManager.default
        if let base = fileManager.urls(for: .cachesDirectory, in: .userDomainMask).first {
            let dir = base.appendingPathComponent("SpeedBumpsCache", isDirectory: true)
            try? fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
            return dir
        }
        return nil
    }()
    
    // Fast worldwide Overpass API mirrors (OSM France is fastest and most reliable)
    private let overpassEndpoints = [
        "https://overpass.openstreetmap.fr/api/interpreter",
        "https://overpass.kumi.systems/api/interpreter",
        "https://overpass.private.coffee/api/interpreter",
        "https://overpass-api.de/api/interpreter"
    ]
    
    // Alerting & Speech State
    private let voice = VoicePrompter()
    private var alertedBumpKeys = Set<String>()
    private var lastAlertTime: Date = .distantPast
    
    // Cooldown and request debouncing
    private var lastQueryCenter: CLLocationCoordinate2D? = nil
    
    init() {
        if isEnabled {
            statusDescription = "Enabled · Ready to scan"
        }
    }
    
    // MARK: - Public API
    
    func rescan(around coordinate: CLLocationCoordinate2D) {
        guard isEnabled else { return }
        
        let centerLatIndex = Int(floor(coordinate.latitude / sectorStep))
        let centerLonIndex = Int(floor(coordinate.longitude / sectorStep))
        
        // Evict from memory and disk for the 3x3 sectors
        for dLat in -1...1 {
            for dLon in -1...1 {
                let key = "\(centerLatIndex + dLat),\(centerLonIndex + dLon)"
                fetchedSectorKeys.remove(key)
                sectorBumps.removeValue(forKey: key)
                removeSectorFromDisk(key: key)
            }
        }
        
        rebuildBumpsList()
        fetchBumpsAround(coordinate: coordinate, isUserRefresh: true)
    }
    
    func fetchBumps(in gridCoords: [CLLocationCoordinate2D]) {
        guard isEnabled, !gridCoords.isEmpty else { return }
        
        let center: CLLocationCoordinate2D
        if gridCoords.count >= 5 {
            center = gridCoords[4] // Center point of 3x3 grid
        } else {
            center = gridCoords[0]
        }
        
        // Skip if map moved only negligibly (< 1.5 km) and we already have bumps
        if let lastCenter = lastQueryCenter {
            let loc1 = CLLocation(latitude: lastCenter.latitude, longitude: lastCenter.longitude)
            let loc2 = CLLocation(latitude: center.latitude, longitude: center.longitude)
            if loc1.distance(from: loc2) < 1500 && !bumps.isEmpty {
                return
            }
        }
        
        fetchBumpsAround(coordinate: center)
    }
    
    func fetchBumpsAround(coordinate: CLLocationCoordinate2D, isUserRefresh: Bool = false) {
        guard isEnabled else { return }
        lastQueryCenter = coordinate
        
        let centerLatIndex = Int(floor(coordinate.latitude / sectorStep))
        let centerLonIndex = Int(floor(coordinate.longitude / sectorStep))
        
        var missingKeys: [(latIdx: Int, lonIdx: Int, key: String)] = []
        var loadedFromDisk = false
        
        for dLat in -1...1 {
            for dLon in -1...1 {
                let latIdx = centerLatIndex + dLat
                let lonIdx = centerLonIndex + dLon
                let key = "\(latIdx),\(lonIdx)"
                
                if fetchedSectorKeys.contains(key) || inFlightKeys.contains(key) {
                    continue
                }
                
                // Try reading from disk cache first
                if let diskBumps = loadSectorFromDisk(key: key) {
                    fetchedSectorKeys.insert(key)
                    sectorBumps[key] = diskBumps
                    loadedFromDisk = true
                    continue
                }
                
                missingKeys.append((latIdx, lonIdx, key))
            }
        }
        
        if loadedFromDisk {
            rebuildBumpsList()
        }
        
        guard !missingKeys.isEmpty else {
            if isUserRefresh {
                statusDescription = bumps.isEmpty ? "No speed bumps mapped in OSM here" : "\(bumps.count) speed bumps active"
            }
            return
        }
        
        // Prune distant sectors in memory if cache grew too large (> 40 sectors)
        pruneDistantMemorySectors(currentCoordinate: coordinate)
        
        // Single unified bounding-box request covering all missing sectors
        Task {
            await fetchSectorsUnified(sectors: missingKeys)
        }
    }
    
    // MARK: - Route Corridor Scanning
    
    func fetchBumpsAlongRoute(coordinates: [CLLocationCoordinate2D]) async {
        guard isEnabled, coordinates.count >= 2 else { return }
        
        // Comprehensive corridor sectors:
        // Gather all sectors along the entire polyline + immediate 1-step buffer
        var corridorSectorSet = Set<String>()
        var corridorSectorList: [(latIdx: Int, lonIdx: Int, key: String)] = []
        
        // Sample points along route to cover every turn, straightaway, and destination
        let sampleStride = max(1, coordinates.count / 80)
        var sampleIndices = Array(stride(from: 0, to: coordinates.count, by: sampleStride))
        if let lastIdx = coordinates.indices.last, sampleIndices.last != lastIdx {
            sampleIndices.append(lastIdx)
        }
        
        for i in sampleIndices {
            let pt = coordinates[i]
            let centerLatIdx = Int(floor(pt.latitude / sectorStep))
            let centerLonIdx = Int(floor(pt.longitude / sectorStep))
            
            for dLat in -1...1 {
                for dLon in -1...1 {
                    let latIdx = centerLatIdx + dLat
                    let lonIdx = centerLonIdx + dLon
                    let key = "\(latIdx),\(lonIdx)"
                    if !corridorSectorSet.contains(key) {
                        corridorSectorSet.insert(key)
                        corridorSectorList.append((latIdx, lonIdx, key))
                    }
                }
            }
        }
        
        var missingKeys: [(latIdx: Int, lonIdx: Int, key: String)] = []
        var loadedDiskAny = false
        
        for sector in corridorSectorList {
            if fetchedSectorKeys.contains(sector.key) || inFlightKeys.contains(sector.key) {
                continue
            }
            
            if let diskBumps = loadSectorFromDisk(key: sector.key) {
                fetchedSectorKeys.insert(sector.key)
                sectorBumps[sector.key] = diskBumps
                loadedDiskAny = true
                continue
            }
            
            missingKeys.append(sector)
        }
        
        if loadedDiskAny {
            rebuildBumpsList()
        }
        
        guard !missingKeys.isEmpty else { return }
        
        // Fetch missing sectors sequentially in batches of max 9 sectors (prevents Overpass 429 rate limiting)
        let batchSize = 9
        for i in stride(from: 0, to: missingKeys.count, by: batchSize) {
            let batch = Array(missingKeys[i..<min(i + batchSize, missingKeys.count)])
            await fetchSectorsUnified(sectors: batch)
        }
    }
    
    // MARK: - Route Bump Counting
    
    /// Returns the count of speed bumps lying within `corridorMeters` (default 35m) of the given route polyline.
    func countBumps(along routeCoords: [CLLocationCoordinate2D], corridorMeters: Double = 35.0) -> Int {
        guard !routeCoords.isEmpty && !bumps.isEmpty else { return 0 }
        
        // Fast bounding-box pre-filtering
        var minLat = Double.infinity, maxLat = -Double.infinity
        var minLon = Double.infinity, maxLon = -Double.infinity
        for c in routeCoords {
            minLat = min(minLat, c.latitude)
            maxLat = max(maxLat, c.latitude)
            minLon = min(minLon, c.longitude)
            maxLon = max(maxLon, c.longitude)
        }
        
        let latPadding = (corridorMeters / 111320.0)
        let lonPadding = (corridorMeters / (111320.0 * cos(minLat * .pi / 180.0)))
        
        minLat -= latPadding
        maxLat += latPadding
        minLon -= lonPadding
        maxLon += lonPadding
        
        let candidateBumps = bumps.filter { b in
            b.latitude >= minLat && b.latitude <= maxLat &&
            b.longitude >= minLon && b.longitude <= maxLon
        }
        
        guard !candidateBumps.isEmpty else { return 0 }
        
        var count = 0
        for bump in candidateBumps {
            if isCoordinateWithinCorridor(bump, routeCoords: routeCoords, thresholdMeters: corridorMeters) {
                count += 1
            }
        }
        return count
    }
    
    // MARK: - In-Drive Proximity Alert
    
    func checkProximityAlert(
        userLocation: CLLocation,
        userHeading: Double?,
        activeRouteCoords: [CLLocationCoordinate2D]?
    ) {
        guard isEnabled else { return }
        
        // Check if current alert should be dismissed (user moved away or time elapsed)
        if let alert = activeAlert {
            let alertLoc = CLLocation(latitude: alert.coordinate.latitude, longitude: alert.coordinate.longitude)
            let dist = userLocation.distance(from: alertLoc)
            if dist > 200 || Date().timeIntervalSince(alert.timestamp) > 8.0 {
                activeAlert = nil
            }
        }
        
        // Minimum speed of 1.5 m/s (~5.4 km/h) to avoid noise when standing still
        guard userLocation.speed > 1.5 || (activeRouteCoords != nil && !activeRouteCoords!.isEmpty) else {
            return
        }
        
        let userCoord = userLocation.coordinate
        let warningThresholdMeters: Double = 140.0 // Alert within 140m
        
        // Find bumps within warning distance
        var nearestBump: CLLocationCoordinate2D? = nil
        var nearestDistance: Double = Double.infinity
        
        for bump in bumps {
            // Fast degree pre-check
            if abs(bump.latitude - userCoord.latitude) > 0.002 || abs(bump.longitude - userCoord.longitude) > 0.002 {
                continue
            }
            
            let bumpLoc = CLLocation(latitude: bump.latitude, longitude: bump.longitude)
            let dist = userLocation.distance(from: bumpLoc)
            
            if dist <= warningThresholdMeters && dist >= 15.0 {
                // Directional check: Is bump in front of the vehicle?
                var isAhead = true
                if let heading = userHeading, heading >= 0 {
                    let bearing = calculateBearing(from: userCoord, to: bump)
                    var angleDiff = abs(heading - bearing).truncatingRemainder(dividingBy: 360)
                    if angleDiff > 180 { angleDiff = 360 - angleDiff }
                    if angleDiff > 65 {
                        isAhead = false
                    }
                }
                
                if isAhead && dist < nearestDistance {
                    nearestDistance = dist
                    nearestBump = bump
                }
            }
        }
        
        guard let targetBump = nearestBump else { return }
        
        let bumpKey = String(format: "%.4f,%.4f", targetBump.latitude, targetBump.longitude)
        let now = Date()
        
        // Avoid repeated triggers for the same bump within 30 seconds
        if alertedBumpKeys.contains(bumpKey) && now.timeIntervalSince(lastAlertTime) < 30 {
            return
        }
        
        alertedBumpKeys.insert(bumpKey)
        lastAlertTime = now
        
        let formattedDist = "\(Int(nearestDistance))m"
        let alert = SpeedBumpAlert(
            coordinate: targetBump,
            distanceMeters: nearestDistance,
            formattedDistance: formattedDist,
            timestamp: now
        )
        self.activeAlert = alert
        
        // Trigger Haptic Feedback
        let feedbackGenerator = UIImpactFeedbackGenerator(style: .heavy)
        feedbackGenerator.impactOccurred()
        
        // Trigger Voice Cue
        if audioAlertsEnabled {
            speakAlert(distanceMeters: nearestDistance)
        }
    }
    
    private func speakAlert(distanceMeters: Double) {
        let roundedMeters = Int(round(distanceMeters / 10.0) * 10)
        voice.speak("Caution: Speed bump ahead in \(roundedMeters) meters")
    }
    
    // MARK: - Networking (Single Unified Request with Failover)
    
    private func fetchSectorsUnified(sectors: [(latIdx: Int, lonIdx: Int, key: String)]) async {
        guard !sectors.isEmpty else { return }
        for s in sectors { inFlightKeys.insert(s.key) }
        
        isLoading = true
        statusDescription = "Scanning \(sectors.count) sector\(sectors.count == 1 ? "" : "s") in OSM..."
        
        // Calculate the bounding box enclosing all requested sectors
        let minLatIdx = sectors.map { $0.latIdx }.min() ?? 0
        let maxLatIdx = sectors.map { $0.latIdx }.max() ?? 0
        let minLonIdx = sectors.map { $0.lonIdx }.min() ?? 0
        let maxLonIdx = sectors.map { $0.lonIdx }.max() ?? 0
        
        let s = Double(minLatIdx) * sectorStep
        let n = Double(maxLatIdx + 1) * sectorStep
        let w = Double(minLonIdx) * sectorStep
        let e = Double(maxLonIdx + 1) * sectorStep
        
        let sStr = String(format: "%.5f", locale: Locale(identifier: "en_US_POSIX"), s)
        let wStr = String(format: "%.5f", locale: Locale(identifier: "en_US_POSIX"), w)
        let nStr = String(format: "%.5f", locale: Locale(identifier: "en_US_POSIX"), n)
        let eStr = String(format: "%.5f", locale: Locale(identifier: "en_US_POSIX"), e)
        
        // Query covers bumps, humps, speed tables, cushions, rumble strips, and general traffic calming
        let query = """
        [out:json][timeout:15];
        (
          node["traffic_calming"~"bump|hump|table|cushion|rumble_strip|yes"](\(sStr),\(wStr),\(nStr),\(eStr));
          way["traffic_calming"~"bump|hump|table|cushion|rumble_strip|yes"](\(sStr),\(wStr),\(nStr),\(eStr));
        );
        out center;
        """
        
        var fetchedData: Data? = nil
        
        // Try endpoints in sequence (primary + mirrors)
        for endpoint in overpassEndpoints {
            guard let url = URL(string: endpoint) else { continue }
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.timeoutInterval = 10.0
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            request.setValue("Klevmapp/2.0 (iOS)", forHTTPHeaderField: "User-Agent")
            request.setValue("gzip, deflate", forHTTPHeaderField: "Accept-Encoding")
            
            let encodedQuery = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? query
            request.httpBody = "data=\(encodedQuery)".data(using: .utf8)
            
            do {
                let (data, response) = try await URLSession.shared.data(for: request)
                if let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) {
                    fetchedData = data
                    break // Success!
                }
            } catch {
                // Failover to next mirror
                continue
            }
        }
        
        for sector in sectors {
            inFlightKeys.remove(sector.key)
        }
        isLoading = !inFlightKeys.isEmpty
        
        guard let data = fetchedData else {
            statusDescription = bumps.isEmpty ? "Network error · Tap to retry" : "\(bumps.count) speed bumps active"
            return
        }
        
        do {
            let decoded = try JSONDecoder().decode(OverpassResponse.self, from: data)
            let validCoords = decoded.elements.compactMap { $0.coordinate }
            
            // Group newly fetched coordinates into their respective sector keys
            var newSectorBuckets: [String: [CLLocationCoordinate2D]] = [:]
            for s in sectors {
                newSectorBuckets[s.key] = []
            }
            
            for coord in validCoords {
                let cLatIdx = Int(floor(coord.latitude / sectorStep))
                let cLonIdx = Int(floor(coord.longitude / sectorStep))
                let cKey = "\(cLatIdx),\(cLonIdx)"
                
                if newSectorBuckets[cKey] != nil {
                    newSectorBuckets[cKey]?.append(coord)
                } else if fetchedSectorKeys.contains(cKey) {
                    // Already exists
                } else {
                    newSectorBuckets[cKey] = [coord]
                }
            }
            
            for (key, bList) in newSectorBuckets {
                fetchedSectorKeys.insert(key)
                sectorBumps[key] = bList
                saveSectorToDisk(key: key, bumps: bList)
            }
            
            lastScanTime = Date()
            rebuildBumpsList()
            
            if bumps.isEmpty {
                statusDescription = "No speed bumps mapped in OSM here"
            } else {
                statusDescription = "\(bumps.count) speed bump\(bumps.count == 1 ? "" : "s") found"
            }
        } catch {
            statusDescription = bumps.isEmpty ? "Server error · Tap to retry" : "\(bumps.count) speed bumps active"
        }
    }
    
    // MARK: - Cache & State Helpers
    
    private func rebuildBumpsList() {
        var allBumps: [CLLocationCoordinate2D] = []
        for (_, bList) in sectorBumps {
            allBumps.append(contentsOf: bList)
        }
        self.bumps = allBumps
    }
    
    private func pruneDistantMemorySectors(currentCoordinate: CLLocationCoordinate2D) {
        guard sectorBumps.count > 40 else { return }
        
        let centerLatIdx = Int(floor(currentCoordinate.latitude / sectorStep))
        let centerLonIdx = Int(floor(currentCoordinate.longitude / sectorStep))
        
        // Sort sector keys by distance from center
        let sortedKeys = sectorBumps.keys.sorted { k1, k2 in
            let p1 = parseKey(k1)
            let p2 = parseKey(k2)
            let d1 = (p1.0 - centerLatIdx) * (p1.0 - centerLatIdx) + (p1.1 - centerLonIdx) * (p1.1 - centerLonIdx)
            let d2 = (p2.0 - centerLatIdx) * (p2.0 - centerLatIdx) + (p2.1 - centerLonIdx) * (p2.1 - centerLonIdx)
            return d1 > d2
        }
        
        // Remove the 15 farthest sectors from memory (they remain on disk)
        for key in sortedKeys.prefix(15) {
            sectorBumps.removeValue(forKey: key)
            fetchedSectorKeys.remove(key)
        }
    }
    
    private func parseKey(_ key: String) -> (Int, Int) {
        let parts = key.split(separator: ",").compactMap { Int($0) }
        if parts.count == 2 {
            return (parts[0], parts[1])
        }
        return (0, 0)
    }
    
    // MARK: - Disk Persistence
    
    private func sectorFileURL(key: String) -> URL? {
        cacheDirectory?.appendingPathComponent("sector_\(key).json")
    }
    
    private func loadSectorFromDisk(key: String) -> [CLLocationCoordinate2D]? {
        guard let url = sectorFileURL(key: key),
              let data = try? Data(contentsOf: url),
              let cached = try? JSONDecoder().decode(CachedSector.self, from: data) else {
            return nil
        }
        
        // Expire after TTL
        if Date().timeIntervalSince(cached.timestamp) > cacheTTL {
            try? FileManager.default.removeItem(at: url)
            return nil
        }
        
        return cached.coordinates.map { $0.clCoordinate }
    }
    
    private func saveSectorToDisk(key: String, bumps: [CLLocationCoordinate2D]) {
        guard let url = sectorFileURL(key: key) else { return }
        let codables = bumps.map { CodableCoordinate(latitude: $0.latitude, longitude: $0.longitude) }
        let cached = CachedSector(key: key, timestamp: Date(), coordinates: codables)
        if let data = try? JSONEncoder().encode(cached) {
            try? data.write(to: url, options: .atomic)
        }
    }
    
    private func removeSectorFromDisk(key: String) {
        guard let url = sectorFileURL(key: key) else { return }
        try? FileManager.default.removeItem(at: url)
    }
    
    // MARK: - Spatial Math Utilities
    
    private func calculateBearing(from start: CLLocationCoordinate2D, to end: CLLocationCoordinate2D) -> Double {
        let lat1 = start.latitude * .pi / 180.0
        let lon1 = start.longitude * .pi / 180.0
        let lat2 = end.latitude * .pi / 180.0
        let lon2 = end.longitude * .pi / 180.0
        
        let dLon = lon2 - lon1
        let y = sin(dLon) * cos(lat2)
        let x = cos(lat1) * sin(lat2) - sin(lat1) * cos(lat2) * cos(dLon)
        let radians = atan2(y, x)
        let degrees = radians * 180.0 / .pi
        return (degrees + 360.0).truncatingRemainder(dividingBy: 360.0)
    }
    
    private func isCoordinateWithinCorridor(
        _ coord: CLLocationCoordinate2D,
        routeCoords: [CLLocationCoordinate2D],
        thresholdMeters: Double
    ) -> Bool {
        guard routeCoords.count >= 2 else { return false }
        
        let latPadding = thresholdMeters / 110540.0
        let lonPadding = thresholdMeters / (111320.0 * cos(coord.latitude * .pi / 180.0))
        
        for i in 0..<(routeCoords.count - 1) {
            let p1 = routeCoords[i]
            let p2 = routeCoords[i + 1]
            
            let minLat = min(p1.latitude, p2.latitude) - latPadding
            let maxLat = max(p1.latitude, p2.latitude) + latPadding
            let minLon = min(p1.longitude, p2.longitude) - lonPadding
            let maxLon = max(p1.longitude, p2.longitude) + lonPadding
            
            if coord.latitude >= minLat && coord.latitude <= maxLat &&
               coord.longitude >= minLon && coord.longitude <= maxLon {
                let dist = distanceToSegment(p: coord, a: p1, b: p2)
                if dist <= thresholdMeters {
                    return true
                }
            }
        }
        return false
    }
    
    private func distanceToSegment(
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
}
