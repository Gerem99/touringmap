import SwiftUI
import GoogleMaps

@main
struct klevmappApp: App {

	// This init() function runs exactly once when the app first launches
	init() {
		GMSServices.provideAPIKey(APIKeys.googleMaps)
	}

	var body: some Scene {
		WindowGroup {
			ContentView()
		}
	}
}
import Foundation
import CoreLocation
import Combine

struct RecordedTour: Identifiable, Codable {
    let id: UUID
    let startTime: Date
    var endTime: Date
    var totalDistanceMeters: Double
    var totalDurationSeconds: Double
    
    struct Point: Codable {
        let latitude: Double
        let longitude: Double
        let altitude: Double
        let timestamp: Date
    }
    var points: [Point]
}

enum RecordingState {
    case stopped
    case recording
    case paused
}

@MainActor
final class TourRecorder: ObservableObject {
    @Published var state: RecordingState = .stopped
    @Published var currentTour: RecordedTour?
    
    // Live metrics
    @Published var liveDistance: Double = 0
    @Published var liveDuration: Double = 0
    
    private var timer: Timer?
    
    func startRecording(at location: CLLocation) {
        state = .recording
        let newTour = RecordedTour(
            id: UUID(),
            startTime: Date(),
            endTime: Date(),
            totalDistanceMeters: 0,
            totalDurationSeconds: 0,
            points: []
        )
        currentTour = newTour
        liveDistance = 0
        liveDuration = 0
        addPoint(location)
        startTimer()
    }
    
    func pauseRecording() {
        state = .paused
        stopTimer()
    }
    
    func resumeRecording() {
        state = .recording
        startTimer()
    }
    
    func stopRecording() {
        state = .stopped
        stopTimer()
        currentTour?.endTime = Date()
        // Here we would save it to history
        if let tour = currentTour, tour.points.count > 1 {
            saveTourToHistory(tour)
        }
    }
    
    func processNewLocation(_ location: CLLocation) {
        guard state == .recording, currentTour != nil else { return }
        
        let point = RecordedTour.Point(
            latitude: location.coordinate.latitude,
            longitude: location.coordinate.longitude,
            altitude: location.altitude,
            timestamp: location.timestamp
        )
        
        if let lastPoint = currentTour?.points.last {
            let lastLoc = CLLocation(latitude: lastPoint.latitude, longitude: lastPoint.longitude)
            let distance = location.distance(from: lastLoc)
            // Filter out tiny GPS jitters
            if distance > 2 {
                liveDistance += distance
                currentTour?.totalDistanceMeters = liveDistance
                currentTour?.points.append(point)
            }
        } else {
            currentTour?.points.append(point)
        }
    }
    
    private func addPoint(_ location: CLLocation) {
        let point = RecordedTour.Point(
            latitude: location.coordinate.latitude,
            longitude: location.coordinate.longitude,
            altitude: location.altitude,
            timestamp: location.timestamp
        )
        currentTour?.points.append(point)
    }
    
    private func startTimer() {
        timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.liveDuration += 1
                self?.currentTour?.totalDurationSeconds = self?.liveDuration ?? 0
            }
        }
    }
    
    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }
    
    // MARK: - History Persistence
    @Published var history: [RecordedTour] = []
    
    private var historyURL: URL {
        let paths = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)
        return paths[0].appendingPathComponent("tours_history.json")
    }
    
    func loadHistory() {
        guard let data = try? Data(contentsOf: historyURL) else { return }
        if let decoded = try? JSONDecoder().decode([RecordedTour].self, from: data) {
            history = decoded
        }
    }
    
    private func saveTourToHistory(_ tour: RecordedTour) {
        history.insert(tour, at: 0)
        do {
            let data = try JSONEncoder().encode(history)
            try data.write(to: historyURL)
        } catch {
            print("Failed to save history: \(error)")
        }
    }
    
    func deleteHistory(at offsets: IndexSet) {
        history.remove(atOffsets: offsets)
        do {
            let data = try JSONEncoder().encode(history)
            try data.write(to: historyURL)
        } catch {
            print("Failed to save history: \(error)")
        }
    }
}
