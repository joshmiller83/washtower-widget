import Foundation

/// One Bluetooth advertisement from a Govee H5198 meat thermometer, decoded.
///
/// The base doesn't fit every probe in one advertisement: it sends them a group at a
/// time and says which group in a byte of the payload. Nothing here assumes how many
/// groups there are, how many probes a group holds, or that every slot has a probe in
/// it: the count comes from the packet's length, and an empty slot decodes to no reading.
///
/// Layout after the two company-id bytes (worked out by the Home Assistant govee-ble
/// project, checked against a real unit):
///
///     0-5   header (not understood; not needed)
///     6     group: low six bits count from 1, the high bits are flags
///     7     not understood
///     8…    six bytes per probe: reading, high alarm, low alarm,
///           each a big-endian signed 16-bit count of 0.01 °C; negative means "none"
struct ProbePacket: Equatable, Sendable {
    struct Reading: Equatable, Sendable {
        /// 1-based, as printed on the base.
        var probe: Int
        /// °F. Nil when no probe is plugged into this socket.
        var temperature: Double?
        /// The high alarm, which is the "target" in the Govee app. °F.
        var target: Double?
    }

    static let headerBytes = 8
    static let bytesPerProbe = 6
    static let serviceUUID = "9851"

    var group: Int
    var readings: [Reading]

    /// `manufacturerData` is the advertisement's manufacturer field, company id included.
    init?(manufacturerData: Data) {
        let payload = Data(manufacturerData.dropFirst(2))
        let slots = (payload.count - Self.headerBytes) / Self.bytesPerProbe
        guard slots >= 1 else { return nil }
        let group = Int(payload[6] & 0x3F)
        guard group >= 1 else { return nil }
        self.group = group
        readings = (0..<slots).map { slot in
            let offset = Self.headerBytes + slot * Self.bytesPerProbe
            return Reading(
                probe: (group - 1) * slots + slot + 1,
                temperature: Self.fahrenheit(payload, at: offset),
                target: Self.fahrenheit(payload, at: offset + 2)
            )
        }
    }

    /// Hundredths of a degree Celsius to °F. Negative is the base's "nothing here";
    /// anything past 400 °C is no reading either.
    private static func fahrenheit(_ payload: Data, at offset: Int) -> Double? {
        let raw = Int16(bitPattern: UInt16(payload[offset]) << 8 | UInt16(payload[offset + 1]))
        guard raw >= 0, raw < 30000 else { return nil }
        return Double(raw) / 100 * 9 / 5 + 32
    }
}

extension Data {
    /// Bytes from a hex string, or nil if it isn't one.
    init?(hex: String) {
        let digits = Array(hex.utf8)
        guard digits.count % 2 == 0 else { return nil }
        var bytes = [UInt8]()
        bytes.reserveCapacity(digits.count / 2)
        for index in stride(from: 0, to: digits.count, by: 2) {
            guard let byte = UInt8(String(decoding: digits[index...index + 1], as: UTF8.self), radix: 16) else { return nil }
            bytes.append(byte)
        }
        self.init(bytes)
    }
}
