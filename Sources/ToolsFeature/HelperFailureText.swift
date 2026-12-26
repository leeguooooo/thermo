import ThermoKit
import ThermoL10n

/// The CLI wording ("helper unavailable: …  Install it with: thermo helper install") is not for a window.
func helperFailureText(_ error: Error) -> String {
    if case .helperUnavailable? = error as? FanControlError { return tr("Could not connect to the system helper") }
    return error.localizedDescription
}
