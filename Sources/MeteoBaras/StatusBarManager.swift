import AppKit
import ServiceManagement

/// Manages the status bar item and its menu.
@MainActor
class StatusBarManager: NSObject, NSMenuDelegate, NSMenuItemValidation, NSSearchFieldDelegate, NSTableViewDataSource, NSTableViewDelegate {

    private let statusItem: NSStatusItem
    private let menu = NSMenu()
    private let weatherService = WeatherService.shared
    private var currentPlaceCode: String?
    private var currentPlaceName: String = ""
    private var currentPlaceCoordinates: Coordinates?
    private var manualOverride = false
    private var locationStatus: LocationStatus?
    private var latestForecasts: [ForecastTimestamp]?
    private var latestObservation: Observation?
    private var latestDataPlaceCode: String?
    private var weatherError: String?
    private var weatherTask: Task<Void, Never>?
    private var retryTask: Task<Void, Never>?
    private var autoRefreshTask: Task<Void, Never>?
    private var placesTask: Task<Void, Never>?
    private var cachedPlaces: [Place] = []
    private var placesLoaded = false
    private var placesLoading = false
    private var placesLoadFailed = false
    private var isMenuOpen = false
    private var pendingMenuRebuild: (() -> Void)?
    private var cityPickerPanel: NSPanel?
    private var citySearchField: NSSearchField?
    private var cityTableView: NSTableView?
    private var cityStatusLabel: NSTextField?
    private var cityChooseButton: NSButton?
    private var filteredPlaces: [Place] = []
    private static let autoRefreshInterval: Duration = .seconds(15 * 60)
    private static let retryInterval: Duration = .seconds(60)
    private static let manualPlaceDefaultsKey = "manualPlace"
    // SMAppService's status check goes over XPC and can be slow, especially
    // for ad-hoc-signed builds, so it's read once in the background instead
    // of synchronously on every menu rebuild.
    private var launchAtLoginEnabled = false

    /// Asks the app/location updater to resolve the current location.
    var onRequestLocation: (() -> Void)?
    /// Asks the app/location updater to stop location updates.
    var onStopLocationUpdates: (() -> Void)?

    var isUsingManualCity: Bool { manualOverride }

    override init() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()

        // buildMenu() repopulates this same menu's items rather than
        // swapping in a new NSMenu, since replacing it while open causes a
        // visible layout jump.
        menu.delegate = self
        statusItem.menu = menu

        if let persistedPlace = Self.loadPersistedManualPlace() {
            manualOverride = true
            applyPlace(persistedPlace)
        } else {
            locationStatus = .locating
            updateStatusBarForLocationStatus(.locating)
            buildMenu()
        }

        startAutoRefresh()
        refreshLaunchAtLoginStatus()
        loadPlaces()
    }

    private func refreshLaunchAtLoginStatus() {
        Task {
            launchAtLoginEnabled = await Self.readLaunchAtLoginStatus()
        }
    }

    private nonisolated static func readLaunchAtLoginStatus() async -> Bool {
        SMAppService.mainApp.status == .enabled
    }

    private func startAutoRefresh() {
        autoRefreshTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.autoRefreshInterval)
                guard !Task.isCancelled, let self else { return }
                self.refreshWeather()
            }
        }
    }
    
    // MARK: - Public

    /// Called when the app/location updater resolves a place from the current location.
    func handleLocatedPlace(_ place: Place) {
        guard !manualOverride else { return }
        guard currentPlaceCode != place.code else { return }
        applyPlace(place)
    }

    /// Called when the app/location updater reports a location status change.
    func handleLocationStatus(_ status: LocationStatus) {
        locationStatus = status

        // A manually chosen city should keep working regardless of location
        // permission or location-service changes.
        if manualOverride { return }

        if currentPlaceCode == nil {
            updateStatusBarForLocationStatus(status)
        }
        scheduleMenuRebuild(verifyingPlaceCode: currentPlaceCode)
    }

    /// Requests a fresh location and refreshes weather for the current place, if any.
    @objc func refreshWeather() {
        if !manualOverride {
            onRequestLocation?()
        }
        guard let placeCode = currentPlaceCode else {
            weatherTask?.cancel()
            retryTask?.cancel()
            retryTask = nil
            return
        }
        startWeatherFetch(for: placeCode)
    }
    
    // MARK: - Status Bar

    private static let placeholderTitle = "--°C"
    private static let placeholderIcon = "cloud"

    private func updateStatusBar(icon: String, text: String, tooltip: String, isPlaceholder: Bool = false) {
        guard let button = statusItem.button else { return }

        let nsImage = NSImage(systemSymbolName: icon, accessibilityDescription: "Weather")
        nsImage?.isTemplate = true
        button.image = nsImage
        button.toolTip = tooltip

        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 13, weight: .medium),
            .foregroundColor: isPlaceholder ? NSColor.secondaryLabelColor : NSColor.labelColor,
            .baselineOffset: -1.5
        ]
        button.attributedTitle = NSAttributedString(string: text, attributes: attributes)
    }

    private func showPlaceholder(icon: String = placeholderIcon, tooltip: String) {
        updateStatusBar(icon: icon, text: Self.placeholderTitle, tooltip: tooltip, isPlaceholder: true)
    }

    private func updateStatusBarForLocationStatus(_ status: LocationStatus?) {
        switch status {
        case .denied:
            showPlaceholder(
                icon: "location.slash",
                tooltip: "Location access denied — choose a city from the menu"
            )
        case .restricted:
            showPlaceholder(
                icon: "location.slash",
                tooltip: "Location access restricted — choose a city from the menu"
            )
        case .servicesDisabled:
            showPlaceholder(
                icon: "location.slash",
                tooltip: "Location Services disabled — choose a city from the menu"
            )
        case .failed(let message):
            showPlaceholder(
                icon: "location.slash",
                tooltip: "Location unavailable: \(message) — choose a city from the menu"
            )
        case .locating, .available, .none:
            showPlaceholder(tooltip: "Finding your location…")
        }
    }
    
    // MARK: - Menu

    private func applyPlace(_ place: Place) {
        weatherTask?.cancel()
        retryTask?.cancel()
        retryTask = nil
        currentPlaceCode = place.code
        currentPlaceName = place.name
        currentPlaceCoordinates = place.coordinates
        latestForecasts = nil
        latestObservation = nil
        latestDataPlaceCode = nil
        weatherError = nil

        showPlaceholder(tooltip: "Loading weather…")

        scheduleMenuRebuild(verifyingPlaceCode: place.code)
        startWeatherFetch(for: place.code)
    }

    private func selectManualPlace(_ place: Place) {
        manualOverride = true
        Self.persistManualPlace(place)
        onStopLocationUpdates?()
        applyPlace(place)
    }

    private func scheduleMenuRebuild(verifyingPlaceCode expectedPlaceCode: String?) {
        let rebuild: () -> Void = { [weak self] in
            guard let self else { return }
            guard self.currentPlaceCode == expectedPlaceCode else { return }
            self.buildMenu()
        }

        // Mutating the menu's items while it's open causes a visible
        // layout glitch, so defer until it closes.
        if isMenuOpen {
            pendingMenuRebuild = rebuild
        } else {
            rebuild()
        }
    }

    private var headerTitle: String {
        guard currentPlaceCode != nil, !currentPlaceName.isEmpty else { return "—" }
        return currentPlaceName
    }

    private var locationFailureMessage: String? {
        guard !manualOverride else { return nil }
        switch locationStatus {
        case .denied:
            return "Location access denied — choose a city"
        case .restricted:
            return "Location access restricted — choose a city"
        case .servicesDisabled:
            return "Location Services disabled — choose a city"
        case .failed:
            return "Location unavailable — choose a city"
        default:
            return nil
        }
    }

    private var hasWeatherDataForCurrentPlace: Bool {
        currentPlaceCode != nil &&
            latestDataPlaceCode == currentPlaceCode &&
            latestForecasts != nil
    }

    private var headerSubtitle: String {
        var parts: [String] = []
        if let locationFailureMessage {
            parts.append(locationFailureMessage)
        }
        if let weatherError, currentPlaceCode != nil {
            if hasWeatherDataForCurrentPlace {
                parts.append("Outdated — could not update")
            } else {
                parts.append("Could not update — \(weatherError)")
            }
        }
        return parts.isEmpty ? "Weather from meteo.lt" : parts.joined(separator: " · ")
    }

    private func buildMenu() {
        menu.removeAllItems()

        // Header
        let headerItem = NSMenuItem()
        headerItem.view = placeHeaderView(title: headerTitle, subtitle: headerSubtitle)
        menu.addItem(headerItem)
        
        menu.addItem(.separator())

        if currentPlaceCode != nil {
            let forecasts = latestDataPlaceCode == currentPlaceCode
                ? latestForecasts.map { WeatherFormatting.filterForecasts($0) }
                : nil
            let observation = latestDataPlaceCode == currentPlaceCode ? latestObservation : nil

            // Current conditions
            if let forecasts = forecasts, let current = forecasts.first {
                addCurrentConditions(to: menu, forecast: current, observation: observation)
                menu.addItem(.separator())
            }

            // Hourly forecast
            if let forecasts = forecasts, !forecasts.isEmpty {
                addHourlyForecast(to: menu, forecasts: forecasts)
                menu.addItem(.separator())
            }
        }
        
        // Open in meteo.lt
        let openInBrowserItem = NSMenuItem(title: "Open in meteo.lt", action: #selector(openInBrowser), keyEquivalent: "")
        openInBrowserItem.target = self
        openInBrowserItem.image = menuItemIcon("safari")
        openInBrowserItem.isEnabled = currentPlaceCode != nil
        menu.addItem(openInBrowserItem)

        // Refresh
        let refreshItem = NSMenuItem(title: "Refresh", action: #selector(refreshWeather), keyEquivalent: "r")
        refreshItem.target = self
        refreshItem.image = menuItemIcon("arrow.clockwise")
        menu.addItem(refreshItem)

        menu.addItem(.separator())

        // Location actions
        let useCurrentLocationItem = NSMenuItem(title: "Use Current Location", action: #selector(useCurrentLocation), keyEquivalent: "")
        useCurrentLocationItem.target = self
        useCurrentLocationItem.image = menuItemIcon("location")
        useCurrentLocationItem.state = manualOverride ? .off : .on
        menu.addItem(useCurrentLocationItem)

        let chooseCityItem = NSMenuItem(title: "Choose City…", action: #selector(openCityPicker), keyEquivalent: "")
        chooseCityItem.target = self
        chooseCityItem.image = menuItemIcon("magnifyingglass")
        menu.addItem(chooseCityItem)

        menu.addItem(.separator())

        // Launch at Login
        let launchAtLoginItem = NSMenuItem(title: "Launch at Login", action: #selector(toggleLaunchAtLogin(_:)), keyEquivalent: "")
        launchAtLoginItem.target = self
        launchAtLoginItem.state = launchAtLoginEnabled ? .on : .off
        launchAtLoginItem.image = menuItemIcon("power")
        menu.addItem(launchAtLoginItem)

        menu.addItem(.separator())

        // Quit
        let quitItem = NSMenuItem(title: "Quit", action: #selector(NSApplication.terminate), keyEquivalent: "q")
        menu.addItem(quitItem)
    }

    // MARK: - City Picker

    @objc private func openCityPicker() {
        if !placesLoaded && !placesLoading {
            loadPlaces()
        }

        if let panel = cityPickerPanel {
            applyCityFilter(selectFirst: true)
            NSApp.activate(ignoringOtherApps: true)
            panel.makeKeyAndOrderFront(nil)
            if let searchField = citySearchField {
                panel.makeFirstResponder(searchField)
            }
            return
        }

        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 420),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        panel.title = "Choose City"
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = true
        panel.level = .floating
        panel.minSize = NSSize(width: 260, height: 300)
        panel.center()

        let searchField = NSSearchField()
        searchField.placeholderString = "Search cities"
        searchField.sendsSearchStringImmediately = true
        searchField.delegate = self
        searchField.translatesAutoresizingMaskIntoConstraints = false

        let statusLabel = NSTextField(labelWithString: "")
        statusLabel.font = NSFont.systemFont(ofSize: 12)
        statusLabel.textColor = NSColor.secondaryLabelColor
        statusLabel.alignment = .center
        statusLabel.isEditable = false
        statusLabel.isBordered = false
        statusLabel.drawsBackground = false
        statusLabel.isHidden = true
        statusLabel.translatesAutoresizingMaskIntoConstraints = false

        let table = NSTableView()
        table.headerView = nil
        table.rowHeight = 24
        table.usesAutomaticRowHeights = false
        table.allowsEmptySelection = true
        table.allowsMultipleSelection = false
        table.usesAlternatingRowBackgroundColors = false
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.doubleAction = #selector(cityTableDoubleClicked)
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("city"))
        column.width = 280
        column.resizingMask = [.autoresizingMask, .userResizingMask]
        table.addTableColumn(column)

        let scrollView = NSScrollView()
        scrollView.documentView = table
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .bezelBorder
        scrollView.translatesAutoresizingMaskIntoConstraints = false

        let cancelButton = NSButton(title: "Cancel", target: self, action: #selector(closeCityPicker))
        cancelButton.bezelStyle = .rounded
        cancelButton.keyEquivalent = "\u{1b}"

        let chooseButton = NSButton(title: "Choose", target: self, action: #selector(chooseSelectedCity))
        chooseButton.bezelStyle = .rounded
        chooseButton.keyEquivalent = "\r"
        chooseButton.isEnabled = false

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let buttonRow = NSStackView(views: [spacer, cancelButton, chooseButton])
        buttonRow.orientation = .horizontal
        buttonRow.alignment = .centerY
        buttonRow.spacing = 8
        buttonRow.translatesAutoresizingMaskIntoConstraints = false

        let contentStack = NSStackView(views: [searchField, statusLabel, scrollView, buttonRow])
        contentStack.orientation = .vertical
        contentStack.alignment = .leading
        contentStack.spacing = 10
        contentStack.translatesAutoresizingMaskIntoConstraints = false
        contentStack.setCustomSpacing(4, after: searchField)

        guard let contentView = panel.contentView else { return }
        contentView.addSubview(contentStack)
        NSLayoutConstraint.activate([
            contentStack.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 14),
            contentStack.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -14),
            contentStack.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 14),
            contentStack.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -14),
            searchField.leadingAnchor.constraint(equalTo: contentStack.leadingAnchor),
            searchField.trailingAnchor.constraint(equalTo: contentStack.trailingAnchor),
            statusLabel.leadingAnchor.constraint(equalTo: contentStack.leadingAnchor),
            statusLabel.trailingAnchor.constraint(equalTo: contentStack.trailingAnchor),
            scrollView.leadingAnchor.constraint(equalTo: contentStack.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: contentStack.trailingAnchor),
            buttonRow.leadingAnchor.constraint(equalTo: contentStack.leadingAnchor),
            buttonRow.trailingAnchor.constraint(equalTo: contentStack.trailingAnchor)
        ])
        scrollView.setContentHuggingPriority(.defaultLow, for: .vertical)
        scrollView.setContentCompressionResistancePriority(.defaultLow, for: .vertical)

        cityPickerPanel = panel
        citySearchField = searchField
        cityTableView = table
        cityStatusLabel = statusLabel
        cityChooseButton = chooseButton

        applyCityFilter(selectFirst: false)

        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(searchField)
    }

    private func applyCityFilter(selectFirst: Bool) {
        let query = (citySearchField?.stringValue ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let sortedPlaces = cachedPlaces.sorted {
            $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
        if query.isEmpty {
            filteredPlaces = sortedPlaces
        } else {
            filteredPlaces = sortedPlaces.filter {
                $0.name.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil
            }
        }

        guard let table = cityTableView else { return }
        table.reloadData()

        if !placesLoaded {
            setCityPickerStatus(placesLoadFailed ? "Unable to load cities" : "Loading cities…")
        } else if filteredPlaces.isEmpty {
            setCityPickerStatus("No cities found")
        } else {
            setCityPickerStatus(nil)
        }

        var selectedRow: Int?
        if let currentPlaceCode,
           let currentIndex = filteredPlaces.firstIndex(where: { $0.code == currentPlaceCode }) {
            selectedRow = currentIndex
        } else if selectFirst, !filteredPlaces.isEmpty {
            selectedRow = 0
        }

        if let selectedRow {
            table.selectRowIndexes(IndexSet(integer: selectedRow), byExtendingSelection: false)
            table.scrollRowToVisible(selectedRow)
        } else {
            table.deselectAll(nil)
        }
        cityChooseButton?.isEnabled = !filteredPlaces.isEmpty
    }

    private func setCityPickerStatus(_ message: String?) {
        guard let label = cityStatusLabel else { return }
        if let message {
            label.stringValue = message
            label.isHidden = false
        } else {
            label.isHidden = true
        }
    }

    @objc private func closeCityPicker() {
        cityPickerPanel?.orderOut(nil)
    }

    @objc private func chooseSelectedCity() {
        guard let table = cityTableView else { return }
        var row = table.selectedRow
        if row < 0, !filteredPlaces.isEmpty {
            row = 0
        }
        guard row >= 0, row < filteredPlaces.count else { return }
        let place = filteredPlaces[row]
        selectManualPlace(place)
        closeCityPicker()
    }

    @objc private func cityTableDoubleClicked() {
        chooseSelectedCity()
    }

    // MARK: - City Picker Delegates

    func controlTextDidChange(_ notification: Notification) {
        guard let searchField = notification.object as? NSSearchField,
              searchField === citySearchField else { return }
        applyCityFilter(selectFirst: true)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        guard control === citySearchField else { return false }
        switch commandSelector {
        case #selector(NSResponder.moveDown(_:)), #selector(NSResponder.moveUp(_:)):
            guard let table = cityTableView, !filteredPlaces.isEmpty else { return true }
            let delta = commandSelector == #selector(NSResponder.moveDown(_:)) ? 1 : -1
            let current = table.selectedRow
            let next: Int
            if current < 0 {
                next = delta > 0 ? 0 : filteredPlaces.count - 1
            } else {
                next = max(0, min(filteredPlaces.count - 1, current + delta))
            }
            table.selectRowIndexes(IndexSet(integer: next), byExtendingSelection: false)
            table.scrollRowToVisible(next)
            return true
        case #selector(NSResponder.insertNewline(_:)):
            chooseSelectedCity()
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            closeCityPicker()
            return true
        default:
            return false
        }
    }

    func numberOfRows(in tableView: NSTableView) -> Int {
        filteredPlaces.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard row >= 0, row < filteredPlaces.count else { return nil }
        let identifier = NSUserInterfaceItemIdentifier("CityCell")
        let cell: NSTableCellView
        if let reused = tableView.makeView(withIdentifier: identifier, owner: self) as? NSTableCellView {
            cell = reused
        } else {
            let newCell = NSTableCellView()
            newCell.identifier = identifier
            let textField = NSTextField(labelWithString: "")
            textField.translatesAutoresizingMaskIntoConstraints = false
            textField.lineBreakMode = .byTruncatingTail
            newCell.addSubview(textField)
            newCell.textField = textField
            NSLayoutConstraint.activate([
                textField.leadingAnchor.constraint(equalTo: newCell.leadingAnchor, constant: 6),
                textField.trailingAnchor.constraint(equalTo: newCell.trailingAnchor, constant: -6),
                textField.centerYAnchor.constraint(equalTo: newCell.centerYAnchor)
            ])
            cell = newCell
        }
        let place = filteredPlaces[row]
        if let division = place.administrativeDivision, !division.isEmpty {
            cell.textField?.stringValue = "\(place.name) — \(division)"
        } else {
            cell.textField?.stringValue = place.name
        }
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard let table = notification.object as? NSTableView,
              table === cityTableView else { return }
        cityChooseButton?.isEnabled = table.selectedRow >= 0 && table.selectedRow < filteredPlaces.count
    }

    // MARK: - Menu Components

    private func menuItemIcon(_ symbol: String) -> NSImage? {
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        image?.isTemplate = true
        return image
    }

    private func placeHeaderView(title: String, subtitle: String) -> NSView {
        let stackView = NSStackView()
        stackView.orientation = .vertical
        stackView.edgeInsets = NSEdgeInsets(top: 8, left: 12, bottom: 8, right: 12)
        stackView.spacing = 2
        
        let label = NSTextField(labelWithString: title)
        label.font = NSFont.systemFont(ofSize: 14, weight: .semibold)
        label.isEditable = false
        label.isBordered = false
        label.drawsBackground = false
        label.alignment = .left
        
        let subLabel = NSTextField(labelWithString: subtitle)
        subLabel.font = NSFont.systemFont(ofSize: 11)
        subLabel.textColor = NSColor.secondaryLabelColor
        subLabel.isEditable = false
        subLabel.isBordered = false
        subLabel.drawsBackground = false
        subLabel.alignment = .center
        subLabel.lineBreakMode = .byWordWrapping
        subLabel.maximumNumberOfLines = 0
        subLabel.usesSingleLineMode = false
        subLabel.preferredMaxLayoutWidth = 196
        
        stackView.addArrangedSubview(label)
        stackView.addArrangedSubview(subLabel)
        
        return wrapForMenuItem(stackView, width: 220)
    }

    /// Builds an "[icon] text" row: a plain horizontal stack, centered.
    private func iconTextRow(symbol: String, iconColor: NSColor, text: String, font: NSFont, textColor: NSColor, iconSize: CGFloat, spacing: CGFloat = 6) -> NSView {
        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = spacing

        let iconImage = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        iconImage?.isTemplate = true
        let iconView = NSImageView(image: iconImage ?? NSImage())
        iconView.imageScaling = .scaleProportionallyUpOrDown
        iconView.contentTintColor = iconColor
        iconView.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            iconView.widthAnchor.constraint(equalToConstant: iconSize),
            iconView.heightAnchor.constraint(equalToConstant: iconSize)
        ])

        let label = NSTextField(labelWithString: text)
        label.font = font
        label.textColor = textColor
        label.isEditable = false
        label.isBordered = false
        label.drawsBackground = false

        stack.addArrangedSubview(iconView)
        stack.addArrangedSubview(label)

        return stack
    }

    /// Wraps a view for use as an NSMenuItem's custom view, sized to its
    /// content's intrinsic height.
    private func wrapForMenuItem(_ view: NSView, width: CGFloat) -> NSView {
        let container = NSView()
        container.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(view)
        view.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            view.topAnchor.constraint(equalTo: container.topAnchor),
            view.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            view.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            container.widthAnchor.constraint(equalToConstant: width)
        ])
        // Settle layout before NSMenu displays the view, or its stack views
        // visibly jump into place on the first frame.
        container.layoutSubtreeIfNeeded()
        return container
    }

    private func addCurrentConditions(to menu: NSMenu, forecast: ForecastTimestamp, observation: Observation?) {
        let item = NSMenuItem()
        let conditionCode = observation?.conditionCode ?? forecast.conditionCode

        let outerStack = NSStackView()
        outerStack.orientation = .vertical
        outerStack.edgeInsets = NSEdgeInsets(top: 8, left: 12, bottom: 8, right: 12)
        outerStack.spacing = 6
        outerStack.alignment = .centerX

        // Row 1: icon + temperature
        let mainFont = NSFont.systemFont(ofSize: 22, weight: .bold)
        let mainRow = iconTextRow(
            symbol: WeatherConditionIcon.sfSymbol(for: conditionCode),
            iconColor: NSColor.labelColor,
            text: forecast.airTemperature.map { TemperatureFormat.celsius($0) } ?? "—",
            font: mainFont,
            textColor: NSColor.labelColor,
            iconSize: 22,
            spacing: 8
        )

        // Row 2: condition + feels-like
        let subRow = NSStackView()
        subRow.orientation = .horizontal
        subRow.spacing = 6
        subRow.alignment = .firstBaseline

        let conditionLabel = NSTextField(labelWithString: WeatherConditionIcon.label(for: conditionCode))
        conditionLabel.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        conditionLabel.textColor = NSColor.labelColor
        conditionLabel.isEditable = false
        conditionLabel.isBordered = false
        conditionLabel.drawsBackground = false

        let feelsLikeValue = observation?.feelsLikeTemperature ?? forecast.feelsLikeTemperature ?? forecast.airTemperature
        let feelsLikeText = feelsLikeValue.map { "Feels like \(TemperatureFormat.celsius($0))" } ?? "Feels like —"
        let feelsLike = NSTextField(labelWithString: feelsLikeText)
        feelsLike.font = NSFont.systemFont(ofSize: 11)
        feelsLike.textColor = NSColor.secondaryLabelColor
        feelsLike.isEditable = false
        feelsLike.isBordered = false
        feelsLike.drawsBackground = false

        subRow.addArrangedSubview(conditionLabel)
        subRow.addArrangedSubview(feelsLike)

        outerStack.addArrangedSubview(mainRow)
        outerStack.addArrangedSubview(subRow)

        // Row 3: rest of the conditions, two chips per row
        let humidity = observation?.relativeHumidity ?? forecast.relativeHumidity
        let windSpeed = observation?.windSpeed ?? forecast.windSpeed
        let pressure = observation?.seaLevelPressure ?? forecast.seaLevelPressure
        let cloudCover = observation?.cloudCover ?? forecast.cloudCover

        var statChips: [NSView] = []
        if let humidity {
            statChips.append(statChip(symbol: "humidity.fill", text: "\(humidity)%"))
        }
        if let windSpeed {
            statChips.append(statChip(symbol: "wind", text: String(format: "%.0f m/s", windSpeed)))
        }
        if let pressure {
            statChips.append(statChip(symbol: "gauge.medium", text: String(format: "%.0f hPa", pressure)))
        }
        if let cloudCover {
            statChips.append(statChip(symbol: "cloud.fill", text: "\(cloudCover)%"))
        }

        if !statChips.isEmpty {
            let statsGrid = NSStackView()
            statsGrid.orientation = .vertical
            statsGrid.spacing = 6

            for rowStart in stride(from: 0, to: statChips.count, by: 2) {
                let rowStack = NSStackView()
                rowStack.orientation = .horizontal
                rowStack.spacing = 20
                rowStack.distribution = .equalCentering

                rowStack.addArrangedSubview(statChips[rowStart])
                if rowStart + 1 < statChips.count {
                    rowStack.addArrangedSubview(statChips[rowStart + 1])
                } else {
                    rowStack.addArrangedSubview(NSView())
                }

                statsGrid.addArrangedSubview(rowStack)
            }

            outerStack.addArrangedSubview(statsGrid)
        }

        item.view = wrapForMenuItem(outerStack, width: 250)
        menu.addItem(item)
    }

    private func statChip(symbol: String, text: String) -> NSView {
        iconTextRow(
            symbol: symbol,
            iconColor: NSColor.secondaryLabelColor,
            text: text,
            font: NSFont.systemFont(ofSize: 11, weight: .medium),
            textColor: NSColor.labelColor,
            iconSize: 13,
            spacing: 4
        )
    }


    private func addHourlyForecast(to menu: NSMenu, forecasts: [ForecastTimestamp]) {
        let items = Array(forecasts.prefix(8))
        guard !items.isEmpty else { return }

        let gridStack = NSStackView()
        gridStack.orientation = .vertical
        gridStack.edgeInsets = NSEdgeInsets(top: 4, left: 12, bottom: 6, right: 12)
        gridStack.spacing = 8

        for rowStart in stride(from: 0, to: items.count, by: 2) {
            let rowStack = NSStackView()
            rowStack.orientation = .horizontal
            rowStack.spacing = 16
            rowStack.distribution = .equalCentering

            rowStack.addArrangedSubview(hourCardView(forecast: items[rowStart]))
            if rowStart + 1 < items.count {
                rowStack.addArrangedSubview(hourCardView(forecast: items[rowStart + 1]))
            } else {
                rowStack.addArrangedSubview(NSView())
            }

            gridStack.addArrangedSubview(rowStack)
        }

        let item = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        item.view = wrapForMenuItem(gridStack, width: 240)
        menu.addItem(item)
    }

    private func hourCardView(forecast: ForecastTimestamp) -> NSView {
        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 6

        let timeLabel = NSTextField(labelWithString: WeatherFormatting.formatTime(forecast.forecastTimeUtc))
        timeLabel.font = NSFont.systemFont(ofSize: 11)
        timeLabel.textColor = NSColor.secondaryLabelColor
        timeLabel.isEditable = false
        timeLabel.isBordered = false
        timeLabel.drawsBackground = false

        let tempRow = iconTextRow(
            symbol: WeatherConditionIcon.sfSymbol(for: forecast.conditionCode),
            iconColor: NSColor.labelColor,
            text: forecast.airTemperature.map { TemperatureFormat.degrees($0) } ?? "—",
            font: NSFont.systemFont(ofSize: 12, weight: .medium),
            textColor: NSColor.labelColor,
            iconSize: 16,
            spacing: 4
        )

        stack.addArrangedSubview(timeLabel)
        stack.addArrangedSubview(tempRow)

        return stack
    }
    
    // MARK: - Data Fetching

    private func startWeatherFetch(for placeCode: String) {
        weatherTask?.cancel()
        retryTask?.cancel()
        retryTask = nil
        guard currentPlaceCode == placeCode else { return }
        weatherTask = Task { [weak self] in
            guard let self else { return }
            await self.updateWeather(for: placeCode)
        }
    }

    private func scheduleWeatherRetry(for placeCode: String) {
        retryTask?.cancel()
        retryTask = Task { [weak self] in
            try? await Task.sleep(for: Self.retryInterval)
            guard !Task.isCancelled, let self else { return }
            guard self.currentPlaceCode == placeCode else { return }
            self.retryTask = nil
            self.startWeatherFetch(for: placeCode)
        }
    }

    private func updateStatusBarWeather(forecasts: [ForecastTimestamp], observation: Observation?, outdated: Bool = false) {
        if let first = forecasts.first, let temperature = first.airTemperature {
            let tempText = TemperatureFormat.celsius(temperature)
            let conditionCode = observation?.conditionCode ?? first.conditionCode
            var tooltip = currentPlaceName.isEmpty ? tempText : "\(currentPlaceName): \(tempText)"
            if outdated {
                tooltip += " (outdated)"
            }
            updateStatusBar(
                icon: WeatherConditionIcon.sfSymbol(for: conditionCode),
                text: tempText,
                tooltip: tooltip
            )
        } else {
            var tooltip = currentPlaceName.isEmpty
                ? "Weather unavailable"
                : "\(currentPlaceName): weather unavailable"
            if outdated {
                tooltip += " (outdated)"
            }
            showPlaceholder(tooltip: tooltip)
        }
    }

    private func freshObservation(_ observation: Observation?) -> Observation? {
        guard let observation,
              let observationDate = WeatherFormatting.parseUTC(observation.observationTimeUtc),
              Date().timeIntervalSince(observationDate) <= 2 * 60 * 60 else { return nil }
        return observation
    }

    private func updateWeather(for placeCode: String) async {
        guard !Task.isCancelled, currentPlaceCode == placeCode else { return }

        do {
            let forecast = try await weatherService.fetchForecast(for: placeCode)
            guard !Task.isCancelled, currentPlaceCode == placeCode else { return }
            let forecasts = WeatherFormatting.filterForecasts(forecast.forecastTimestamps)

            if latestDataPlaceCode != placeCode {
                updateStatusBarWeather(forecasts: forecasts, observation: nil)
            }

            var observation: Observation?
            if let coordinates = currentPlaceCoordinates {
                observation = await fetchObservation(coordinates: coordinates)
            }
            guard !Task.isCancelled, currentPlaceCode == placeCode else { return }

            weatherError = nil
            latestForecasts = forecasts
            latestObservation = observation
            latestDataPlaceCode = placeCode
            updateStatusBarWeather(forecasts: forecasts, observation: observation)

            scheduleMenuRebuild(verifyingPlaceCode: placeCode)
        } catch {
            guard !Task.isCancelled, currentPlaceCode == placeCode else { return }
            weatherError = error.localizedDescription
            if latestDataPlaceCode == placeCode, let retainedForecasts = latestForecasts {
                let forecasts = WeatherFormatting.filterForecasts(retainedForecasts)
                let observation = freshObservation(latestObservation)
                latestObservation = observation
                updateStatusBarWeather(forecasts: forecasts, observation: observation, outdated: true)
            } else {
                let base = "Weather unavailable — \(error.localizedDescription)"
                let tooltip = currentPlaceName.isEmpty ? base : "\(currentPlaceName): \(base)"
                showPlaceholder(
                    icon: "exclamationmark.triangle.fill",
                    tooltip: tooltip
                )
            }
            scheduleMenuRebuild(verifyingPlaceCode: placeCode)
            scheduleWeatherRetry(for: placeCode)
        }
    }
    
    private func fetchObservation(coordinates: Coordinates) async -> Observation? {
        guard let stations = try? await weatherService.fetchStations(),
              let station = stations.nearest(to: coordinates) else { return nil }
        guard let response = try? await weatherService.fetchObservations(for: station.code),
              let latest = response.observations.last else { return nil }
        return freshObservation(latest)
    }

    @objc private func openInBrowser() {
        guard let placeCode = currentPlaceCode,
              let url = URL(string: "https://www.meteo.lt/prognozes/lietuvos-miestai/?area=\(placeCode)") else { return }
        NSWorkspace.shared.open(url)
    }

    @objc private func useCurrentLocation() {
        manualOverride = false
        Self.clearPersistedManualPlace()
        locationStatus = .locating

        if currentPlaceCode == nil {
            updateStatusBarForLocationStatus(.locating)
        }
        // If a place is already displayed, keep its weather visible until
        // the newly requested location resolves.
        scheduleMenuRebuild(verifyingPlaceCode: currentPlaceCode)
        onRequestLocation?()
    }

    // MARK: - Places

    private func loadPlaces() {
        guard !placesLoading else { return }
        placesLoading = true
        placesLoadFailed = false
        placesTask?.cancel()
        placesTask = Task { [weak self] in
            do {
                let places = try await WeatherService.shared.fetchPlaces()
                guard !Task.isCancelled, let self else { return }
                self.cachedPlaces = places
                self.placesLoaded = true
                self.placesLoading = false
                self.placesLoadFailed = false
                self.scheduleMenuRebuild(verifyingPlaceCode: self.currentPlaceCode)
                if self.cityPickerPanel != nil {
                    self.applyCityFilter(selectFirst: false)
                }
            } catch {
                guard !Task.isCancelled, let self else { return }
                self.placesLoading = false
                self.placesLoadFailed = true
                self.scheduleMenuRebuild(verifyingPlaceCode: self.currentPlaceCode)
                if self.cityPickerPanel != nil {
                    self.applyCityFilter(selectFirst: false)
                }
            }
        }
    }

    private static func loadPersistedManualPlace() -> Place? {
        guard let data = UserDefaults.standard.data(forKey: manualPlaceDefaultsKey) else { return nil }
        return try? JSONDecoder().decode(Place.self, from: data)
    }

    private static func persistManualPlace(_ place: Place) {
        guard let data = try? JSONEncoder().encode(place) else { return }
        UserDefaults.standard.set(data, forKey: manualPlaceDefaultsKey)
    }

    private static func clearPersistedManualPlace() {
        UserDefaults.standard.removeObject(forKey: manualPlaceDefaultsKey)
    }

    @objc private func toggleLaunchAtLogin(_ sender: NSMenuItem) {
        let wasEnabled = launchAtLoginEnabled
        Task {
            let result = await Self.applyLaunchAtLoginToggle(disable: wasEnabled)
            launchAtLoginEnabled = result.enabled
            sender.state = result.enabled ? .on : .off
            if result.requiresApproval {
                Self.openLoginItemsSettings()
            } else if let error = result.error {
                showLaunchAtLoginError(error)
            }
        }
    }

    private nonisolated static func applyLaunchAtLoginToggle(disable: Bool) async -> (enabled: Bool, requiresApproval: Bool, error: String?) {
        var errorMessage: String?
        do {
            if disable {
                try await SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            errorMessage = error.localizedDescription
        }
        let status = SMAppService.mainApp.status
        if errorMessage == nil, !disable, status != .enabled, status != .requiresApproval {
            errorMessage = "Launch at Login could not be enabled."
        }
        return (status == .enabled, status == .requiresApproval, errorMessage)
    }

    private static func openLoginItemsSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }

    private func showLaunchAtLoginError(_ message: String) {
        let alert = NSAlert()
        alert.messageText = "Could not update Launch at Login"
        alert.informativeText = message
        alert.alertStyle = .warning
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    // MARK: - NSMenuDelegate

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(openInBrowser) {
            return currentPlaceCode != nil
        }
        return true
    }
    
    func menuWillOpen(_ menu: NSMenu) {
        isMenuOpen = true
        if !placesLoaded && !placesLoading {
            loadPlaces()
        }
    }

    func menuDidClose(_ menu: NSMenu) {
        isMenuOpen = false
        if let pending = pendingMenuRebuild {
            pendingMenuRebuild = nil
            pending()
        }
    }
    
}
