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
