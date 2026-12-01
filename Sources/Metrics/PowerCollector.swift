import Foundation

final class PowerCollector {
    deinit {
        pico_release_smc()
        pico_release_battery_service()
    }

    func readSystemWatts() -> Double? {
        var raw = pico_power_t()
        guard pico_read_system_power(&raw) == 0, raw.available else {
            return nil
        }
        return Double(raw.system_watts)
    }

    func readChargingWatts() -> Double? {
        var raw = pico_charging_power_t()
        guard pico_read_charging_power(&raw) == 0,
              raw.available,
              raw.is_charging,
              raw.charging_watts >= 0.1 else {
            return nil
        }
        return Double(raw.charging_watts)
    }

    func releaseResources() {
        pico_release_smc()
        pico_release_battery_service()
    }
}
