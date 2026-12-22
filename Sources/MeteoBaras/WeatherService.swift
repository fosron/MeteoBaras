import Foundation

enum WeatherServiceError: LocalizedError, Sendable {
    case httpStatus(Int)

    var errorDescription: String? {
        switch self {
        case .httpStatus(let status):
            return "Weather service returned HTTP \(status)."
        }
    }
}

/// Fetches weather data from the meteo.lt API.
actor WeatherService {
    
    static let shared = WeatherService()
    private let baseURL = "https://api.meteo.lt/v1"
    private let decoder = JSONDecoder()
    
    /// Cached list of all available places.
    private var cachedPlaces: [Place]?
    private var placesTask: Task<[Place], Error>?

    /// Cached list of all observation stations.
    private var cachedStations: [StationInfo]?
    private var stationsTask: Task<[StationInfo], Error>?

    private func request(path: String) async throws -> Data {
        guard let url = URL(string: "\(baseURL)\(path)") else {
            throw URLError(.badURL)
        }
        let (data, response) = try await URLSession.shared.data(from: url)
        guard let http = response as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }
        guard (200..<300).contains(http.statusCode) else {
            throw WeatherServiceError.httpStatus(http.statusCode)
        }
        return data
    }
    
    /// Fetches all available places from the API.
    func fetchPlaces() async throws -> [Place] {
        if let cachedPlaces {
            return cachedPlaces
        }
        if let task = placesTask {
            return try await task.value
        }
        let task = Task {
            let data = try await self.request(path: "/places")
            return try self.decoder.decode([Place].self, from: data)
        }
        placesTask = task
        do {
            let places = try await task.value
            cachedPlaces = places
            placesTask = nil
            return places
        } catch {
            placesTask = nil
            throw error
        }
    }
    
    /// Finds the nearest place to the given coordinates.
    func findNearestPlace(to coordinates: Coordinates) async throws -> Place {
        let places = try await fetchPlaces()
        return places.min(by: {
            $0.coordinates.distance(to: coordinates) <
                $1.coordinates.distance(to: coordinates)
        })!
    }

    /// Fetches all observation stations from the API.
    func fetchStations() async throws -> [StationInfo] {
        if let cachedStations {
            return cachedStations
        }
        if let task = stationsTask {
            return try await task.value
        }
        let task = Task {
            let data = try await self.request(path: "/stations")
            return try self.decoder.decode([StationInfo].self, from: data)
        }
        stationsTask = task
        do {
            let stations = try await task.value
            cachedStations = stations
            stationsTask = nil
            return stations
        } catch {
            stationsTask = nil
            throw error
        }
    }
    
    /// Fetches the long-term forecast for a place.
    func fetchForecast(for placeCode: String) async throws -> ForecastResponse {
        let data = try await request(path: "/places/\(placeCode)/forecasts/long-term")
        return try decoder.decode(ForecastResponse.self, from: data)
    }
    
    /// Fetches the latest observations from a station.
    func fetchObservations(for stationCode: String) async throws -> ObservationResponse {
        let data = try await request(path: "/stations/\(stationCode)/observations/latest")
        return try decoder.decode(ObservationResponse.self, from: data)
    }
}
