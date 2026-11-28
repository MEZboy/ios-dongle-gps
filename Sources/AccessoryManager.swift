import Foundation
import ExternalAccessory
import CoreLocation
import Combine

struct SavedSpot: Codable, Identifiable, Equatable {
    var id: UUID = UUID()
    var name: String
    var wgsLat: Double
    var wgsLon: Double
}

struct TrafficLogEntry: Identifiable {
    let id = UUID()
    let timestamp: String
    let direction: String // "TX", "RX", "SYS"
    let summary: String
    let hex: String
}

/// Manages ExternalAccessory EASession streaming (Phantom GPS & GG888) and live CoreLocation feedback.
final class AccessoryGPSManager: NSObject, ObservableObject {
    static let knownProtocols = ["com.gpsmock.gps", "com.ggdw.protocol"]

    // Connected accessories & active EA session state
    @Published var connectedAccessories: [EAAccessory] = []
    @Published var activeAccessoryName: String = "未连接"
    @Published var activeProtocol: String = ""
    @Published var isSessionOpen: Bool = false
    @Published var isInjecting: Bool = false

    // Target coordinates (stored internally as WGS-84)
    @Published var targetWgsLat: Double = 39.908722
    @Published var targetWgsLon: Double = 116.397499
    @Published var altitudeMeters: Double = 35.0

    // Injection options
    @Published var sendIntervalSec: Double = 1.0
    @Published var checksumStyle: NMEAGenerator.ChecksumStyle = .lowercase
    @Published var rmcStyle: NMEAGenerator.RMCStyle = .phantomExact
    @Published var enableJitter: Bool = false
    @Published var useNullTerminator: Bool = false
    @Published var autoReconnect: Bool = true
    @Published var txPacketCount: Int = 0
    @Published var rxByteCount: Int = 0
    @Published var lastTxPreview: String = ""

    // Live iOS CoreLocation status (for immediate on-device verification)
    @Published var liveLat: Double?
    @Published var liveLon: Double?
    @Published var liveAccuracy: Double?
    @Published var liveIsFromAccessory: Bool?
    @Published var liveIsSimulated: Bool?
    @Published var liveTimestamp: String = "-"
    @Published var locationAuthStatus: String = "未请求"

    // Protocol probe log & favorites
    @Published var logs: [TrafficLogEntry] = []
    @Published var favorites: [SavedSpot] = []
    @Published var isProbingGG888: Bool = false
    @Published var probeSummary: String = ""

    private var session: EASession?
    private var txQueue: [Data] = []
    private var injectTimer: Timer?
    private var paceTimer: Timer?
    private var pendingSecondPacket: Data?
    private var probeWorkItems: [DispatchWorkItem] = []
    private var lastSentProbeBody: String = ""
    private var probeInterestingHits: [String] = []
    private let locationManager = CLLocationManager()
    private let favoritesKey = "donglegps.favorites.v1"

    var distanceToLiveMeters: Double? {
        guard let lat = liveLat, let lon = liveLon else { return nil }
        let liveLoc = CLLocation(latitude: lat, longitude: lon)
        let targetLoc = CLLocation(latitude: targetWgsLat, longitude: targetWgsLon)
        return liveLoc.distance(from: targetLoc)
    }

    private static let logTimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()

    override init() {
        super.init()
        loadFavorites()
        setupLocationMonitor()
        setupAccessoryNotifications()
        refreshAccessories()
        if !connectedAccessories.isEmpty {
            autoConnectFirstSupported()
        }
    }

    deinit {
        stopInjection()
        closeSession()
        NotificationCenter.default.removeObserver(self)
        EAAccessoryManager.shared().unregisterForLocalNotifications()
    }

    // MARK: - Favorites

    private func loadFavorites() {
        if let raw = UserDefaults.standard.data(forKey: favoritesKey),
           let decoded = try? JSONDecoder().decode([SavedSpot].self, from: raw),
           !decoded.isEmpty {
            favorites = decoded
        } else {
            favorites = [
                SavedSpot(name: "北京·天安门 (公开测试点)", wgsLat: 39.908722, wgsLon: 116.397499),
                SavedSpot(name: "上海·东方明珠 (公开测试点)", wgsLat: 31.239689, wgsLon: 121.499755),
                SavedSpot(name: "Cupertino Apple Park", wgsLat: 37.334606, wgsLon: -122.009102)
            ]
        }
    }

    private func saveFavorites() {
        if let raw = try? JSONEncoder().encode(favorites) {
            UserDefaults.standard.set(raw, forKey: favoritesKey)
        }
    }

    func addFavorite(name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let label = trimmed.isEmpty ? String(format: "%.5f, %.5f", targetWgsLat, targetWgsLon) : trimmed
        favorites.insert(SavedSpot(name: label, wgsLat: targetWgsLat, wgsLon: targetWgsLon), at: 0)
        saveFavorites()
    }

    func removeFavorite(at offsets: IndexSet) {
        favorites.remove(atOffsets: offsets)
        saveFavorites()
    }

    func selectSpot(_ spot: SavedSpot) {
        targetWgsLat = spot.wgsLat
        targetWgsLon = spot.wgsLon
        appendLog(direction: "SYS", summary: "已切换目标点: \(spot.name)", data: nil)
    }

    // MARK: - CoreLocation Monitor & Background Keepalive

    private func setupLocationMonitor() {
        locationManager.delegate = self
        locationManager.desiredAccuracy = kCLLocationAccuracyBest
        locationManager.distanceFilter = kCLDistanceFilterNone
        locationManager.pausesLocationUpdatesAutomatically = false
        updateAuthStatusText(locationManager.authorizationStatus)
    }

    func requestLocationPermissionAndStart() {
        let status = locationManager.authorizationStatus
        if status == .notDetermined {
            locationManager.requestAlwaysAuthorization()
        } else if status == .authorizedWhenInUse || status == .authorizedAlways {
            enableBackgroundIfPossible()
            locationManager.startUpdatingLocation()
        }
        updateAuthStatusText(status)
    }

    private func enableBackgroundIfPossible() {
        if locationManager.authorizationStatus == .authorizedAlways {
            locationManager.allowsBackgroundLocationUpdates = true
        }
    }

    private func updateAuthStatusText(_ status: CLAuthorizationStatus) {
        switch status {
        case .notDetermined: locationAuthStatus = "未授权"
        case .restricted: locationAuthStatus = "受限"
        case .denied: locationAuthStatus = "已拒绝"
        case .authorizedWhenInUse: locationAuthStatus = "使用时允许"
        case .authorizedAlways: locationAuthStatus = "始终允许(支持后台)"
        @unknown default: locationAuthStatus = "未知(\(status.rawValue))"
        }
    }

    // MARK: - ExternalAccessory Lifecycle

    private func setupAccessoryNotifications() {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleAccessoryConnected(_:)),
            name: .EAAccessoryDidConnect,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleAccessoryDisconnected(_:)),
            name: .EAAccessoryDidDisconnect,
            object: nil
        )
        EAAccessoryManager.shared().registerForLocalNotifications()
    }

    func refreshAccessories() {
        let list = EAAccessoryManager.shared().connectedAccessories
        connectedAccessories = list
        if list.isEmpty {
            appendLog(direction: "SYS", summary: "当前未检测到已连接的 MFi 外设", data: nil)
            return
        }
        for acc in list {
            let desc = "\(acc.name) [\(acc.manufacturer)] FW:\(acc.firmwareRevision) SN:\(acc.serialNumber) Protos:\(acc.protocolStrings.joined(separator: ","))"
            appendLog(direction: "SYS", summary: "发现外设: \(desc)", data: nil)
        }
    }

    @objc private func handleAccessoryConnected(_ notification: Notification) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.refreshAccessories()
            if self.autoReconnect, !self.isSessionOpen {
                self.autoConnectFirstSupported()
            }
        }
    }

    @objc private func handleAccessoryDisconnected(_ notification: Notification) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            let wasInjecting = self.isInjecting
            self.appendLog(direction: "SYS", summary: "外设已断开连接", data: nil)
            self.closeSession(keepInjectIntent: wasInjecting)
            self.refreshAccessories()
        }
    }

    func autoConnectFirstSupported() {
        let list = EAAccessoryManager.shared().connectedAccessories
        connectedAccessories = list
        for proto in Self.knownProtocols {
            if let acc = list.first(where: { $0.protocolStrings.contains(proto) }) {
                openSession(accessory: acc, protocolString: proto)
                return
            }
        }
        if let first = list.first, let firstProto = first.protocolStrings.first {
            openSession(accessory: first, protocolString: firstProto)
        } else {
            appendLog(direction: "SYS", summary: "未找到支持的外设协议 (com.gpsmock.gps / com.ggdw.protocol)", data: nil)
        }
    }

    func openSession(accessory: EAAccessory, protocolString: String) {
        closeSession(keepInjectIntent: isInjecting)

        guard let newSession = EASession(accessory: accessory, forProtocol: protocolString) else {
            appendLog(direction: "SYS", summary: "EASession 创建失败: \(accessory.name) / \(protocolString)", data: nil)
            return
        }

        // Apply sensible protocol defaults on connect
        if protocolString == "com.gpsmock.gps" {
            checksumStyle = .lowercase
            rmcStyle = .phantomExact
            useNullTerminator = false
        } else if protocolString == "com.ggdw.protocol" {
            checksumStyle = .uppercase
            rmcStyle = .standardA
        }

        session = newSession
        activeAccessoryName = "\(accessory.name) (\(accessory.manufacturer))"
        activeProtocol = protocolString

        if let input = newSession.inputStream {
            input.delegate = self
            input.schedule(in: .main, forMode: .common)
            input.open()
        }
        if let output = newSession.outputStream {
            output.delegate = self
            output.schedule(in: .main, forMode: .common)
            output.open()
        }

        isSessionOpen = true
        appendLog(direction: "SYS", summary: "EASession 已打开: \(accessory.name) -> \(protocolString)", data: nil)

        if isInjecting {
            scheduleInjectionTimer()
        }
    }

    func closeSession(keepInjectIntent: Bool = false) {
        cancelGG888Sweep()
        paceTimer?.invalidate()
        paceTimer = nil
        pendingSecondPacket = nil
        txQueue.removeAll()

        if !keepInjectIntent {
            stopInjection()
        }

        if let s = session {
            s.inputStream?.close()
            s.inputStream?.remove(from: .main, forMode: .common)
            s.inputStream?.delegate = nil
            s.outputStream?.close()
            s.outputStream?.remove(from: .main, forMode: .common)
            s.outputStream?.delegate = nil
        }
        session = nil
        isSessionOpen = false
        if !keepInjectIntent {
            activeAccessoryName = "未连接"
            activeProtocol = ""
        }
    }

    // MARK: - 1Hz NMEA Injection

    func startInjection() {
        if !isSessionOpen {
            autoConnectFirstSupported()
        }
        guard isSessionOpen else {
            appendLog(direction: "SYS", summary: "无法启动注入: 请先连接尾插外设", data: nil)
            return
        }
        requestLocationPermissionAndStart()
        isInjecting = true
        appendLog(direction: "SYS", summary: String(format: "开始 NMEA 注入 (%.6f, %.6f) 间隔 %.1fs", targetWgsLat, targetWgsLon, sendIntervalSec), data: nil)
        sendOneNMEAPair()
        scheduleInjectionTimer()
    }

    func stopInjection() {
        injectTimer?.invalidate()
        injectTimer = nil
        paceTimer?.invalidate()
        paceTimer = nil
        pendingSecondPacket = nil
        isInjecting = false
    }

    private func scheduleInjectionTimer() {
        injectTimer?.invalidate()
        let interval = max(0.5, sendIntervalSec)
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            self?.sendOneNMEAPair()
        }
        RunLoop.main.add(timer, forMode: .common)
        injectTimer = timer
    }

    /// Generates and sends GPGGA and GPRMC as two distinct packets spaced by 80ms (< 128B each).
    func sendOneNMEAPair() {
        guard isSessionOpen else { return }
        let term = useNullTerminator ? "\r\n\0" : "\r\n"
        let pair = NMEAGenerator.buildPair(
            latitude: targetWgsLat,
            longitude: targetWgsLon,
            altitudeMeters: altitudeMeters,
            checksumStyle: checksumStyle,
            rmcStyle: rmcStyle,
            terminator: term,
            jitterMeters: enableJitter ? 1.2 : 0.0
        )

        guard let ggaData = pair.gga.data(using: .ascii),
              let rmcData = pair.rmc.data(using: .ascii) else { return }

        enqueueWrite(ggaData, logLabel: pair.gga.trimmingCharacters(in: .whitespacesAndNewlines))
        lastTxPreview = pair.gga.trimmingCharacters(in: .whitespacesAndNewlines)

        paceTimer?.invalidate()
        pendingSecondPacket = rmcData
        let rmcPreview = pair.rmc.trimmingCharacters(in: .whitespacesAndNewlines)
        let t = Timer(timeInterval: 0.08, repeats: false) { [weak self] _ in
            guard let self = self, let second = self.pendingSecondPacket else { return }
            self.pendingSecondPacket = nil
            self.enqueueWrite(second, logLabel: rmcPreview)
        }
        RunLoop.main.add(t, forMode: .common)
        paceTimer = t
    }

    // MARK: - Raw Probe Sending (for GG888 reverse engineering)

    func sendRawText(_ text: String) {
        guard isSessionOpen else {
            appendLog(direction: "SYS", summary: "发送失败: EASession 未打开", data: nil)
            return
        }
        guard let data = text.data(using: .utf8), !data.isEmpty else { return }
        lastSentProbeBody = text.trimmingCharacters(in: .whitespacesAndNewlines)
        enqueueWrite(data, logLabel: "ASCII(\(data.count)B): \(text.replacingOccurrences(of: "\r", with: "\\r").replacingOccurrences(of: "\n", with: "\\n"))")
    }

    /// Wraps a raw NMEA-style body with `$<body>*<XOR_HEX><terminator>` and transmits it.
    func sendNMEACommand(body: String, terminator: String = "\n", uppercaseChecksum: Bool = true) {
        let style: NMEAGenerator.ChecksumStyle = uppercaseChecksum ? .uppercase : .lowercase
        let frame = NMEAGenerator.wrapSentence(body: body, checksumStyle: style, terminator: terminator)
        sendRawText(frame)
    }

    /// Runs a structured sweep of LF-only NMEA and `$<VERB>*<CS>\n` candidates against GG888 (`com.ggdw.protocol`).
    /// Any response other than `$ERR*45\n` is highlighted in `probeSummary`.
    func runGG888ProtocolSweep() {
        cancelGG888Sweep()
        guard isSessionOpen else {
            appendLog(direction: "SYS", summary: "无法扫词: 请先连接 com.ggdw.protocol", data: nil)
            return
        }
        stopInjection()
        isProbingGG888 = true
        probeInterestingHits.removeAll()
        probeSummary = "正在探测 GG888 命令集..."

        let lat = targetWgsLat
        let lon = targetWgsLon
        let latStr = String(format: "%.6f", locale: Locale(identifier: "en_US_POSIX"), lat)
        let lonStr = String(format: "%.6f", locale: Locale(identifier: "en_US_POSIX"), lon)
        let coords = NMEAGenerator.formatCoordinate(latitude: lat, longitude: lon)
        let dfTime = DateFormatter()
        dfTime.locale = Locale(identifier: "en_US_POSIX")
        dfTime.timeZone = TimeZone(secondsFromGMT: 0)
        dfTime.dateFormat = "HHmmss"
        let t1 = dfTime.string(from: Date()) + ".0"
        let dfDate = DateFormatter()
        dfDate.locale = Locale(identifier: "en_US_POSIX")
        dfDate.timeZone = TimeZone(secondsFromGMT: 0)
        dfDate.dateFormat = "ddMMyy"
        let d1 = dfDate.string(from: Date())

        // Exact GG888-style GGA/RMC frames with LF-only vs CRLF vs null
        let ggGga = "GPGGA,\(t1),\(coords.lat),\(coords.lon),1,09,0.6,18.0,M,-27.0,M,,"
        let ggRmc = "GPRMC,\(t1),A,\(coords.lat),\(coords.lon),0.0,26.1,\(d1),0.0,E,A"

        let probes: [(String, String)] = [
            // 1. Test LF-only, CRLF, and null-terminated standard NMEA with exact GG888 formatting
            (ggGga, "\n"),
            (ggRmc, "\n"),
            (ggGga, "\r\n"),
            (ggRmc, "\r\n"),
            (ggGga, "\0"),
            (ggRmc, "\0"),
            ("GNGGA,\(t1),\(coords.lat),\(coords.lon),1,09,0.6,18.0,M,-27.0,M,,", "\n"),
            ("GNRMC,\(t1),A,\(coords.lat),\(coords.lon),0.0,26.1,\(d1),0.0,E,A", "\n"),
            ("GPGLL,\(coords.lat),\(coords.lon),\(t1),A,A", "\n"),
            // 2. Info / status / handshake verbs
            ("VER", "\n"), ("VERSION", "\n"), ("INFO", "\n"), ("GET", "\n"),
            ("READ", "\n"), ("STATUS", "\n"), ("STAT", "\n"), ("ID", "\n"),
            ("SN", "\n"), ("PING", "\n"), ("HELP", "\n"), ("TEST", "\n"),
            ("QUERY", "\n"), ("CFG", "\n"), ("MODE", "\n"), ("TIME", "\n"),
            ("START", "\n"), ("STOP", "\n"), ("RESET", "\n"), ("OK", "\n"),
            ("GG", "\n"), ("GGDW", "\n"), ("GGVER", "\n"), ("GGINFO", "\n"), ("GGGET", "\n"),
            ("GPS", "\n"), ("LOC", "\n"), ("POS", "\n"),
            ("V", "\n"), ("Q", "\n"), ("I", "\n"), ("R", "\n"), ("S", "\n"), ("G", "\n"),
            // 3. Coordinate set commands (decimal lat,lon / lon,lat / NMEA)
            ("SET,\(latStr),\(lonStr)", "\n"),
            ("SET,\(lonStr),\(latStr)", "\n"),
            ("SET,1,\(latStr),\(lonStr)", "\n"),
            ("SET,\(coords.lat),\(coords.lon)", "\n"),
            ("GPS,\(latStr),\(lonStr)", "\n"),
            ("GPS,\(lonStr),\(latStr)", "\n"),
            ("GPS,1,\(latStr),\(lonStr)", "\n"),
            ("LOC,\(latStr),\(lonStr)", "\n"),
            ("LOC,\(lonStr),\(latStr)", "\n"),
            ("POS,\(latStr),\(lonStr)", "\n"),
            ("POS,\(lonStr),\(latStr)", "\n"),
            ("GG,\(latStr),\(lonStr)", "\n"),
            ("GGDW,\(latStr),\(lonStr)", "\n"),
            ("GGDW,\(lonStr),\(latStr)", "\n"),
            ("GGSET,\(latStr),\(lonStr)", "\n"),
            ("GGLOC,\(latStr),\(lonStr)", "\n"),
            ("GGPOS,\(latStr),\(lonStr)", "\n"),
            ("GGGPS,\(latStr),\(lonStr)", "\n"),
            ("GPSET,\(latStr),\(lonStr)", "\n"),
            ("GPLOC,\(latStr),\(lonStr)", "\n"),
            ("PGG,\(latStr),\(lonStr)", "\n"),
            ("PGPS,\(latStr),\(lonStr)", "\n"),
            ("PGGA,\(coords.lat),\(coords.lon)", "\n"),
            ("SETGPS,\(latStr),\(lonStr)", "\n"),
            ("SETLOC,\(latStr),\(lonStr)", "\n"),
            ("SETPOS,\(latStr),\(lonStr)", "\n"),
            ("FIX,\(latStr),\(lonStr)", "\n"),
            ("MOCK,\(latStr),\(lonStr)", "\n"),
            ("SIM,\(latStr),\(lonStr)", "\n"),
            ("GOTO,\(latStr),\(lonStr)", "\n"),
            ("MOVE,\(latStr),\(lonStr)", "\n"),
            ("JUMP,\(latStr),\(lonStr)", "\n"),
            ("POINT,\(latStr),\(lonStr)", "\n"),
            ("COORD,\(latStr),\(lonStr)", "\n"),
            ("SAVE,\(latStr),\(lonStr)", "\n"),
            ("WRITE,\(latStr),\(lonStr)", "\n"),
            ("DATA,\(latStr),\(lonStr)", "\n"),
            ("S,\(latStr),\(lonStr)", "\n"),
            ("G,\(latStr),\(lonStr)", "\n"),
            ("L,\(latStr),\(lonStr)", "\n"),
            ("P,\(latStr),\(lonStr)", "\n"),
            // 4. Chinese pinyin command abbreviations (ggdw = 果果定位)
            ("DW,\(latStr),\(lonStr)", "\n"),
            ("DW,\(lonStr),\(latStr)", "\n"),
            ("ZB,\(latStr),\(lonStr)", "\n"),
            ("JW,\(latStr),\(lonStr)", "\n"),
            ("SZ,\(latStr),\(lonStr)", "\n"),
            ("CX", "\n"),
            ("BB", "\n"),
            // 5. Lowercase verbs + key=value style
            ("set,\(latStr),\(lonStr)", "\n"),
            ("gps,\(latStr),\(lonStr)", "\n"),
            ("loc,\(latStr),\(lonStr)", "\n"),
            ("ver", "\n"),
            ("get", "\n"),
            ("LAT=\(latStr),LON=\(lonStr)", "\n"),
            ("GGA,\(coords.lat),\(coords.lon)", "\n"),
            ("RMC,\(coords.lat),\(coords.lon)", "\n"),
        ]

        appendLog(direction: "SYS", summary: "开始 GG888 命令扫词，共 \(probes.count) 条 (每条间隔 160ms)", data: nil)

        for (index, item) in probes.enumerated() {
            let work = DispatchWorkItem { [weak self] in
                guard let self = self, self.isProbingGG888, self.isSessionOpen else { return }
                self.sendNMEACommand(body: item.0, terminator: item.1, uppercaseChecksum: true)
                if index == probes.count - 1 {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                        self.isProbingGG888 = false
                        if self.probeInterestingHits.isEmpty {
                            self.probeSummary = "扫词完成 (\(probes.count)条): 全部返回 $ERR*45 或无应答"
                        } else {
                            self.probeSummary = "命中 \(self.probeInterestingHits.count) 条非ERR应答:\n" + self.probeInterestingHits.joined(separator: "\n")
                        }
                        self.appendLog(direction: "SYS", summary: self.probeSummary, data: nil)
                    }
                }
            }
            probeWorkItems.append(work)
            DispatchQueue.main.asyncAfter(deadline: .now() + Double(index) * 0.16, execute: work)
        }
    }

    func cancelGG888Sweep() {
        for w in probeWorkItems { w.cancel() }
        probeWorkItems.removeAll()
        isProbingGG888 = false
    }

    func sendRawHex(_ hexString: String) {
        guard isSessionOpen else {
            appendLog(direction: "SYS", summary: "发送失败: EASession 未打开", data: nil)
            return
        }
        let cleaned = hexString
            .replacingOccurrences(of: "0x", with: "", options: .caseInsensitive)
            .filter { $0.isHexDigit }
        guard cleaned.count >= 2, cleaned.count % 2 == 0 else {
            appendLog(direction: "SYS", summary: "Hex 格式无效（需偶数个十六进制字符）", data: nil)
            return
        }
        var bytes: [UInt8] = []
        var idx = cleaned.startIndex
        while idx < cleaned.endIndex {
            let next = cleaned.index(idx, offsetBy: 2)
            if let b = UInt8(cleaned[idx..<next], radix: 16) {
                bytes.append(b)
            }
            idx = next
        }
        let data = Data(bytes)
        enqueueWrite(data, logLabel: "HEX(\(data.count)B)")
    }

    private func enqueueWrite(_ data: Data, logLabel: String) {
        if txQueue.count > 16 {
            txQueue.removeFirst(txQueue.count - 8)
        }
        txQueue.append(data)
        appendLog(direction: "TX", summary: logLabel, data: data)
        drainTxQueue()
    }

    private func drainTxQueue() {
        guard let output = session?.outputStream else { return }
        while !txQueue.isEmpty && output.hasSpaceAvailable {
            let packet = txQueue[0]
            let written = packet.withUnsafeBytes { rawBuf -> Int in
                guard let ptr = rawBuf.bindMemory(to: UInt8.self).baseAddress else { return -1 }
                return output.write(ptr, maxLength: packet.count)
            }
            if written > 0 {
                if written == packet.count {
                    txQueue.removeFirst()
                    txPacketCount += 1
                } else {
                    txQueue[0] = packet.subdata(in: written..<packet.count)
                    break
                }
            } else {
                if let err = output.streamError {
                    appendLog(direction: "SYS", summary: "写入错误: \(err.localizedDescription)", data: nil)
                }
                break
            }
        }
    }

    private func readIncomingBytes(from input: InputStream) {
        var buffer = [UInt8](repeating: 0, count: 1024)
        while input.hasBytesAvailable {
            let readCount = input.read(&buffer, maxLength: buffer.count)
            if readCount > 0 {
                let data = Data(buffer[0..<readCount])
                rxByteCount += readCount
                let ascii = String(bytes: data.map { (32...126).contains($0) ? $0 : 46 }, encoding: .ascii) ?? ""
                appendLog(direction: "RX", summary: "收到 \(readCount)B: \(ascii)", data: data)
                if isProbingGG888 {
                    let trimmed = ascii.trimmingCharacters(in: CharacterSet(charactersIn: ". "))
                    if trimmed != "$ERR*45" {
                        probeInterestingHits.append("TX=\(lastSentProbeBody) => RX=\(ascii)")
                    }
                }
            } else {
                break
            }
        }
    }

    func clearLogs() {
        logs.removeAll()
    }

    func exportLogText() -> String {
        logs.map { "[\($0.timestamp)] [\($0.direction)] \($0.summary)\($0.hex.isEmpty ? "" : "\n  HEX: \($0.hex)")" }
            .joined(separator: "\n")
    }

    private func appendLog(direction: String, summary: String, data: Data?) {
        let ts = Self.logTimeFormatter.string(from: Date())
        let hex = data.map { $0.map { String(format: "%02X", $0) }.joined(separator: " ") } ?? ""
        let entry = TrafficLogEntry(timestamp: ts, direction: direction, summary: summary, hex: hex)
        logs.insert(entry, at: 0)
        if logs.count > 200 {
            logs.removeLast(logs.count - 200)
        }
    }
}

// MARK: - StreamDelegate

extension AccessoryGPSManager: StreamDelegate {
    func stream(_ aStream: Stream, handle eventCode: Stream.Event) {
        switch eventCode {
        case .openCompleted:
            let name = (aStream === session?.inputStream) ? "InputStream" : "OutputStream"
            appendLog(direction: "SYS", summary: "\(name) 打开完成", data: nil)
        case .hasBytesAvailable:
            if let input = aStream as? InputStream {
                readIncomingBytes(from: input)
            }
        case .hasSpaceAvailable:
            drainTxQueue()
        case .errorOccurred:
            appendLog(direction: "SYS", summary: "流错误: \(aStream.streamError?.localizedDescription ?? "unknown")", data: nil)
        case .endEncountered:
            appendLog(direction: "SYS", summary: "流已结束 (EOF)", data: nil)
        default:
            break
        }
    }
}

// MARK: - CLLocationManagerDelegate

extension AccessoryGPSManager: CLLocationManagerDelegate {
    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        updateAuthStatusText(manager.authorizationStatus)
        if manager.authorizationStatus == .authorizedAlways || manager.authorizationStatus == .authorizedWhenInUse {
            enableBackgroundIfPossible()
            manager.startUpdatingLocation()
        }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let loc = locations.last else { return }
        liveLat = loc.coordinate.latitude
        liveLon = loc.coordinate.longitude
        liveAccuracy = loc.horizontalAccuracy
        liveTimestamp = Self.logTimeFormatter.string(from: loc.timestamp)
        if let src = loc.sourceInformation {
            liveIsFromAccessory = src.isProducedByAccessory
            liveIsSimulated = src.isSimulatedBySoftware
        } else {
            liveIsFromAccessory = nil
            liveIsSimulated = nil
        }
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        appendLog(direction: "SYS", summary: "CoreLocation 提示: \(error.localizedDescription)", data: nil)
    }
}
