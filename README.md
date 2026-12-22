# MeteoBaras

A macOS menu bar weather app that displays the current temperature in Celsius using data from [meteo.lt](https://api.meteo.lt/).

![MeteoBaras menu screenshot](screenshot.png)

## Features

- **Menu bar display** - Shows current temperature (°C) with a weather icon in the macOS status bar
- **Detailed weather menu** - Click the icon to see:
  - Current temperature and "feels like" temperature
  - Weather condition with icon
  - Latest station observations (humidity, wind, pressure, cloud cover)
  - 8-hour forecast grid with temperatures and conditions
  - A link to open the full forecast on meteo.lt
- **Auto location** - Automatically detects your location and finds the nearest weather place
- **City picker** - Search for and choose any city manually; the list shows the administrative division so duplicate names can be told apart
- **Launch at Login** - Start MeteoBaras automatically when you log in (enable from the menu)
- **Auto refresh** - Weather data refreshes automatically every 15 minutes, or on demand via the Refresh item

## Download

Install with [Homebrew](https://brew.sh/):

```bash
brew install --cask fosron/tap/meteobaras
```

Or grab the latest build from the [Releases page](https://github.com/fosron/MeteoBaras/releases) — download the `.zip`, unzip it, and move `MeteoBaras.app` to your Applications folder. The release build is for Apple silicon Macs (arm64) only and will not open on Intel Macs.

This build is signed with an ad-hoc (self) signature rather than a paid Apple Developer ID, so Gatekeeper blocks it on first launch with a "could not verify" warning. The most reliable fix is to clear the quarantine flag from Terminal:

```bash
xattr -cr /Applications/MeteoBaras.app
```

Alternatively, go to **System Settings → Privacy & Security**, scroll down, and click **Open Anyway** next to MeteoBaras (try opening the app once first so the entry appears there).

You only need to do this once — after that it launches normally like any other app.

## Requirements

- macOS 13.0 (Ventura) or later
- Swift 6.0+
- Location access (requested on first launch)

## Building & Running from Source

Build and run with Xcode (`open MeteoBaras.xcodeproj` and press Run) to get the app bundle with its `Info.plist`, which is needed for location access and Launch at Login.

```bash
swift build
```

`swift run MeteoBaras` starts a bare executable without the app's `Info.plist`, so location and Launch at Login may not work that way.

## Data Source

Weather data is provided by the [Lithuanian Hydrometeorological Service](https://meteo.lt/) (LHMT) through their public API at [api.meteo.lt](https://api.meteo.lt/).

## License

MIT
