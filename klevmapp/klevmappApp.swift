import SwiftUI
import GoogleMaps

@main
struct klevmappApp: App {

	// This init() function runs exactly once when the app first launches
	init() {
		GMSServices.provideAPIKey(APIKeys.googleMaps)
        
        // Cache configuration for poor coverage and offline resilience
        let memoryCapacity = 25 * 1024 * 1024 // 25 MB RAM
        let diskCapacity = 100 * 1024 * 1024  // 100 MB Disk
        let cache = URLCache(memoryCapacity: memoryCapacity, diskCapacity: diskCapacity, diskPath: "klevmapp_cache")
        URLCache.shared = cache
        
        ExpirationReminder.shared.setupReminder()
	}

	var body: some Scene {
		WindowGroup {
			ContentView()
		}
	}
}
