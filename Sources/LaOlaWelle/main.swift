import AppKit
import Foundation
#if os(macOS)
import Darwin
#endif

// MARK: - Wave Configuration

/// Total number of Dock icons spawned per wave.
let waveInstanceCount: Int = 20

/// Time between spawning each successive Dock icon.
let waveSpawnInterval: TimeInterval = 0.1

/// Minimum cooldown between two wave triggers (timer reset).
/// Prevents back-to-back waves from firing immediately.
let waveCooldown: TimeInterval = 1.0

// MARK: - Attention Configuration

/// Delay after a child launches before its bounce animation begins.
let attentionDelay: TimeInterval = 1.0

/// Number of times each child bounces in the Dock.
let attentionRepeatCount: Int = 3

/// Duration of each individual bounce animation.
let attentionDuration: TimeInterval = 0.75

/// Pause between consecutive bounces (timer reset between attention requests).
let attentionRepeatInterval: TimeInterval = 1.0

// MARK: - Close Configuration

/// How long the child waits after all bounces before quitting.
let closeDelay: TimeInterval = 2.0

// MARK: - API Configuration

/// Base URL for the World Cup API.
let apiBaseURL = URL(string: "https://worldcup26.ir")!

/// How often the primary instance polls the API for new goals.
let apiPollInterval: TimeInterval = 15.0

// MARK: - Launch Context

struct LaunchContext {
	let instanceIndex: Int
	let parentPID: pid_t?
	let iconPath: String?
}

func parseLaunchContext() -> LaunchContext {
	let args = CommandLine.arguments
	var instanceIndex = 0
	var parentPID: pid_t?
	var iconPath: String?

	if let i = args.firstIndex(of: "--instance-index"), i + 1 < args.count,
		let parsed = Int(args[i + 1]), (0..<waveInstanceCount).contains(parsed) {
		instanceIndex = parsed
	}
	if let i = args.firstIndex(of: "--parent-pid"), i + 1 < args.count,
		let parsed = Int32(args[i + 1]) {
		parentPID = parsed
	}
	if let i = args.firstIndex(of: "--icon-path"), i + 1 < args.count {
		iconPath = args[i + 1]
	}
	return LaunchContext(instanceIndex: instanceIndex, parentPID: parentPID, iconPath: iconPath)
}

func executableURL() -> URL {
	let path = CommandLine.arguments[0]
	if path.hasPrefix("/") { return URL(fileURLWithPath: path) }
	return URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
		.appendingPathComponent(path)
}

// MARK: - Data Models

struct TeamOption {
	let id: String
	let name: String
	let fifaCode: String?
	let flagURL: URL?

	var displayName: String {
		if let fifaCode, !fifaCode.isEmpty { return "\(name) (\(fifaCode))" }
		return name
	}
}

// MARK: - App Delegate

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {

	private let instanceIndex: Int
	private let parentPID: pid_t?
	private let iconPath: String?

	private var isPrimary: Bool { instanceIndex == 0 && parentPID == nil }

	// Primary-only: status bar
	private var statusItem: NSStatusItem?
	private var trackingMenuItem: NSMenuItem?
	private var countriesMenu: NSMenu?

	// Primary-only: teams + polling
	private var availableTeams: [TeamOption] = []
	private var selectedTeam: TeamOption?
	private var colorIconPool: [URL] = []
	private var pollingTimer: Timer?
	private var lastGoalsByMatchID: [String: Int] = [:]
	private var isSnapshotPrimed = false

	// Primary-only: wave state
	private var waveTask: Task<Void, Never>?
	private var childProcesses: [Process] = []
	private var lastWaveTriggered: Date = .distantPast
	/// Shuffled icon list built at the start of each wave; each child gets a unique slot.
	private var waveIconQueue: [URL] = []

	// Child-only: parent watchdog
	private var watchdogTimer: Timer?

	init(instanceIndex: Int, parentPID: pid_t?, iconPath: String?) {
		self.instanceIndex = instanceIndex
		self.parentPID = parentPID
		self.iconPath = iconPath
	}

	func applicationDidFinishLaunching(_ notification: Notification) {
		applyIcon()
		if isPrimary {
			setupStatusBar()
			refreshTeams()
		} else {
			startAttentionSequence()
			startParentWatchdog()
		}
	}

	func applicationWillTerminate(_ notification: Notification) {
		pollingTimer?.invalidate()
		stopWave()
	}

	// MARK: - Wave  (unified trigger — used by both the test button and API goal detection)

	func triggerWave() {
		guard Date().timeIntervalSince(lastWaveTriggered) >= waveCooldown else { return }
		lastWaveTriggered = Date()
		stopWave()

		// Build a shuffled, duplicate-free icon queue for this wave.
		let pool = colorIconPool.isEmpty ? collectIconCandidates() : colorIconPool
		waveIconQueue = Self.buildIconQueue(from: pool, count: waveInstanceCount - 1)

		waveTask = Task { @MainActor [weak self] in
			guard let self else { return }
			for i in 1..<waveInstanceCount {
				if Task.isCancelled { break }
				self.spawnChild(index: i)
				try? await Task.sleep(nanoseconds: UInt64(waveSpawnInterval * 1_000_000_000))
			}
		}
	}

	private func stopWave() {
		waveTask?.cancel()
		waveTask = nil
		for child in childProcesses where child.isRunning {
			child.terminate()
		}
		childProcesses.removeAll()
	}

	private func spawnChild(index: Int) {
		let process = Process()
		process.executableURL = executableURL()
		var args = ["--instance-index", "\(index)", "--parent-pid", "\(getpid())"]
		// index is 1-based; queue is sized to waveInstanceCount-1 so modulo is safe.
		if !waveIconQueue.isEmpty {
			args += ["--icon-path", waveIconQueue[(index - 1) % waveIconQueue.count].path]
		}
		process.arguments = args
		try? process.run()
		childProcesses.append(process)
	}

	/// Returns a list of `count` icons with no adjacent duplicates.
	/// Shuffles the pool and cycles through it if `count` exceeds the pool size.
	nonisolated private static func buildIconQueue(from pool: [URL], count: Int) -> [URL] {
		guard !pool.isEmpty else { return [] }
		var shuffled = pool.shuffled()
		var queue: [URL] = []
		queue.reserveCapacity(count)
		var poolIndex = 0
		for _ in 0..<count {
			queue.append(shuffled[poolIndex % shuffled.count])
			poolIndex += 1
			// Re-shuffle when we've exhausted the pool to avoid repeating the same sequence.
			if poolIndex % shuffled.count == 0 {
				shuffled = pool.shuffled()
			}
		}
		return queue
	}

	// MARK: - Child: Attention Sequence

	private func startAttentionSequence() {
		Task { @MainActor [weak self] in
			guard let self else { return }
			// Wait before starting bounces
			try? await Task.sleep(nanoseconds: UInt64(attentionDelay * 1_000_000_000))
			// Bounce attentionRepeatCount times
			await self.performBounces()
			// Wait before quitting
			self.scheduleClose()
		}
	}

	private func performBounces() async {
		for i in 0..<attentionRepeatCount {
			let requestID = NSApp.requestUserAttention(.criticalRequest)
			try? await Task.sleep(nanoseconds: UInt64(attentionDuration * 1_000_000_000))
			NSApp.cancelUserAttentionRequest(requestID)
			// Pause between bounces, except after the last one
			if i < attentionRepeatCount - 1 {
				try? await Task.sleep(nanoseconds: UInt64(attentionRepeatInterval * 1_000_000_000))
			}
		}
	}

	/// Controls how long the child waits after its bounce sequence before quitting.
	private func scheduleClose() {
		Task { @MainActor in
			try? await Task.sleep(nanoseconds: UInt64(closeDelay * 1_000_000_000))
			NSApp.terminate(nil)
		}
	}

	// MARK: - Child: Parent Watchdog

	private func startParentWatchdog() {
		guard let expected = parentPID else { return }
		if getppid() != expected { NSApp.terminate(nil); return }
		watchdogTimer = Timer.scheduledTimer(
			timeInterval: 1.0,
			target: self,
			selector: #selector(checkParent),
			userInfo: nil,
			repeats: true
		)
	}

	@objc private func checkParent() {
		guard let expected = parentPID else { return }
		if getppid() != expected { NSApp.terminate(nil) }
	}

	// MARK: - Primary: Status Bar

	private func setupStatusBar() {
		let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
		if #available(macOS 11.0, *) {
			item.button?.image = NSImage(systemSymbolName: "waveform.path.ecg", accessibilityDescription: "LaOlaWelle")
			item.button?.image?.isTemplate = true
		} else {
			item.button?.title = "≋"
		}

		let menu = NSMenu()

		let trackingItem = NSMenuItem(title: "Tracking: None", action: nil, keyEquivalent: "")
		trackingItem.isEnabled = false
		menu.addItem(trackingItem)

		let countriesItem = NSMenuItem(title: "Select Country", action: nil, keyEquivalent: "")
		let submenu = NSMenu(title: "Select Country")
		submenu.addItem(statusMenuItem("Loading countries..."))
		countriesItem.submenu = submenu
		menu.addItem(countriesItem)

		let refreshItem = NSMenuItem(title: "Refresh Countries", action: #selector(onRefreshTapped), keyEquivalent: "r")
		refreshItem.target = self
		menu.addItem(refreshItem)

		let testItem = NSMenuItem(title: "Trigger Test Wave", action: #selector(onTestWaveTapped), keyEquivalent: "t")
		testItem.target = self
		menu.addItem(testItem)

		menu.addItem(.separator())

		let quitItem = NSMenuItem(title: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
		quitItem.target = NSApp
		menu.addItem(quitItem)

		item.menu = menu
		trackingMenuItem = trackingItem
		countriesMenu = submenu
		statusItem = item
	}

	@objc private func onRefreshTapped() { refreshTeams() }

	@objc private func onTestWaveTapped() {
		// Bypass cooldown for manual test triggers
		lastWaveTriggered = .distantPast
		triggerWave()
	}

	@objc private func onCountrySelected(_ sender: NSMenuItem) {
		guard let id = sender.representedObject as? String,
			let team = availableTeams.first(where: { $0.id == id }) else { return }
		selectedTeam = team
		isSnapshotPrimed = false
		lastGoalsByMatchID = [:]
		updateTrackingLabel()
		rebuildCountryMenu()
		loadColorIconPool()
		ensurePollingTimer()
		pollForGoals()
	}

	private func statusMenuItem(_ title: String) -> NSMenuItem {
		let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
		item.isEnabled = false
		return item
	}

	private func updateTrackingLabel() {
		trackingMenuItem?.title = selectedTeam.map { "Tracking: \($0.displayName)" } ?? "Tracking: None"
	}

	private func rebuildCountryMenu() {
		guard let menu = countriesMenu else { return }
		menu.removeAllItems()
		guard !availableTeams.isEmpty else {
			menu.addItem(statusMenuItem("No countries available"))
			return
		}
		for team in availableTeams {
			let item = NSMenuItem(title: team.displayName, action: #selector(onCountrySelected(_:)), keyEquivalent: "")
			item.target = self
			item.representedObject = team.id
			item.state = team.id == selectedTeam?.id ? .on : .off
			menu.addItem(item)
		}
	}

	private func setMenuStatus(_ title: String) {
		countriesMenu?.removeAllItems()
		countriesMenu?.addItem(statusMenuItem(title))
	}

	// MARK: - Primary: API

	private func apiRequest(path: String, completion: @escaping @Sendable (Result<Data, Error>) -> Void) {
		let normalized = path.hasPrefix("/") ? String(path.dropFirst()) : path
		let url = apiBaseURL.appendingPathComponent(normalized)
		var request = URLRequest(url: url)
		request.httpMethod = "GET"
		request.setValue("application/json", forHTTPHeaderField: "Accept")
		if let token = ProcessInfo.processInfo.environment["WORLDCUP_API_TOKEN"], !token.isEmpty {
			request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
		}
		URLSession.shared.dataTask(with: request) { data, response, error in
			if let error { completion(.failure(error)); return }
			if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
				completion(.failure(NSError(domain: "API", code: http.statusCode))); return
			}
			completion(.success(data ?? Data()))
		}.resume()
	}

	private func refreshTeams() {
		setMenuStatus("Loading countries...")
		apiRequest(path: "/get/teams") { [weak self] result in
			DispatchQueue.main.async {
				guard let self else { return }
				switch result {
				case .success(let data):
					self.availableTeams = self.parseTeams(from: data)
					guard !self.availableTeams.isEmpty else {
						self.setMenuStatus("No countries found"); return
					}
					if let sel = self.selectedTeam,
						let refreshed = self.availableTeams.first(where: { $0.id == sel.id }) {
						self.selectedTeam = refreshed
					}
					self.rebuildCountryMenu()
					self.updateTrackingLabel()
				case .failure(let error):
					let code = (error as NSError).code
					self.setMenuStatus(code == 401 ? "Unauthorized — set WORLDCUP_API_TOKEN" : "Failed to load countries")
				}
			}
		}
	}

	private func ensurePollingTimer() {
		guard pollingTimer == nil else { return }
		pollingTimer = Timer.scheduledTimer(
			timeInterval: apiPollInterval,
			target: self,
			selector: #selector(pollTick),
			userInfo: nil,
			repeats: true
		)
	}

	@objc private func pollTick() { pollForGoals() }

	private func pollForGoals() {
		guard let team = selectedTeam else { return }
		apiRequest(path: "/get/games") { [weak self] result in
			DispatchQueue.main.async {
				guard let self else { return }
				guard case .success(let data) = result else { return }
				let next = self.parseGoalSnapshot(from: data, teamID: team.id)
				guard self.isSnapshotPrimed else {
					self.lastGoalsByMatchID = next
					self.isSnapshotPrimed = true
					return
				}
				var newGoals = 0
				for (matchID, goals) in next {
					newGoals += max(0, goals - (self.lastGoalsByMatchID[matchID] ?? goals))
				}
				self.lastGoalsByMatchID = next
				if newGoals > 0 { self.triggerWave() }  // same function as the test wave
			}
		}
	}

	// MARK: - JSON Parsing Helpers

	private func jsonArray(from payload: Any, keys: [String]) -> [[String: Any]] {
		if let arr = payload as? [[String: Any]] { return arr }
		if let dict = payload as? [String: Any] {
			for key in keys {
				if let arr = dict[key] as? [[String: Any]] { return arr }
				if let arr = dict[key] as? [Any] { return arr.compactMap { $0 as? [String: Any] } }
			}
			for value in dict.values {
				if let arr = value as? [[String: Any]] { return arr }
				let cast = (value as? [Any])?.compactMap { $0 as? [String: Any] } ?? []
				if !cast.isEmpty { return cast }
			}
		}
		return []
	}

	private func asString(_ v: Any?) -> String? {
		switch v {
		case let s as String: return s
		case let i as Int: return String(i)
		case let d as Double: return String(Int(d))
		default: return nil
		}
	}

	private func asInt(_ v: Any?) -> Int {
		switch v {
		case let i as Int: return i
		case let d as Double: return Int(d)
		case let s as String: return Int(s) ?? 0
		default: return 0
		}
	}

	private func parseTeams(from data: Data) -> [TeamOption] {
		guard !data.isEmpty, let payload = try? JSONSerialization.jsonObject(with: data) else { return [] }
		return jsonArray(from: payload, keys: ["teams", "data", "result"]).compactMap { row in
			guard let id = asString(row["id"]), !id.isEmpty else { return nil }
			let name = asString(row["name_en"]) ?? asString(row["name"]) ?? "Team \(id)"
			return TeamOption(
				id: id, name: name,
				fifaCode: asString(row["fifa_code"])?.uppercased(),
				flagURL: asString(row["flag"]).flatMap(URL.init(string:))
			)
		}.sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
	}

	private func parseGoalSnapshot(from data: Data, teamID: String) -> [String: Int] {
		guard !data.isEmpty, let payload = try? JSONSerialization.jsonObject(with: data) else { return [:] }
		var snapshot: [String: Int] = [:]
		for row in jsonArray(from: payload, keys: ["games", "matches", "data", "result"]) {
			guard let matchID = asString(row["id"]) ?? asString(row["_id"]), !matchID.isEmpty else { continue }
			if asString(row["home_team_id"]) == teamID {
				snapshot[matchID] = asInt(row["home_score"])
			} else if asString(row["away_team_id"]) == teamID {
				snapshot[matchID] = asInt(row["away_score"])
			}
		}
		return snapshot
	}

	// MARK: - Icons

	private func applyIcon() {
		if let path = iconPath, !path.isEmpty, let image = NSImage(contentsOfFile: path) {
			NSApp.applicationIconImage = image
			return
		}
		if let url = collectIconCandidates().randomElement(), let image = NSImage(contentsOf: url) {
			NSApp.applicationIconImage = image
		}
	}

	/// Returns the Resources directory: next to the package root during development,
	/// or inside the app bundle for release builds.
	private func resourceDirectory() -> URL? {
		// During `swift run`: #filePath = Sources/LaOlaWelle/main.swift
		// Three levels up reaches the package root, where Resources/ lives.
		let dev = URL(fileURLWithPath: #filePath)
			.deletingLastPathComponent()
			.deletingLastPathComponent()
			.deletingLastPathComponent()
			.appendingPathComponent("Resources")
		if FileManager.default.fileExists(atPath: dev.path) { return dev }
		return Bundle.main.resourceURL
	}

	private func imageFiles(in directory: URL) -> [URL] {
		let ext = Set(["png", "jpg", "jpeg", "icns", "tiff", "heic", "webp", "gif"])
		let contents = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
		return contents.filter { ext.contains($0.pathExtension.lowercased()) }
	}

	private func collectIconCandidates() -> [URL] {
		guard let dir = resourceDirectory()?.appendingPathComponent("icons") else { return [] }
		return imageFiles(in: dir)
	}

	private func loadColorIconPool() {
		guard let team = selectedTeam, let flagURL = team.flagURL else {
			colorIconPool = []; return
		}
		guard let colorsDir = resourceDirectory()?.appendingPathComponent("colors"),
			FileManager.default.fileExists(atPath: colorsDir.path) else {
			colorIconPool = []; return
		}

		let iconsByColor = groupIconsByColor(in: colorsDir)
		guard !iconsByColor.isEmpty else { colorIconPool = []; return }

		URLSession.shared.dataTask(with: flagURL) { [weak self] data, _, _ in
			guard let self, let data, let image = NSImage(data: data) else { return }
			let detected = Self.detectFlagColors(image: image)
			let icons = detected.flatMap { iconsByColor[$0] ?? [] }.sorted { $0.path < $1.path }
			DispatchQueue.main.async { self.colorIconPool = icons }
		}.resume()
	}

	private func groupIconsByColor(in directory: URL) -> [String: [URL]] {
		let colorKeys = ["red", "yellow", "blue", "white", "black", "green"]
		var grouped: [String: [URL]] = [:]
		for file in imageFiles(in: directory) {
			let lower = file.lastPathComponent.lowercased()
			if let key = colorKeys.first(where: { lower.hasPrefix($0) }) {
				grouped[key, default: []].append(file)
			}
		}
		for key in grouped.keys { grouped[key]?.sort { $0.lastPathComponent < $1.lastPathComponent } }
		return grouped
	}

	nonisolated private static func detectFlagColors(image: NSImage) -> Set<String> {
		let w = 36, h = 24
		guard let bitmap = NSBitmapImageRep(
			bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: h,
			bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
			isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
		), let ctx = NSGraphicsContext(bitmapImageRep: bitmap) else { return [] }

		NSGraphicsContext.saveGraphicsState()
		NSGraphicsContext.current = ctx
		image.draw(in: NSRect(x: 0, y: 0, width: w, height: h),
			from: NSRect(origin: .zero, size: image.size),
			operation: .copy, fraction: 1)
		ctx.flushGraphics()
		NSGraphicsContext.restoreGraphicsState()

		var counts: [String: Int] = [:]
		var total = 0
		for y in 0..<h {
			for x in 0..<w {
				guard let c = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB),
					c.alphaComponent >= 0.2 else { continue }
				total += 1
				let hue = c.hueComponent
				let sat = c.saturationComponent
				let bri = c.brightnessComponent
				let bucket: String?
				if bri < 0.16                          { bucket = "black" }
				else if sat < 0.15 && bri > 0.72       { bucket = "white" }
				else if hue < 0.05 || hue > 0.95       { bucket = "red" }
				else if hue >= 0.11 && hue <= 0.19     { bucket = "yellow" }
				else if hue >= 0.48 && hue <= 0.72     { bucket = "blue" }
				else if hue >= 0.22 && hue <= 0.46     { bucket = "green" }
				else                                    { bucket = nil }
				if let b = bucket { counts[b, default: 0] += 1 }
			}
		}
		let minCount = max(6, total / 30)
		return Set(counts.compactMap { $0.value >= minCount ? $0.key : nil })
	}
}

// MARK: - Entry Point

let context = parseLaunchContext()
let app = NSApplication.shared
let isPrimary = context.instanceIndex == 0 && context.parentPID == nil
// Primary lives in the menu bar only; children appear in the Dock so they can bounce.
app.setActivationPolicy(isPrimary ? .accessory : .regular)
let delegate = AppDelegate(
	instanceIndex: context.instanceIndex,
	parentPID: context.parentPID,
	iconPath: context.iconPath
)
app.delegate = delegate
app.run()
