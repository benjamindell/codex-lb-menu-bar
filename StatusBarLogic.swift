import Foundation

enum AccountPauseAction {
    case pause, resume

    init?(status: String) {
        switch status {
        case "paused": self = .resume
        case "active", "rate_limited", "quota_exceeded": self = .pause
        default: return nil
        }
    }

    var title: String { self == .pause ? "Pause account" : "Resume account" }
    var symbol: String { self == .pause ? "pause" : "play" }

    func path(accountID: String) -> String {
        let component = accountID.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? accountID
        return "/api/accounts/\(component)/\(self == .pause ? "pause" : "reactivate")"
    }
}

enum AuthenticationRecoveryAction: Equatable {
    case none
    case useStoredPassword
    case requireLogin
}

func authenticationRecoveryAction(
    authenticated: Bool,
    passwordRequired: Bool,
    hasStoredPassword: Bool,
    automaticRetryAllowed: Bool
) -> AuthenticationRecoveryAction {
    if authenticated { return .none }
    if passwordRequired && hasStoredPassword && automaticRetryAllowed { return .useStoredPassword }
    return .requireLogin
}

func credentialAccount(for serverURL: String) -> String {
    let trimmed = serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
}

enum QuotaTone {
    case healthy, watch, critical
}

func quotaTone(for percent: Double) -> QuotaTone {
    if percent >= 70 { return .healthy }
    if percent >= 30 { return .watch }
    return .critical
}

func roundedPercent(_ value: Double?) -> String {
    guard let value else { return "--" }
    return "\(Int(value.rounded()))%"
}

/// Deliberately avoids calendar dates. The menu is designed to answer “how long?” at a glance.
func relativeReset(_ date: Date?, now: Date = Date()) -> String {
    guard let date else { return "Reset unavailable" }
    let seconds = Int(date.timeIntervalSince(now))
    if seconds <= 0 { return "Reset now" }
    let days = seconds / 86_400
    let hours = (seconds % 86_400) / 3_600
    let minutes = (seconds % 3_600) / 60
    if days > 0 { return hours > 0 ? "Reset in \(days)d \(hours)h" : "Reset in \(days)d" }
    if hours > 0 { return "Reset in \(hours)h \(max(1, minutes))m" }
    return "Reset in \(max(1, minutes))m"
}

func elapsedSince(_ date: Date?, now: Date = Date()) -> String? {
    guard let date else { return nil }
    let seconds = max(0, Int(now.timeIntervalSince(date)))
    let days = seconds / 86_400
    let hours = (seconds % 86_400) / 3_600
    let minutes = (seconds % 3_600) / 60
    if days > 0 { return "\(days)d \(hours)h ago" }
    if hours > 0 { return "\(hours)h \(minutes)m ago" }
    return "\(max(1, minutes))m ago"
}

func warmupLabel(enabled: Bool, attemptCount: Int?) -> String {
    guard enabled else { return "Warm-up off" }
    guard let attemptCount, attemptCount > 0 else { return "Warm-up on" }
    return "Warm-up on (\(attemptCount) \(attemptCount == 1 ? "attempt" : "attempts"))"
}

// Estimate relative weekly allowances using US list prices in units of one Plus plan.
// Codex LB's credit estimates currently give Pro and Pro Max the same capacity.
func weeklyCapacityWeight(for planType: String) -> Double {
    switch planType.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
    case "prolite": return 5
    case "pro": return 10
    case "promax": return 25
    default: return 1
    }
}

func menuBarTitle(weeklyRemaining: Double?) -> String {
    guard let weeklyRemaining else { return "LB" }
    return roundedPercent(weeklyRemaining)
}
