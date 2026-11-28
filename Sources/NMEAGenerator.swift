import Foundation

/// NMEA 0183 sentence generator tuned for Lightning MFi GPS accessories (Phantom GPS / GG888).
/// Note: Phantom GPS has a 128-byte internal RX buffer, so GPGGA and GPRMC must be sent separately.
struct NMEAGenerator {
    enum ChecksumStyle: String, CaseIterable, Identifiable {
        case lowercase = "小写 (Phantom默认)"
        case uppercase = "大写 (标准NMEA)"
        var id: String { rawValue }
    }

    enum RMCStyle: String, CaseIterable, Identifiable {
        case phantomExact = "Phantom兼容 (D)"
        case standardA = "标准NMEA (A)"
        var id: String { rawValue }
    }

    private static let posixLocale = Locale(identifier: "en_US_POSIX")
    private static let utcTimeZone = TimeZone(secondsFromGMT: 0)!

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = posixLocale
        f.timeZone = utcTimeZone
        f.dateFormat = "HHmmss.00"
        return f
    }()

    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = posixLocale
        f.timeZone = utcTimeZone
        f.dateFormat = "ddMMyy"
        return f
    }()

    /// Formats decimal degrees into NMEA DDMM.MMMMMM,N/S and DDDMM.MMMMMM,E/W.
    /// Explicitly zero-pads integer minutes to avoid NSString %09.6f space-padding bugs when minutes < 10.
    static func formatCoordinate(latitude: Double, longitude: Double) -> (lat: String, lon: String) {
        let latHem = latitude >= 0 ? "N" : "S"
        let lonHem = longitude >= 0 ? "E" : "W"

        let (latDeg, latMinInt, latMinFrac) = splitDegMinParts(abs(latitude))
        let (lonDeg, lonMinInt, lonMinFrac) = splitDegMinParts(abs(longitude))

        let latStr = String(format: "%02d%02d.%06d,%@", locale: posixLocale, latDeg, latMinInt, latMinFrac, latHem)
        let lonStr = String(format: "%03d%02d.%06d,%@", locale: posixLocale, lonDeg, lonMinInt, lonMinFrac, lonHem)
        return (latStr, lonStr)
    }

    private static func splitDegMinParts(_ absValue: Double) -> (Int, Int, Int) {
        var deg = Int(floor(absValue))
        let totalMinutes = (absValue - Double(deg)) * 60.0
        var scaled = Int(llround(totalMinutes * 1_000_000.0))
        if scaled >= 60_000_000 {
            deg += 1
            scaled = 0
        }
        let minInt = scaled / 1_000_000
        let minFrac = scaled % 1_000_000
        return (deg, minInt, minFrac)
    }

    static func checksum(for body: String) -> UInt8 {
        var xorValue: UInt8 = 0
        for byte in body.utf8 {
            xorValue ^= byte
        }
        return xorValue
    }

    static func wrapSentence(
        body: String,
        checksumStyle: ChecksumStyle = .lowercase,
        terminator: String = "\r\n"
    ) -> String {
        let cs = checksum(for: body)
        let csFmt = (checksumStyle == .lowercase) ? "%02x" : "%02X"
        let csHex = String(format: csFmt, cs)
        return "$\(body)*\(csHex)\(terminator)"
    }

    static func buildPair(
        latitude: Double,
        longitude: Double,
        altitudeMeters: Double = 35.0,
        speedKnots: Double = 0.0,
        courseDegrees: Double = 0.0,
        satellites: Int = 9,
        hdop: Double = 0.8,
        date: Date = Date(),
        checksumStyle: ChecksumStyle = .lowercase,
        rmcStyle: RMCStyle = .phantomExact,
        terminator: String = "\r\n",
        jitterMeters: Double = 0.0
    ) -> (gga: String, rmc: String) {
        var lat = latitude
        var lon = longitude
        if jitterMeters > 0 {
            let degOffset = jitterMeters / 111_320.0
            lat += Double.random(in: -degOffset...degOffset)
            let lonScale = max(0.1, cos(lat * .pi / 180.0))
            lon += Double.random(in: -(degOffset / lonScale)...(degOffset / lonScale))
        }

        let utcTime = timeFormatter.string(from: date)
        let utcDate = dateFormatter.string(from: date)
        let coords = formatCoordinate(latitude: lat, longitude: lon)

        let altStr = String(format: "%.1f", locale: posixLocale, altitudeMeters)
        let hdopStr = String(format: "%.1f", locale: posixLocale, hdop)
        let ggaBody = "GPGGA,\(utcTime),\(coords.lat),\(coords.lon),1,\(String(format: "%02d", locale: posixLocale, satellites)),\(hdopStr),\(altStr),M,0.0,M,,"

        let rmcBody: String
        switch rmcStyle {
        case .phantomExact:
            let spdInt = Int(max(0, round(speedKnots)))
            let crsInt = Int(max(0, round(courseDegrees))) % 360
            rmcBody = "GPRMC,\(utcTime),A,\(coords.lat),\(coords.lon),\(spdInt),\(crsInt),\(utcDate),0.0,,D"
        case .standardA:
            let spdStr = String(format: "%.1f", locale: posixLocale, max(0.0, speedKnots))
            let crsStr = String(format: "%.1f", locale: posixLocale, max(0.0, courseDegrees).truncatingRemainder(dividingBy: 360.0))
            rmcBody = "GPRMC,\(utcTime),A,\(coords.lat),\(coords.lon),\(spdStr),\(crsStr),\(utcDate),0.0,E,A"
        }

        return (
            gga: wrapSentence(body: ggaBody, checksumStyle: checksumStyle, terminator: terminator),
            rmc: wrapSentence(body: rmcBody, checksumStyle: checksumStyle, terminator: terminator)
        )
    }
}
