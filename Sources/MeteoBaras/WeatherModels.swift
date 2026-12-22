import Foundation

// MARK: - Place Models

struct Place: Codable, Identifiable, Sendable {
    let code: String
    let name: String
    let administrativeDivision: String?
    let coordinates: Coordinates
    
    var id: String { code }
}

struct Coordinates: Codable, Sendable {
    let latitude: Double
    let longitude: Double
}

// MARK: - Forecast Models

struct ForecastResponse: Codable, Sendable {
    let place: PlaceInfo
    let forecastType: String
    let forecastTimestamps: [ForecastTimestamp]
}

struct PlaceInfo: Codable, Sendable {
    let code: String
    let name: String
    let administrativeDivision: String?
    let country: String?
    let countryCode: String?
    let coordinates: Coordinates
}

struct ForecastTimestamp: Codable, Sendable {
    let forecastTimeUtc: String
    let airTemperature: Double?
    let feelsLikeTemperature: Double?
    let windSpeed: Double?
    let windGust: Double?
    let windDirection: Int?
    let cloudCover: Int?
    let seaLevelPressure: Double?
    let relativeHumidity: Int?
    let totalPrecipitation: Double?
    let conditionCode: String?
}

// MARK: - Observation Models

struct ObservationResponse: Codable, Sendable {
    let station: StationInfo
    let observations: [Observation]
}

struct StationInfo: Codable, Sendable {
    let code: String
    let name: String
    let coordinates: Coordinates
}

struct Observation: Codable, Sendable {
    let observationTimeUtc: String
    let airTemperature: Double?
    let feelsLikeTemperature: Double?
    let windSpeed: Double?
    let windGust: Double?
    let windDirection: Int?
    let cloudCover: Int?
    let seaLevelPressure: Double?
    let relativeHumidity: Int?
    let precipitation: Double?
    let snowDepth: Double?
    let conditionCode: String?
}

// MARK: - Utility

extension Coordinates {
    func distance(to other: Coordinates) -> Double {
        let earthRadius: Double = 6371.0
        let lat1 = latitude * .pi / 180
        let lat2 = other.latitude * .pi / 180
        let dLat = (other.latitude - latitude) * .pi / 180
        let dLon = (other.longitude - longitude) * .pi / 180
        
        let a = sin(dLat / 2) * sin(dLat / 2) +
            cos(lat1) * cos(lat2) *
            sin(dLon / 2) * sin(dLon / 2)
        let c = 2 * atan2(sqrt(a), sqrt(1 - a))
        
        return earthRadius * c
    }
}

extension Array where Element == StationInfo {
    func nearest(to coordinates: Coordinates, maximumDistanceKm: Double = 30) -> StationInfo? {
        guard let nearest = self.min(by: {
            $0.coordinates.distance(to: coordinates) <
                $1.coordinates.distance(to: coordinates)
        }) else { return nil }
        guard nearest.coordinates.distance(to: coordinates) <= maximumDistanceKm else {
            return nil
        }
        return nearest
    }
}

// MARK: - Formatting

enum TemperatureFormat {
    static func rounded(_ value: Double) -> Int {
        Int(value.rounded())
    }

    static func celsius(_ value: Double) -> String {
        "\(rounded(value))°C"
    }

    static func degrees(_ value: Double) -> String {
        "\(rounded(value))°"
    }
}

enum WeatherFormatting {
    private static let utcFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        formatter.timeZone = TimeZone(identifier: "UTC")
        return formatter
    }()

    private static let localTimeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH:mm"
        formatter.timeZone = .autoupdatingCurrent
        return formatter
    }()

    static func parseUTC(_ string: String) -> Date? {
        utcFormatter.date(from: string)
    }

    static func formatTime(_ utcString: String) -> String {
        guard let date = parseUTC(utcString) else { return "" }
        return localTimeFormatter.string(from: date)
    }

    static func filterForecasts(_ forecasts: [ForecastTimestamp], now: Date = Date()) -> [ForecastTimestamp] {
        guard !forecasts.isEmpty else { return [] }
        var lastIndexAtOrBeforeNow: Int?
        for (index, forecast) in forecasts.enumerated() {
            guard let date = parseUTC(forecast.forecastTimeUtc) else { continue }
            if date <= now {
                lastIndexAtOrBeforeNow = index
            }
        }
        if let lastIndexAtOrBeforeNow {
            return Array(forecasts[lastIndexAtOrBeforeNow...])
        }
        return forecasts
    }
}
