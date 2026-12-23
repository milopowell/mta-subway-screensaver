import Foundation

/// What's falling on New York: rain, snow, both (sleet, or a mix), or nothing. Drawn over the map by WeatherLayer.
///
/// It comes from the National Weather Service's station reports (api.weather.gov: free, no key), read as data
/// rather than from their wording: each report lists what the station sees, with its intensity.
struct Weather: Equatable, Sendable {
    enum Intensity: Int, Comparable, Sendable {
        case light, moderate, heavy
        static func < (a: Intensity, b: Intensity) -> Bool { a.rawValue < b.rawValue }
    }

    var rain: Intensity?
    var snow: Intensity?

    static let dry = Weather()
    var isDry: Bool { self == .dry }

    /// Weather to try out on a dry day: the preview app's Debug > Weather menu and `--weather NAME`.
    static let samples: [(name: String, title: String, weather: Weather)] = [
        ("dry", "Dry", .dry),
        ("light-rain", "Light Rain", Weather(rain: .light)),
        ("rain", "Rain", Weather(rain: .moderate)),
        ("heavy-rain", "Heavy Rain", Weather(rain: .heavy)),
        ("light-snow", "Light Snow", Weather(snow: .light)),
        ("snow", "Snow", Weather(snow: .moderate)),
        ("heavy-snow", "Heavy Snow", Weather(snow: .heavy)),
        ("sleet", "Rain and Snow", Weather(rain: .light, snow: .light)),
    ]

    // ---- The station reports ----

    /// Where the weather is read: LaGuardia Airport, which reports every 5 minutes, then Central Park when LaGuardia has no
    /// usable report. (Central Park only reports once an hour, and in a week of December 2026 missed about 1 in 8.)
    static let stations = ["KLGA", "KNYC"]
    /// An older report than this no longer says what's falling now.
    static let maxAge: TimeInterval = 90 * 60

    static func url(station: String) -> URL {
        URL(string: "https://api.weather.gov/stations/\(station)/observations/latest")!
    }

    /// The parts of a report that matter here.
    private struct Report: Decodable {
        struct Properties: Decodable {
            let timestamp: String
            let rawMessage: String?
            let presentWeather: [Phenomenon]?
            let temperature: Measurement?
        }
        struct Phenomenon: Decodable {
            let intensity: String?  // "light", "heavy", or nothing for in between
            let modifier: String?
            let weather: String?
            let rawString: String?
            let inVicinity: Bool?
        }
        struct Measurement: Decodable { let value: Double? }
        let properties: Properties
    }

    /// Reads one report; nil if it can't be read, is too old, or the station's rain and snow sensor is out.
    static func read(_ data: Data, now: Double) -> Weather? {
        guard let report = try? JSONDecoder().decode(Report.self, from: data).properties,
              let time = ISO8601DateFormatter().date(from: report.timestamp)?.timeIntervalSince1970, now - time <= maxAge,
              let seen = report.presentWeather,
              report.rawMessage?.contains("PWINO") != true  // "present weather information not available"
        else { return nil }
        var weather = Weather.dry
        for item in seen {
            // Not falling here: showers somewhere nearby, or snow the wind lifts off the ground.
            if item.inVicinity == true || ["blowing", "low_drifting"].contains(item.modifier) { continue }
            let intensity: Intensity = item.intensity == "light" ? .light : item.intensity == "heavy" ? .heavy : .moderate
            let raw = item.rawString ?? ""
            switch item.weather {
            case "rain": weather.add(rain: intensity)
            case "drizzle": weather.add(rain: .light)
            case "snow", "snow_grains", "snow_pellets": weather.add(snow: intensity)
            case "ice_pellets", "hail": weather.add(rain: intensity, snow: intensity)  // sleet: some of each
            case "thunderstorms":  // on their own just thunder, but the code can include what falls ("TSRA")
                if raw.contains("RA") { weather.add(rain: intensity) }
                if raw.contains("SN") { weather.add(snow: intensity) }
            case "unknown":  // the sensor can't tell which, so go by the temperature
                if let celsius = report.temperature?.value, celsius <= 1 { weather.add(snow: .light) } else { weather.add(rain: .light) }
            default: break  // fog, mist, haze and the like
            }
        }
        return weather
    }

    /// Two reports of the same kind (drizzle and rain): the stronger one counts.
    private mutating func add(rain: Intensity? = nil, snow: Intensity? = nil) {
        if let rain { self.rain = max(self.rain ?? rain, rain) }
        if let snow { self.snow = max(self.snow ?? snow, snow) }
    }
}
