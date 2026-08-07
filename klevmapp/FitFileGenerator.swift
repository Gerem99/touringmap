import Foundation
import CoreLocation
import FITSwiftSDK // This will require adding the Garmin FIT Swift SDK package

class FitFileGenerator {
    
    enum FitError: Error {
        case generationFailed
        case noData
    }
    
    static func generateFitFile(
        route: [CLLocationCoordinate2D],
        elevationProfile: [ElevationPoint],
        distanceMeters: Double,
        durationSeconds: Double,
        mode: TransportMode
    ) throws -> URL {
        guard !route.isEmpty else { throw FitError.noData }
        
        let fileName = "klevmapp_activity_\(Int(Date().timeIntervalSince1970)).fit"
        let tempDir = FileManager.default.temporaryDirectory
        let fileURL = tempDir.appendingPathComponent(fileName)
        
        var messages: [Mesg] = []
        let startTime = DateTime(date: Date().addingTimeInterval(-durationSeconds))
        let endTime = DateTime(date: Date())
        
        // 1. File ID Message
        let fileIdMesg = FileIdMesg()
        try fileIdMesg.setType(.activity)
        try fileIdMesg.setManufacturer(.development)
        try fileIdMesg.setProduct(0)
        try fileIdMesg.setTimeCreated(startTime)
        try fileIdMesg.setSerialNumber(UInt32.random(in: 1..<UInt32.max))
        
        // 2. Event Message (Start)
        let eventMesgStart = EventMesg()
        try eventMesgStart.setTimestamp(startTime)
        try eventMesgStart.setEvent(.timer)
        try eventMesgStart.setEventType(.start)
        messages.append(eventMesgStart)
        
        // 3. Record Messages (The actual GPS track)
        // We will interpolate the duration across the route points
        let stepDuration = durationSeconds / Double(route.count)
        let stepDistance = distanceMeters / Double(route.count)
        
        for (index, coord) in route.enumerated() {
            let recordTime = DateTime(date: startTime.date.addingTimeInterval(stepDuration * Double(index)))
            let recordMesg = RecordMesg()
            try recordMesg.setTimestamp(recordTime)
            
            // FIT coordinates are semicircles (degrees * (2^31 / 180))
            let semicirclesPerDegree = (pow(2.0, 31.0) / 180.0)
            try recordMesg.setPositionLat(Int32(coord.latitude * semicirclesPerDegree))
            try recordMesg.setPositionLong(Int32(coord.longitude * semicirclesPerDegree))
            
            try recordMesg.setDistance(Float64(stepDistance * Double(index)))
            
            // Find approximate elevation
            if !elevationProfile.isEmpty {
                let currentDistance = stepDistance * Double(index)
                // Find closest elevation point
                if let closestElev = elevationProfile.min(by: { abs($0.distance - currentDistance) < abs($1.distance - currentDistance) }) {
                    try recordMesg.setAltitude(Float64(closestElev.elevation))
                }
            }
            
            messages.append(recordMesg)
        }
        
        // 4. Event Message (Stop)
        let eventMesgStop = EventMesg()
        try eventMesgStop.setTimestamp(endTime)
        try eventMesgStop.setEvent(.timer)
        try eventMesgStop.setEventType(.stopAll)
        messages.append(eventMesgStop)
        
        // 5. Lap Message
        let lapMesg = LapMesg()
        try lapMesg.setMessageIndex(0)
        try lapMesg.setTimestamp(endTime)
        try lapMesg.setStartTime(startTime)
        try lapMesg.setTotalElapsedTime(Float64(durationSeconds))
        try lapMesg.setTotalTimerTime(Float64(durationSeconds))
        try lapMesg.setTotalDistance(Float64(distanceMeters))
        messages.append(lapMesg)
        
        // 6. Session Message
        let sessionMesg = SessionMesg()
        try sessionMesg.setMessageIndex(0)
        try sessionMesg.setTimestamp(endTime)
        try sessionMesg.setStartTime(startTime)
        try sessionMesg.setTotalElapsedTime(Float64(durationSeconds))
        try sessionMesg.setTotalTimerTime(Float64(durationSeconds))
        try sessionMesg.setTotalDistance(Float64(distanceMeters))
        
        switch mode {
        case .cycling:
            try sessionMesg.setSport(.cycling)
            try sessionMesg.setSubSport(.generic)
        case .walking:
            try sessionMesg.setSport(.walking)
            try sessionMesg.setSubSport(.generic)
        case .driving:
            try sessionMesg.setSport(.driving)
            try sessionMesg.setSubSport(.generic)
        default:
            try sessionMesg.setSport(.generic)
        }
        
        try sessionMesg.setFirstLapIndex(0)
        try sessionMesg.setNumLaps(1)
        messages.append(sessionMesg)
        
        // 7. Activity Message
        let activityMesg = ActivityMesg()
        try activityMesg.setTimestamp(endTime)
        try activityMesg.setTotalTimerTime(Float64(durationSeconds))
        try activityMesg.setNumSessions(1)
        let timezoneOffset = TimeZone.current.secondsFromGMT()
        try activityMesg.setLocalTimestamp(LocalDateTime(Int(endTime.timestamp) + timezoneOffset))
        messages.append(activityMesg)
        
        // 8. Encode and write
        let encoder = Encoder()
        encoder.write(mesg: fileIdMesg)
        encoder.write(mesgs: messages)
        let encodedData = encoder.close()
        
        try encodedData.write(to: fileURL)
        return fileURL
    }
}

// Helper extension to initialize DateTime from Foundation Date
extension DateTime {
    init(date: Date) {
        // FIT Epoch is Dec 31, 1989 00:00:00 UTC.
        // Unix Epoch is Jan 1, 1970 00:00:00 UTC.
        // Difference is 631065600 seconds.
        let fitEpochOffset: TimeInterval = 631065600
        self.init(timestamp: UInt32(date.timeIntervalSince1970 - fitEpochOffset))
    }
    
    var date: Date {
        let fitEpochOffset: TimeInterval = 631065600
        return Date(timeIntervalSince1970: TimeInterval(timestamp) + fitEpochOffset)
    }
}
