import XCTest
@testable import MeteoBaras

final class MeteoBarasTests: XCTestCase {
    private func makeForecast(_ time: String) -> ForecastTimestamp {
        ForecastTimestamp(
            forecastTimeUtc: time,
            airTemperature: nil,
            feelsLikeTemperature: nil,
            windSpeed: nil,
            windGust: nil,
            windDirection: nil,
            cloudCover: nil,
            seaLevelPressure: nil,
            relativeHumidity: nil,
            totalPrecipitation: nil,
            conditionCode: nil
        )
    }

    func testFilterForecastsKeepsCurrentEntryAndEverythingAfter() {
        let now = WeatherFormatting.parseUTC("2026-12-22 09:23:00")!
        let times = [
            "2026-12-22 07:00:00",
            "2026-12-22 08:00:00",
            "2026-12-22 09:00:00",
            "2026-12-22 10:00:00",
            "2026-12-22 11:00:00"
        ]
        let filtered = WeatherFormatting.filterForecasts(times.map(makeForecast), now: now)
        XCTAssertEqual(filtered.map(\.forecastTimeUtc), Array(times[2...]))
    }

    func testFilterForecastsUsesLastEntryBeforeNowForThreeHourlyData() {
        let now = WeatherFormatting.parseUTC("2026-12-22 10:30:00")!
        let times = [
            "2026-12-22 06:00:00",
            "2026-12-22 09:00:00",
            "2026-12-22 12:00:00",
            "2026-12-22 15:00:00"
        ]
        let filtered = WeatherFormatting.filterForecasts(times.map(makeForecast), now: now)
        XCTAssertEqual(filtered.map(\.forecastTimeUtc), Array(times[1...]))
    }

    func testFilterForecastsKeepsLastEntryWhenAllArePast() {
        let now = WeatherFormatting.parseUTC("2026-12-22 23:00:00")!
        let times = [
            "2026-12-22 06:00:00",
            "2026-12-22 09:00:00",
            "2026-12-22 12:00:00"
        ]
        let filtered = WeatherFormatting.filterForecasts(times.map(makeForecast), now: now)
        XCTAssertEqual(filtered.map(\.forecastTimeUtc), [times.last!])
    }

    func testTemperatureFormattingAvoidsNegativeZero() {
        XCTAssertEqual(TemperatureFormat.celsius(-0.4), "0°C")
        XCTAssertEqual(TemperatureFormat.degrees(-0.4), "0°")
        XCTAssertEqual(TemperatureFormat.celsius(-0.6), "-1°C")
        XCTAssertEqual(TemperatureFormat.celsius(12.4), "12°C")
    }

    func testNearestStationRespectsDistanceLimit() {
        let stations = [
            StationInfo(
                code: "near",
                name: "Near",
                coordinates: Coordinates(latitude: 54.0, longitude: 25.0)
            ),
            StationInfo(
                code: "far",
                name: "Far",
                coordinates: Coordinates(latitude: 54.4, longitude: 25.0)
            )
        ]
        let close = Coordinates(latitude: 54.05, longitude: 25.0)
        XCTAssertEqual(stations.nearest(to: close)?.code, "near")
        XCTAssertNil(stations.nearest(to: Coordinates(latitude: 54.0, longitude: 27.0)))
        XCTAssertNil(stations.nearest(to: close, maximumDistanceKm: 1))
    }

    func testPlaceDecodesWithoutAdministrativeDivision() throws {
        let json = """
        {
            "code": "vilnius",
            "name": "Vilnius",
            "coordinates": {"latitude": 54.6872, "longitude": 25.2797}
        }
        """.data(using: .utf8)!
        let place = try JSONDecoder().decode(Place.self, from: json)
        XCTAssertEqual(place.code, "vilnius")
        XCTAssertEqual(place.name, "Vilnius")
        XCTAssertNil(place.administrativeDivision)
    }
}
