import Foundation

/// Turns macOS Installer's generic failure ("The Installer encountered an
/// error…") into the reason the package itself gave. `installer -verboseR`
/// never prints package-script output; PackageKit records it only in
/// /var/log/install.log via `package_script_service`.
public enum InstallFailureDiagnosis {
    public struct ScriptFailure: Equatable, Sendable {
        public let script: String
        public let messages: [String]

        public init(script: String, messages: [String]) {
            self.script = script
            self.messages = messages
        }
    }

    /// Finds the script that failed in an install.log excerpt and the lines it
    /// printed during its final run.
    public static func scriptFailure(inInstallLog log: String) -> ScriptFailure? {
        var currentScript: String?
        var currentMessages: [String] = []
        var failedScript: String?
        var failedMessages: [String] = []

        for rawLine in log.split(whereSeparator: \.isNewline) {
            let line = String(rawLine)

            if line.contains("package_script_service["),
               let script = firstCapture(in: line, pattern: #"PackageKit: Executing script "\.?/?([^"]+)""#) {
                currentScript = script
                currentMessages = []
                continue
            }

            if line.contains("package_script_service["),
               let message = firstCapture(in: line, pattern: #"package_script_service\[\d+\]: \./[^:]+: (.*)$"#) {
                let clean = message.trimmingCharacters(in: .whitespacesAndNewlines)
                // `set -x` traces and blank lines are not reasons.
                guard !clean.isEmpty, !clean.hasPrefix("+ "), clean != "+" else { continue }
                if currentMessages.last != clean { currentMessages.append(clean) }
                continue
            }

            if line.contains("Install Failed:") || line.contains("didFailWithError:") {
                guard let script = firstCapture(in: line, pattern: #"NSFilePath=\.?/?([^,}\s]+)"#) else {
                    continue
                }
                failedScript = script
                failedMessages = (currentScript.map { $0 == script } ?? true) ? currentMessages : []
            }
        }

        guard let failedScript else { return nil }
        return ScriptFailure(script: failedScript, messages: failedMessages)
    }

    /// The user-facing failure summary: the package's own words when it gave
    /// any, otherwise the installer's last line.
    public static func summary(installerSummary: String, installLog: String) -> String {
        guard let failure = scriptFailure(inInstallLog: installLog) else {
            return installerSummary
        }
        let reason = failure.messages.last(where: isBlockedByRunningSoftware)
            ?? failure.messages.last
        guard let reason else {
            return "The package's \(failure.script) script failed without a message. \(installerSummary)"
        }
        return "\(failure.script) script refused: \(reason)"
    }

    /// True when a package refused to install because some app or service is
    /// still running (DAWs, AU hosting services, the app being updated).
    public static func isBlockedByRunningSoftware(_ message: String) -> Bool {
        let patterns = [
            #"\b(close|quit|exit|shut down)\b.{0,80}\b(before|first|running|open|hosts?|daws?|applications?|apps?|services?)\b"#,
            #"\b(is|are) (currently |still )?(running|open)\b"#,
            #"\bplease (close|quit)\b"#
        ]
        return patterns.contains {
            message.range(of: $0, options: [.regularExpression, .caseInsensitive]) != nil
        }
    }

    private static func firstCapture(in line: String, pattern: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(
                in: line,
                range: NSRange(line.startIndex..., in: line)
              ),
              match.numberOfRanges > 1,
              let range = Range(match.range(at: 1), in: line) else { return nil }
        return String(line[range])
    }
}

/// Audio hosts that plug-in installers commonly refuse to run alongside.
/// Matched against a process's executable name, like `ps -axo comm`.
public enum AudioHostCatalog {
    private static let hostPattern =
        #"^(Pro Tools|Logic Pro( X)?|MainStage( \d+)?|GarageBand|REAPER|Live|Cubase( \d+)?|Nuendo( \d+)?|Studio One( \d+)?|FL Studio( \d+)?|Bitwig Studio|Reason( \d+)?|Waveform( \d+)?|Ardour\d*|Digital Performer( \d+)?|Audition)$"#

    public static func isAudioHost(executableName: String) -> Bool {
        executableName.range(of: hostPattern, options: .regularExpression) != nil
    }

    /// Apple's out-of-process AU host (`AUHostingService`,
    /// `AUHostingServiceXPC_arrow`, …). It can outlive the DAW that spawned it.
    public static func isAUHostingService(executableName: String) -> Bool {
        executableName.hasPrefix("AUHostingService")
    }
}
