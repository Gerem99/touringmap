import Foundation

/// Third-party keys used by the app.
///
/// NOTE: these are **not** secrets. Any key shipped in an iOS binary can be
/// extracted from it, so keeping them out of source would not protect them.
/// The real mitigation is server-side restriction:
///
///   * Google Maps — in Google Cloud Console, restrict the key to the iOS
///     bundle ID `com.kareemosman.klevmapp` and to the "Maps SDK for iOS" API,
///     then set a quota cap.
///   * OpenWeatherMap — the tile key is visible in every tile request URL.
///     Keep it on a free/limited plan and rotate it if usage looks wrong.
///
/// They live here so there is one place to rotate them.
enum APIKeys {
    static let googleMaps = "YOUR_GOOGLE_MAPS_API_KEY_HERE"
    static let openWeatherMap = "YOUR_OPENWEATHERMAP_API_KEY_HERE"
}
