import SwiftUI
import ExternalAccessory
import UIKit

enum InputDatum: String, CaseIterable, Identifiable {
    case wgs84 = "WGS-84 (GPS原始)"
    case gcj02 = "GCJ-02 (高德/腾讯)"
    var id: String { rawValue }
}

struct ContentView: View {
    @EnvironmentObject var manager: AccessoryGPSManager

    var body: some View {
        TabView {
            ControlTabView()
                .tabItem {
                    Label("定位控制", systemImage: "location.fill")
                }

            FavoritesTabView()
                .tabItem {
                    Label("收藏点", systemImage: "star.fill")
                }

            ProbeTabView()
                .tabItem {
                    Label("协议探测", systemImage: "wrench.and.screwdriver.fill")
                }
        }
        .onAppear {
            manager.requestLocationPermissionAndStart()
        }
    }
}

// MARK: - Tab 1: Location Control

private struct ControlTabView: View {
    @EnvironmentObject var manager: AccessoryGPSManager
    @State private var inputDatum: InputDatum = .wgs84
    @State private var latInput: String = ""
    @State private var lonInput: String = ""
    @State private var centerTrigger: Int = 0
    @State private var newSpotName: String = ""
    @State private var showSaveAlert: Bool = false

    private var gcjPreview: (lat: Double, lon: Double) {
        CoordTransform.wgs84ToGcj02(lat: manager.targetWgsLat, lon: manager.targetWgsLon)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 12) {
                    statusCard
                    liveSystemLocationCard
                    mapSection
                    coordinateInputCard
                    actionBar
                }
                .padding()
            }
            .navigationTitle("DongleGPS")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        manager.refreshAccessories()
                        if !manager.isSessionOpen {
                            manager.autoConnectFirstSupported()
                        }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                }
            }
            .onAppear { syncInputsFromTarget() }
            .onChange(of: manager.targetWgsLat) { _ in syncInputsFromTarget() }
            .onChange(of: manager.targetWgsLon) { _ in syncInputsFromTarget() }
            .onChange(of: inputDatum) { _ in syncInputsFromTarget() }
            .alert("收藏当前目标点", isPresented: $showSaveAlert) {
                TextField("备注名称（如：测试点A）", text: $newSpotName)
                Button("保存") {
                    manager.addFavorite(name: newSpotName)
                    newSpotName = ""
                }
                Button("取消", role: .cancel) { newSpotName = "" }
            }
        }
    }

    private var statusCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Circle()
                    .fill(manager.isSessionOpen ? Color.green : Color.orange)
                    .frame(width: 10, height: 10)
                Text(manager.isSessionOpen ? "外设已连接" : "等待外设连接")
                    .font(.headline)
                Spacer()
                if manager.isInjecting {
                    Text("发送中 (\(manager.txPacketCount)包)")
                        .font(.caption.monospacedDigit())
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.green.opacity(0.18))
                        .cornerRadius(6)
                }
            }
            Text("设备: \(manager.activeAccessoryName)")
                .font(.subheadline)
            Text("协议: \(manager.activeProtocol.isEmpty ? "无 (支持 com.gpsmock.gps / com.ggdw.protocol)" : manager.activeProtocol)")
                .font(.caption)
                .foregroundColor(.secondary)
            if !manager.lastTxPreview.isEmpty {
                Text(manager.lastTxPreview)
                    .font(.caption2.monospaced())
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(12)
        .background(Color(.secondarySystemBackground))
        .cornerRadius(12)
    }

    private var liveSystemLocationCard: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text("系统当前实测定位 (CoreLocation)")
                    .font(.subheadline.bold())
                Spacer()
                if let fromAcc = manager.liveIsFromAccessory {
                    Text(fromAcc ? "外设定位生效" : "非外设源")
                        .font(.caption.bold())
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2)
                        .background(fromAcc ? Color.green.opacity(0.22) : Color.gray.opacity(0.2))
                        .foregroundColor(fromAcc ? .green : .secondary)
                        .cornerRadius(6)
                }
            }
            if let lat = manager.liveLat, let lon = manager.liveLon {
                Text(String(format: "WGS-84: %.6f, %.6f  精度: %.1fm", lat, lon, manager.liveAccuracy ?? -1))
                    .font(.caption.monospaced())
                Text("更新时间: \(manager.liveTimestamp)  权限: \(manager.locationAuthStatus)")
                    .font(.caption2)
                    .foregroundColor(.secondary)
                if let dist = manager.distanceToLiveMeters {
                    let km = dist / 1000.0
                    let overLimit = dist > 15_000.0
                    Text(overLimit
                         ? String(format: "距当前定位 %.1f km (>15km 校验门: 保持发送+飞行模式+关Wi-Fi+定位服务关15~30秒再开)", km)
                         : String(format: "距当前定位 %.2f km (≤15km 可直接生效)", km))
                        .font(.caption2.bold())
                        .foregroundColor(overLimit ? .orange : .green)
                }
            } else {
                Text("等待定位回调... 权限: \(manager.locationAuthStatus)")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        }
        .padding(12)
        .background(Color(.secondarySystemBackground))
        .cornerRadius(12)
    }

    private var mapSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("点击地图选点")
                    .font(.subheadline.bold())
                Spacer()
                Button("居中目标") { centerTrigger += 1 }
                    .font(.caption)
                Button("收藏此点") { showSaveAlert = true }
                    .font(.caption)
            }
            MapPickerView(
                targetLat: $manager.targetWgsLat,
                targetLon: $manager.targetWgsLon,
                centerTrigger: centerTrigger
            )
            .frame(height: 250)
            .cornerRadius(12)
        }
    }

    private var coordinateInputCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker("输入坐标系", selection: $inputDatum) {
                ForEach(InputDatum.allCases) { d in
                    Text(d.rawValue).tag(d)
                }
            }
            .pickerStyle(.segmented)

            HStack {
                TextField("纬度 Lat", text: $latInput)
                    .keyboardType(.numbersAndPunctuation)
                    .textFieldStyle(.roundedBorder)
                TextField("经度 Lon", text: $lonInput)
                    .keyboardType(.numbersAndPunctuation)
                    .textFieldStyle(.roundedBorder)
                Button("应用") { applyManualInput() }
                    .buttonStyle(.bordered)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(String(format: "实际发送 WGS-84: %.6f, %.6f", manager.targetWgsLat, manager.targetWgsLon))
                Text(String(format: "对应火星 GCJ-02: %.6f, %.6f", gcjPreview.lat, gcjPreview.lon))
            }
            .font(.caption.monospaced())
            .foregroundColor(.secondary)

            Toggle("微幅自然抖动 (~1.2m)", isOn: $manager.enableJitter)
                .font(.caption)
        }
        .padding(12)
        .background(Color(.secondarySystemBackground))
        .cornerRadius(12)
    }

    private var actionBar: some View {
        HStack(spacing: 12) {
            Button {
                if manager.isInjecting {
                    manager.stopInjection()
                } else {
                    manager.startInjection()
                }
            } label: {
                Text(manager.isInjecting ? "停止发送 NMEA" : "开始发送 NMEA (1Hz)")
                    .font(.headline)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
            }
            .buttonStyle(.borderedProminent)
            .tint(manager.isInjecting ? .red : .blue)
        }
    }

    private func syncInputsFromTarget() {
        switch inputDatum {
        case .wgs84:
            latInput = String(format: "%.6f", manager.targetWgsLat)
            lonInput = String(format: "%.6f", manager.targetWgsLon)
        case .gcj02:
            let gcj = CoordTransform.wgs84ToGcj02(lat: manager.targetWgsLat, lon: manager.targetWgsLon)
            latInput = String(format: "%.6f", gcj.lat)
            lonInput = String(format: "%.6f", gcj.lon)
        }
    }

    private func applyManualInput() {
        guard let lat = Double(latInput.trimmingCharacters(in: .whitespacesAndNewlines)),
              let lon = Double(lonInput.trimmingCharacters(in: .whitespacesAndNewlines)),
              abs(lat) <= 90, abs(lon) <= 180 else { return }
        switch inputDatum {
        case .wgs84:
            manager.targetWgsLat = lat
            manager.targetWgsLon = lon
        case .gcj02:
            let wgs = CoordTransform.gcj02ToWgs84(lat: lat, lon: lon)
            manager.targetWgsLat = wgs.lat
            manager.targetWgsLon = wgs.lon
        }
        centerTrigger += 1
    }
}

// MARK: - Tab 2: Favorites

private struct FavoritesTabView: View {
    @EnvironmentObject var manager: AccessoryGPSManager

    var body: some View {
        NavigationStack {
            List {
                ForEach(manager.favorites) { spot in
                    Button {
                        manager.selectSpot(spot)
                    } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(spot.name)
                                .font(.headline)
                                .foregroundColor(.primary)
                            Text(String(format: "WGS-84: %.6f, %.6f", spot.wgsLat, spot.wgsLon))
                                .font(.caption.monospaced())
                                .foregroundColor(.secondary)
                        }
                    }
                }
                .onDelete(perform: manager.removeFavorite)
            }
            .navigationTitle("常用收藏点")
            .toolbar {
                EditButton()
            }
        }
    }
}

// MARK: - Tab 3: EA Protocol Probe & Sniffer (Phantom GPS / GG888)

private struct ProbeTabView: View {
    @EnvironmentObject var manager: AccessoryGPSManager
    @State private var customAscii: String = ""
    @State private var customHex: String = ""
    @State private var copiedHint: Bool = false

    var body: some View {
        NavigationStack {
            List {
                Section("已连接 MFi 外设 (点协议建立 EASession)") {
                    Button("刷新外设列表") { manager.refreshAccessories() }
                    if manager.connectedAccessories.isEmpty {
                        Text("当前无 MFi 外设。Phantom GPS 需底部接 5V 线；GG888 可直插。")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    } else {
                        ForEach(manager.connectedAccessories, id: \.connectionID) { acc in
                            VStack(alignment: .leading, spacing: 6) {
                                Text("\(acc.name) — \(acc.manufacturer)")
                                    .font(.headline)
                                Text("型号:\(acc.modelNumber) 固件:\(acc.firmwareRevision) 硬件:\(acc.hardwareRevision) SN:\(acc.serialNumber)")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                                ForEach(acc.protocolStrings, id: \.self) { proto in
                                    Button("连接协议: \(proto)") {
                                        manager.openSession(accessory: acc, protocolString: proto)
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .font(.caption)
                                }
                            }
                            .padding(.vertical, 4)
                        }
                    }
                    if manager.isSessionOpen {
                        Button("断开当前 EASession", role: .destructive) {
                            manager.closeSession()
                        }
                    }
                }

                Section("NMEA 参数调优 (Phantom / GG888)") {
                    Picker("校验和大小写", selection: $manager.checksumStyle) {
                        ForEach(NMEAGenerator.ChecksumStyle.allCases) { s in
                            Text(s.rawValue).tag(s)
                        }
                    }
                    Picker("GPRMC 模板", selection: $manager.rmcStyle) {
                        ForEach(NMEAGenerator.RMCStyle.allCases) { s in
                            Text(s.rawValue).tag(s)
                        }
                    }
                    Toggle("末尾追加 0x00 (试探 GG888)", isOn: $manager.useNullTerminator)
                    HStack {
                        Text(String(format: "发送周期: %.1f 秒", manager.sendIntervalSec))
                        Slider(value: $manager.sendIntervalSec, in: 0.5...5.0, step: 0.5)
                    }
                }

                Section("一键协议试探 (发往当前 EASession)") {
                    if manager.isProbingGG888 {
                        Button("停止当前 GG888 深扫", role: .destructive) {
                            manager.cancelGG888Sweep()
                        }
                        if !manager.probeProgressText.isEmpty {
                            Text(manager.probeProgressText)
                                .font(.caption.monospacedDigit())
                                .foregroundColor(.blue)
                        }
                    } else {
                        Button("★ 1. 核心深扫 GG888 (非$帧头/变体/词典/单字符 ~55秒)") {
                            manager.runGG888DeepSweep(mode: .fullCore)
                        }
                        .foregroundColor(.blue)
                        Button("★ 2. 穷举双字母 $AA..$ZZ (无参+带坐标 共1352条 ~80秒)") {
                            manager.runGG888DeepSweep(mode: .twoLetterAll)
                        }
                        .foregroundColor(.purple)
                    }
                    if !manager.probeSummary.isEmpty {
                        Text(manager.probeSummary)
                            .font(.caption2.monospaced())
                            .foregroundColor(manager.probeHitCount > 0 ? .green : .orange)
                            .textSelection(.enabled)
                    }
                    Button("发一对当前坐标 $GPGGA + $GPRMC") {
                        manager.sendOneNMEAPair()
                    }
                    Button("发纯文本 lat,lon + CRLF") {
                        manager.sendRawText(String(format: "%.6f,%.6f\r\n", manager.targetWgsLat, manager.targetWgsLon))
                    }
                    Button("发纯文本 lon,lat + CRLF") {
                        manager.sendRawText(String(format: "%.6f,%.6f\r\n", manager.targetWgsLon, manager.targetWgsLat))
                    }
                    Button("发 JSON 坐标") {
                        manager.sendRawText(String(format: "{\"lat\":%.6f,\"lon\":%.6f}\r\n", manager.targetWgsLat, manager.targetWgsLon))
                    }
                }

                Section("自定义发送 ($自动校验 / ASCII / HEX)") {
                    HStack {
                        TextField("输入 $命令正文（如 VER 或 SET,39.9,116.4）", text: $customAscii)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        Button("算$校验发") {
                            manager.sendNMEACommand(body: customAscii, terminator: "\n", uppercaseChecksum: true)
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    HStack {
                        Button("原文+CRLF发") {
                            manager.sendRawText(customAscii + "\r\n")
                        }
                        .buttonStyle(.bordered)
                        Button("原文+LF发") {
                            manager.sendRawText(customAscii + "\n")
                        }
                        .buttonStyle(.bordered)
                    }
                    HStack {
                        TextField("输入 Hex（如 FF 55 04 ...）", text: $customHex)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        Button("发Hex") {
                            manager.sendRawHex(customHex)
                        }
                        .buttonStyle(.bordered)
                    }
                }

                Section {
                    HStack {
                        Text("收发日志 (RX: \(manager.rxByteCount)B / TX: \(manager.txPacketCount)包)")
                            .font(.caption.bold())
                        Spacer()
                        Button(copiedHint ? "已复制" : "复制日志") {
                            UIPasteboard.general.string = manager.exportLogText()
                            copiedHint = true
                            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copiedHint = false }
                        }
                        .font(.caption)
                        Button("清空") { manager.clearLogs() }
                            .font(.caption)
                    }
                    ForEach(manager.logs.prefix(60)) { item in
                        VStack(alignment: .leading, spacing: 2) {
                            Text("[\(item.timestamp)] [\(item.direction)] \(item.summary)")
                                .font(.caption2.monospaced())
                                .foregroundColor(item.direction == "RX" ? .green : (item.direction == "TX" ? .blue : .secondary))
                            if !item.hex.isEmpty {
                                Text(item.hex)
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundColor(.secondary)
                            }
                        }
                    }
                }
            }
            .navigationTitle("EA 协议探测台")
            .navigationBarTitleDisplayMode(.inline)
        }
    }
}
