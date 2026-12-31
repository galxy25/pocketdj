import SwiftUI

// "Report a problem" for the Now Playing screen (docs/design/display-telemetry.md §7).
//
// One plain action. It sends the current comparison and the recent timeline as one incident,
// through the same channel and switch as every other incident: it is sent only from TestFlight or
// debug builds with a key and "Remote telemetry" on. Otherwise it says so plainly and sends nothing.
// No free-text note and no screenshot are collected yet.

@MainActor
enum DisplayReport {
    /// Returns the words the person sees after tapping the action.
    static func send() -> String {
        let remote = DiagRemoteDebug.shared
        guard remote.live else {
            if DiagLog.shared.channelEnabled && !DiagLog.shared.telemetryEnabled {
                return "Not sent. Remote telemetry is off. Turn it on in Settings > Debug to send reports."
            }
            return "Not sent. Reports are sent only from TestFlight builds with Remote telemetry on."
        }
        let snap = DisplayWatch.shared.reportSnapshot()
        let timeline = DisplayTelemetry.shared.timeline.lines(last: 60).joined(separator: " | ")
        IncidentReporter.report(type: .displayReport,
                                context: ["songId": snap.songId, "detail": "user-report",
                                          "comparison": snap.comparison, "timeline": timeline])
        return "Sent. Thanks, this report helps find the bug."
    }
}

/// Shows the words from `DisplayReport.send()` in a plain alert, then clears them.
struct DisplayReportAlert: ViewModifier {
    @Binding var message: String?

    func body(content: Content) -> some View {
        content.alert("Report a problem", isPresented: Binding(
            get: { message != nil },
            set: { if !$0 { message = nil } })) {
            Button("OK") { message = nil }
        } message: {
            Text(message ?? "")
        }
    }
}

extension View {
    func displayReportAlert(_ message: Binding<String?>) -> some View {
        modifier(DisplayReportAlert(message: message))
    }
}
