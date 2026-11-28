import Foundation
import ExternalAccessory
import CoreLocation
import Combine
import UIKit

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

private struct ProbeItem {
    let label: String
    let payload: Data
    let expectsDollarErr: Bool
}

enum GG888SweepMode {
    case fullCore        // Group 1 + 2 + 3A: non-$ 256 first bytes, binary/AT, $ variants, extended dict, 1-char
    case twoLetterAll    // Group 3B + 3C: $AA..$ZZ bare and with coordinates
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
    @Published var probeProgressText: String = ""
    @Published var probeSummary: String = ""
    @Published var probeHitCount: Int = 0

    private var session: EASession?
    private var txQueue: [Data] = []
    private var injectTimer: Timer?
    private var paceTimer: Timer?
    private var pendingSecondPacket: Data?
    private var probeQueue: [ProbeItem] = []
    private var probeIndex: Int = 0
    private var probeCurrentItem: ProbeItem?
    private var probeCurrentRxBuffer = Data()
    private var probeTimeoutTimer: Timer?
    private var probeSettleTimer: Timer?
    private var probeNextTimer: Timer?
    private var probeErrCount: Int = 0
    private var probeSilentNonDollarCount: Int = 0
    private var probeInterestingHits: [String] = []
    private var probeDollarSilentHits: [String] = []
    private var probeGroupTitle: String = ""
    private var probeStartTime: Date = Date()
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
        enqueueWrite(data, logLabel: "ASCII(\(data.count)B): \(text.replacingOccurrences(of: "\r", with: "\\r").replacingOccurrences(of: "\n", with: "\\n"))")
    }

    /// Wraps a raw NMEA-style body with `$<body>*<XOR_HEX><terminator>` and transmits it.
    func sendNMEACommand(body: String, terminator: String = "\n", uppercaseChecksum: Bool = true) {
        let style: NMEAGenerator.ChecksumStyle = uppercaseChecksum ? .uppercase : .lowercase
        let frame = NMEAGenerator.wrapSentence(body: body, checksumStyle: style, terminator: terminator)
        sendRawText(frame)
    }

    /// Runs a serialized RX-driven high-speed deep sweep against GG888 (`com.ggdw.protocol`).
    /// Eliminates iOS `asyncAfter` timer coalescing packet drops and false-positive `$ERR*45` coalescing hits.
    func runGG888DeepSweep(mode: GG888SweepMode) {
        cancelGG888Sweep()
        guard isSessionOpen else {
            appendLog(direction: "SYS", summary: "无法深扫: 请先连接 com.ggdw.protocol", data: nil)
            return
        }
        stopInjection()

        let items = buildProbeItems(for: mode)
        probeQueue = items
        probeIndex = 0
        probeCurrentItem = nil
        probeCurrentRxBuffer = Data()
        probeErrCount = 0
        probeSilentNonDollarCount = 0
        probeInterestingHits.removeAll()
        probeDollarSilentHits.removeAll()
        probeHitCount = 0
        probeStartTime = Date()
        probeGroupTitle = (mode == .fullCore) ? "核心深扫(帧头/变体/词典/单字符)" : "双字母穷举($AA..$ZZ 无参+坐标)"
        isProbingGG888 = true
        probeProgressText = "\(probeGroupTitle): 0 / \(items.count)"
        probeSummary = "正在串行扫描 (\(items.count) 条，RX 驱动无丢包)..."
        DispatchQueue.main.async { UIApplication.shared.isIdleTimerDisabled = true }

        appendLog(direction: "SYS", summary: "开始 GG888 \(probeGroupTitle)，共 \(items.count) 条 (RX驱动串行，无定时器合并)", data: nil)
        sendNextProbeItem()
    }

    private func buildProbeItems(for mode: GG888SweepMode) -> [ProbeItem] {
        var items: [ProbeItem] = []
        var seenPayloads = Set<Data>()

        func add(_ label: String, data: Data, expectsDollarErr: Bool) {
            guard !data.isEmpty, !seenPayloads.contains(data) else { return }
            seenPayloads.insert(data)
            items.append(ProbeItem(label: label, payload: data, expectsDollarErr: expectsDollarErr))
        }

        func addAscii(_ label: String, text: String, expectsDollarErr: Bool) {
            if let d = text.data(using: .utf8) {
                add(label, data: d, expectsDollarErr: expectsDollarErr)
            }
        }

        func addDollar(_ body: String, term: String = "\n", style: NMEAGenerator.ChecksumStyle = .uppercase) {
            let frame = NMEAGenerator.wrapSentence(body: body, checksumStyle: style, terminator: term)
            let termTag: String
            switch term {
            case "\n": termTag = ""
            case "\r\n": termTag = "[CRLF]"
            case "\r": termTag = "[CR]"
            case "\0": termTag = "[NUL]"
            case "": termTag = "[NONE]"
            default: termTag = "[T]"
            }
            let styleTag = (style == .lowercase) ? "[lc]" : ""
            addAscii("\(frame.trimmingCharacters(in: CharacterSet(charactersIn: "\r\n\0")))\(termTag)\(styleTag)", text: frame, expectsDollarErr: true)
        }

        let posix = Locale(identifier: "en_US_POSIX")
        let lat = targetWgsLat
        let lon = targetWgsLon
        let latStr = String(format: "%.6f", locale: posix, lat)
        let lonStr = String(format: "%.6f", locale: posix, lon)
        let latInt = Int(llround(lat * 1_000_000.0))
        let lonInt = Int(llround(lon * 1_000_000.0))
        let coords = NMEAGenerator.formatCoordinate(latitude: lat, longitude: lon)

        let dfTime = DateFormatter()
        dfTime.locale = posix
        dfTime.timeZone = TimeZone(secondsFromGMT: 0)
        dfTime.dateFormat = "HHmmss"
        let tBase = dfTime.string(from: Date())
        let t1 = tBase + ".0"
        let t2 = tBase + ".00"
        let dfDate = DateFormatter()
        dfDate.locale = posix
        dfDate.timeZone = TimeZone(secondsFromGMT: 0)
        dfDate.dateFormat = "ddMMyy"
        let d1 = dfDate.string(from: Date())

        switch mode {
        case .fullCore:
            // --- Group 1A: All 255 non-'$' first bytes (0x00..0xFF excluding 0x24) ---
            for b in 0...255 where b != 0x24 {
                let byte = UInt8(b)
                add(String(format: "BYTE_0x%02X", b), data: Data([byte, 0x0A]), expectsDollarErr: false)
            }

            // --- Group 1B: Non-'$' ASCII / AT / Binary sync headers ---
            let nonDollarAscii: [String] = [
                "AT\r\n", "AT\n", "ATI\r\n", "AT+VER\r\n", "AT+INFO\r\n", "AT+GPS?\r\n",
                "AT+LOC?\r\n", "AT+CGPSINFO\r\n", "AT+SET=\(latStr),\(lonStr)\r\n",
                "+++", "?\r\n", "help\r\n", "ver\r\n", "info\r\n", "status\r\n",
                "#SET,\(latStr),\(lonStr)\n", "@SET,\(latStr),\(lonStr)\n",
                "!SET,\(latStr),\(lonStr)\n", ">SET,\(latStr),\(lonStr)\n",
                ":SET,\(latStr),\(lonStr)\n", "*SET,\(latStr),\(lonStr)\n",
                "GG,\(latStr),\(lonStr)\n", "GGDW,\(latStr),\(lonStr)\n",
                "GPS,\(latStr),\(lonStr)\n", "SET,\(latStr),\(lonStr)\n",
                "LOC,\(latStr),\(lonStr)\n", "DW,\(latStr),\(lonStr)\n",
                "\(latStr),\(lonStr)\n", "\(lonStr),\(latStr)\n",
            ]
            for s in nonDollarAscii {
                addAscii(s.replacingOccurrences(of: "\r", with: "\\r").replacingOccurrences(of: "\n", with: "\\n"), text: s, expectsDollarErr: false)
            }

            let binaryHeaders: [(String, [UInt8])] = [
                ("BIN_AA55_00", [0xAA, 0x55, 0x00, 0x00]),
                ("BIN_AA55_01", [0xAA, 0x55, 0x01, 0x00]),
                ("BIN_55AA_00", [0x55, 0xAA, 0x00, 0x00]),
                ("BIN_55AA_01", [0x55, 0xAA, 0x01, 0x00]),
                ("BIN_A55A_00", [0xA5, 0x5A, 0x00, 0x00]),
                ("BIN_5AA5_00", [0x5A, 0xA5, 0x00, 0x00]),
                ("BIN_FF55_IAP", [0xFF, 0x55, 0x02, 0x00, 0x00, 0xFE]),
                ("BIN_FE01", [0xFE, 0x01, 0x00, 0x01]),
                ("BIN_7E01", [0x7E, 0x01, 0x00, 0x7E]),
                ("BIN_STX_ETX", [0x02, 0x00, 0x03]),
                ("BIN_UBX_MONVER", [0xB5, 0x62, 0x0A, 0x04, 0x00, 0x00, 0x0E, 0x34]),
                ("BIN_SIRF_VER", [0xA0, 0xA2, 0x00, 0x01, 0x84, 0x00, 0x84, 0xB0, 0xB3]),
                ("BIN_SKYTRAQ_VER", [0xA0, 0xA1, 0x00, 0x02, 0x02, 0x01, 0x03, 0x0D, 0x0A]),
            ]
            for (name, bytes) in binaryHeaders {
                add(name, data: Data(bytes), expectsDollarErr: false)
            }

            // --- Group 1C: '$' framing, checksum, terminator & separator variants ---
            let ggGga1 = "GPGGA,\(t1),\(coords.lat),\(coords.lon),1,09,0.6,18.0,M,-27.0,M,,"
            let ggGga2 = "GPGGA,\(t2),\(coords.lat),\(coords.lon),1,09,0.6,18.0,M,-27.0,M,,"
            let ggGga0 = "GPGGA,\(tBase),\(coords.lat),\(coords.lon),1,09,0.6,18.0,M,-27.0,M,,"
            let ggRmc1 = "GPRMC,\(t1),A,\(coords.lat),\(coords.lon),0.0,26.1,\(d1),0.0,E,A"
            let ggRmc2 = "GPRMC,\(t2),A,\(coords.lat),\(coords.lon),0.0,26.1,\(d1),0.0,E,A"

            for body in [ggGga1, ggRmc1, "VER", "SET,\(latStr),\(lonStr)"] {
                // Lowercase XOR, CR-only, no-terminator
                addDollar(body, term: "\n", style: .lowercase)
                addDollar(body, term: "\r\n", style: .lowercase)
                addDollar(body, term: "\r", style: .uppercase)
                addDollar(body, term: "", style: .uppercase)
                // XOR including '$' (0x24)
                let csWithDollar = NMEAGenerator.checksum(for: body) ^ 0x24
                addAscii("$\(body)*\(String(format: "%02X", csWithDollar))[XOR$]", text: "$\(body)*\(String(format: "%02X", csWithDollar))\n", expectsDollarErr: true)
                // 8-bit SUM checksum
                let sumCs = body.utf8.reduce(UInt8(0)) { $0 &+ $1 }
                addAscii("$\(body)*\(String(format: "%02X", sumCs))[SUM]", text: "$\(body)*\(String(format: "%02X", sumCs))\n", expectsDollarErr: true)
                // No checksum at all
                addAscii("$\(body)[NOCS_LF]", text: "$\(body)\n", expectsDollarErr: true)
                addAscii("$\(body)[NOCS_CRLF]", text: "$\(body)\r\n", expectsDollarErr: true)
            }
            addDollar(ggGga2, term: "\n")
            addDollar(ggGga0, term: "\n")
            addDollar(ggRmc2, term: "\n")

            for verb in ["SET", "GPS", "LOC", "GG", "GGDW", "DW"] {
                for sep in ["=", ":", " ", ";", "|"] {
                    addDollar("\(verb)\(sep)\(latStr),\(lonStr)")
                }
            }

            // --- Group 2A: Proprietary NMEA $P... prefixes ---
            let propBare: [String] = [
                "PMTK000", "PMTK605", "PUBX,00", "PUBX,04", "PSRF100", "PCAS06,0",
                "PSTI,00", "PAIR001", "PGRM", "PGG", "PGGDW", "PGDW", "PGPS",
                "PLOC", "PSET", "PGGA", "PRMC", "PFIX", "PMOCK", "PSIM", "PGM"
            ]
            for p in propBare {
                addDollar(p)
                addDollar("\(p),\(latStr),\(lonStr)")
            }

            // --- Group 2B: Extended verb dictionary (bare) ---
            let bareVerbs: [String] = [
                "VER", "VERSION", "FW", "HW", "INFO", "GET", "READ", "STATUS", "STAT", "STATE",
                "ID", "UID", "UUID", "SN", "MAC", "DEV", "DEVICE", "MODEL", "NAME", "CHIP", "MCU",
                "PING", "PONG", "HEART", "HB", "ALIVE", "HELLO", "HI", "OK", "ACK", "SYNC",
                "INIT", "OPEN", "CLOSE", "START", "STOP", "RUN", "PLAY", "PAUSE", "RESUME",
                "RESET", "RST", "REBOOT", "BOOT", "SLEEP", "WAKE", "ON", "OFF", "ENABLE", "DISABLE",
                "EN", "DIS", "AUTH", "LOGIN", "KEY", "PWD", "PASS", "TOKEN", "SIGN", "VERIFY",
                "CHECK", "CHK", "LIC", "ACT", "BIND", "REG", "RAND", "SEED", "HELP", "TEST",
                "DEBUG", "DBG", "LOG", "SHOW", "LIST", "PRINT", "ECHO", "CFG", "CONF", "CONFIG",
                "PARAM", "MODE", "RATE", "FREQ", "TIME", "DATE", "UTC", "RTC", "SAVE", "LOAD",
                "CLEAR", "CLR", "DEL", "ERASE", "FLASH", "EEP", "OTA", "UPG", "UPDATE", "DFU",
                "IAP", "ISP", "QUERY", "ASK", "GG", "GGDW", "GG888", "GGVER", "GGINFO", "GGGET",
                "GGSET", "GGLOC", "GGPOS", "GGGPS", "GGRST", "GGSTOP", "GGSTART", "GPS", "GNSS",
                "NMEA", "LOC", "POS", "FIX", "MOCK", "SIM", "FAKE", "SPOOF", "VIRTUAL", "MAP",
                "NAV", "ROUTE", "TRACK", "WALK", "MOVE", "GOTO", "JUMP", "STEP", "HOME", "BACK",
                "DW", "DINGWEI", "ZB", "JW", "SZ", "CX", "BB", "TZ", "KS", "QX", "CZ",
                "BD", "GD", "GCJ", "WGS", "CMD", "CTRL", "DATA", "WRITE", "SEND", "PUSH",
                "SET", "PUT", "ADD", "NEW", "MOD", "CHG", "CHANGE", "ALT", "SPEED", "HEAD", "DIR"
            ]
            for v in bareVerbs {
                addDollar(v)
            }

            // --- Group 2C: Multi-format coordinate commands ---
            let coordVerbs: [String] = [
                "SET", "GPS", "LOC", "POS", "GG", "GGDW", "DW", "ZB", "JW", "SZ",
                "FIX", "MOCK", "SIM", "GOTO", "MOVE", "JUMP", "SAVE", "WRITE", "DATA",
                "CMD", "NMEA", "GGA", "RMC", "GLL", "PGG", "PGGDW", "PGDW", "PGPS",
                "SETGPS", "SETLOC", "SETPOS", "GGSET", "GGLOC", "GGPOS", "GGGPS",
                "WGS", "GCJ", "BD", "GD", "COORD", "POINT", "TARGET", "TP",
                "set", "gps", "loc", "gg", "ggdw", "dw"
            ]
            for v in coordVerbs {
                addDollar("\(v),\(latStr),\(lonStr)")
                addDollar("\(v),\(lonStr),\(latStr)")
                addDollar("\(v),\(coords.lat),\(coords.lon)")
            }

            for v in ["SET", "GPS", "LOC", "GG", "GGDW", "DW", "POS", "CMD"] {
                addDollar("\(v),1,\(latStr),\(lonStr)")
                addDollar("\(v),0,\(latStr),\(lonStr)")
                addDollar("\(v),\(latStr),\(lonStr),35.0")
                addDollar("\(v),\(latInt),\(lonInt)")
                addDollar("\(v),N,\(latStr),E,\(lonStr)")
            }

            // Numeric opcodes $00..$20
            for n in 0...20 {
                let code = String(format: "%02d", n)
                addDollar(code)
                addDollar("\(code),\(latStr),\(lonStr)")
            }

            // --- Group 3A: All 36 1-char $A..$Z, $0..$9 (bare + 3 coord formats) ---
            let oneChars = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789")
            for ch in oneChars {
                let s = String(ch)
                addDollar(s)
                addDollar("\(s),\(latStr),\(lonStr)")
                addDollar("\(s),\(lonStr),\(latStr)")
                addDollar("\(s),\(coords.lat),\(coords.lon)")
            }

        case .twoLetterAll:
            let letters = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ")
            // First pass: all 676 bare $AA..$ZZ
            for a in letters {
                for b in letters {
                    addDollar("\(a)\(b)")
                }
            }
            // Second pass: all 676 with coordinates $AA,lat,lon
            for a in letters {
                for b in letters {
                    addDollar("\(a)\(b),\(latStr),\(lonStr)")
                }
            }
        }

        return items
    }

    private func sendNextProbeItem() {
        probeTimeoutTimer?.invalidate()
        probeTimeoutTimer = nil
        probeSettleTimer?.invalidate()
        probeSettleTimer = nil
        probeNextTimer?.invalidate()
        probeNextTimer = nil

        guard isProbingGG888, isSessionOpen else {
            cancelGG888Sweep()
            return
        }
        guard probeIndex < probeQueue.count else {
            finishGG888Sweep()
            return
        }

        let item = probeQueue[probeIndex]
        probeCurrentItem = item
        probeCurrentRxBuffer = Data()

        if probeIndex % 10 == 0 || probeIndex == probeQueue.count - 1 {
            probeProgressText = "\(probeGroupTitle): \(probeIndex + 1) / \(probeQueue.count) (命中 \(probeHitCount))"
        }
        if probeIndex > 0 && probeIndex % 150 == 0 {
            appendLog(direction: "SYS", summary: "深扫进度 \(probeIndex)/\(probeQueue.count) | ERR:\(probeErrCount) 静默:\(probeSilentNonDollarCount) 命中:\(probeHitCount)", data: nil)
        }

        enqueueWrite(item.payload, logLabel: item.label, recordLog: false)

        // Wait up to 140ms for '$' probes (normally respond in 30-65ms), 65ms for non-'$' probes
        let timeoutSec: TimeInterval = item.expectsDollarErr ? 0.14 : 0.065
        let t = Timer(timeInterval: timeoutSec, repeats: false) { [weak self] _ in
            self?.finalizeCurrentProbeAndContinue()
        }
        RunLoop.main.add(t, forMode: .common)
        probeTimeoutTimer = t
    }

    private func handleProbeRxChunk(_ data: Data) {
        guard isProbingGG888, probeCurrentItem != nil else { return }
        probeCurrentRxBuffer.append(data)
        probeTimeoutTimer?.invalidate()
        probeTimeoutTimer = nil

        // Short 22ms settle window to capture multi-chunk replies before evaluating & advancing
        probeSettleTimer?.invalidate()
        let settle = Timer(timeInterval: 0.022, repeats: false) { [weak self] _ in
            self?.finalizeCurrentProbeAndContinue()
        }
        RunLoop.main.add(settle, forMode: .common)
        probeSettleTimer = settle
    }

    private func isOnlyStandardErr(_ data: Data) -> Bool {
        guard !data.isEmpty else { return false }
        let ascii = String(bytes: data.map { (32...126).contains($0) ? $0 : 10 }, encoding: .ascii) ?? ""
        let tokens = ascii
            .split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard !tokens.isEmpty else { return false }
        return tokens.allSatisfy { $0 == "$ERR*45" }
    }

    private func finalizeCurrentProbeAndContinue() {
        probeTimeoutTimer?.invalidate()
        probeTimeoutTimer = nil
        probeSettleTimer?.invalidate()
        probeSettleTimer = nil

        guard isProbingGG888, let item = probeCurrentItem else { return }
        let rx = probeCurrentRxBuffer
        probeCurrentItem = nil
        probeCurrentRxBuffer = Data()

        if rx.isEmpty {
            if item.expectsDollarErr {
                // Unexpected silence on a '$' command: record separately!
                probeDollarSilentHits.append(item.label)
                if probeDollarSilentHits.count <= 20 {
                    appendLog(direction: "SYS", summary: "[静默$] TX=\(item.label) => 0B (140ms无回包)", data: item.payload)
                }
            } else {
                probeSilentNonDollarCount += 1
            }
        } else {
            let ascii = String(bytes: rx.map { (32...126).contains($0) ? $0 : 46 }, encoding: .ascii) ?? ""
            let hex = rx.map { String(format: "%02X", $0) }.joined(separator: " ")
            if item.expectsDollarErr && isOnlyStandardErr(rx) {
                probeErrCount += 1
            } else {
                let hitLine = "TX=\(item.label) => RX(\(rx.count)B)=\(ascii) [\(hex)]"
                probeInterestingHits.append(hitLine)
                probeHitCount = probeInterestingHits.count
                appendLog(direction: "RX", summary: "★命中! \(hitLine)", data: rx)
                probeSummary = "实时命中 \(probeHitCount) 条:\n" + probeInterestingHits.prefix(12).joined(separator: "\n")
            }
        }

        probeIndex += 1
        let next = Timer(timeInterval: 0.012, repeats: false) { [weak self] _ in
            self?.sendNextProbeItem()
        }
        RunLoop.main.add(next, forMode: .common)
        probeNextTimer = next
    }

    private func finishGG888Sweep() {
        let elapsed = Date().timeIntervalSince(probeStartTime)
        let total = probeQueue.count
        isProbingGG888 = false
        DispatchQueue.main.async { UIApplication.shared.isIdleTimerDisabled = false }
        probeProgressText = "\(probeGroupTitle): 完成 \(total)/\(total) (\(String(format: "%.1f", elapsed))s)"

        var reportLines: [String] = []
        reportLines.append("\(probeGroupTitle)完成: 共 \(total) 条，耗时 \(String(format: "%.1f", elapsed))s")
        reportLines.append("统计: $ERR*45=\(probeErrCount) | 非$静默=\(probeSilentNonDollarCount) | 有效命中=\(probeInterestingHits.count) | $静默=\(probeDollarSilentHits.count)")

        if !probeInterestingHits.isEmpty {
            reportLines.append("--- 命中明细 ---")
            reportLines.append(contentsOf: probeInterestingHits.prefix(30))
        }
        if !probeDollarSilentHits.isEmpty {
            reportLines.append("--- $命令无回包(前20条) ---")
            reportLines.append(probeDollarSilentHits.prefix(20).joined(separator: ", "))
        }
        if probeInterestingHits.isEmpty && probeDollarSilentHits.isEmpty {
            reportLines.append("结果: 全部 $ 命令返回 $ERR*45，全部非 $ 帧头静默")
        }

        probeSummary = reportLines.joined(separator: "\n")
        appendLog(direction: "SYS", summary: probeSummary, data: nil)
    }

    func cancelGG888Sweep() {
        probeTimeoutTimer?.invalidate()
        probeTimeoutTimer = nil
        probeSettleTimer?.invalidate()
        probeSettleTimer = nil
        probeNextTimer?.invalidate()
        probeNextTimer = nil
        probeCurrentItem = nil
        probeCurrentRxBuffer = Data()
        probeQueue.removeAll()
        if isProbingGG888 {
            isProbingGG888 = false
            DispatchQueue.main.async { UIApplication.shared.isIdleTimerDisabled = false }
            probeProgressText = "已手动停止"
        }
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

    private func enqueueWrite(_ data: Data, logLabel: String, recordLog: Bool = true) {
        if txQueue.count > 16 {
            txQueue.removeFirst(txQueue.count - 8)
        }
        txQueue.append(data)
        if recordLog {
            appendLog(direction: "TX", summary: logLabel, data: data)
        }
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
                if isProbingGG888 {
                    handleProbeRxChunk(data)
                } else {
                    let ascii = String(bytes: data.map { (32...126).contains($0) ? $0 : 46 }, encoding: .ascii) ?? ""
                    appendLog(direction: "RX", summary: "收到 \(readCount)B: \(ascii)", data: data)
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
        var header = ""
        if !probeSummary.isEmpty {
            header = "=== GG888 深扫汇总 ===\n\(probeSummary)\n=====================\n"
        }
        let body = logs.map { "[\($0.timestamp)] [\($0.direction)] \($0.summary)\($0.hex.isEmpty ? "" : "\n  HEX: \($0.hex)")" }
            .joined(separator: "\n")
        return header + body
    }

    private func appendLog(direction: String, summary: String, data: Data?) {
        let ts = Self.logTimeFormatter.string(from: Date())
        let hex = data.map { $0.map { String(format: "%02X", $0) }.joined(separator: " ") } ?? ""
        let entry = TrafficLogEntry(timestamp: ts, direction: direction, summary: summary, hex: hex)
        logs.insert(entry, at: 0)
        if logs.count > 400 {
            logs.removeLast(logs.count - 400)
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
