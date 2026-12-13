import Foundation
import MacPackShared

struct InstallerRunResult {
    let exitCode: Int
    let summary: String
}

enum InstallerRunner {
    static func run(
        packagePath: String,
        progress: @escaping (InstallerProgressEvent) -> Void
    ) -> InstallerRunResult {
        guard geteuid() == 0 else {
            return InstallerRunResult(
                exitCode: Int(EX_NOPERM),
                summary: "The installer service is not running as root."
            )
        }

        let validatedPath: String
        do {
            validatedPath = try PackagePathValidator.validatedPath(packagePath)
        } catch {
            return InstallerRunResult(
                exitCode: Int(EX_NOINPUT),
                summary: error.localizedDescription
            )
        }

        let installerArguments = ["-verboseR", "-pkg", validatedPath, "-target", "/"]
        let logOffset = InstallLogReader.currentSize()
        let result = invoke(
            executablePath: "/usr/sbin/installer",
            arguments: installerArguments,
            progress: progress
        )
        guard result.exitCode != 0 else { return result }
        guard shouldRetryWithRosetta(result) else {
            return diagnosed(result, logOffset: logOffset)
        }

        // Old Packages.app distributions gate on an Intel-only CPU check that
        // fails when installer runs natively on Apple Silicon; the same package
        // installs cleanly when installer runs as x86_64 under Rosetta.
        progress(InstallerProgressEvent(message: "Retrying under Rosetta…"))
        let retried = invoke(
            executablePath: "/usr/bin/arch",
            arguments: ["-x86_64", "/usr/sbin/installer"] + installerArguments,
            progress: progress
        )
        return retried.exitCode == 0 ? retried : diagnosed(result, logOffset: logOffset)
    }

    /// Replaces Installer's generic "Contact the software manufacturer"
    /// line with the reason the package's own script printed, when it left one.
    private static func diagnosed(
        _ result: InstallerRunResult,
        logOffset: UInt64
    ) -> InstallerRunResult {
        // syslogd appends to install.log asynchronously; give the failure
        // record a moment to land before reading it.
        var excerpt = ""
        for attempt in 0..<4 {
            if attempt > 0 { usleep(400_000) }
            excerpt = InstallLogReader.read(from: logOffset)
            if excerpt.contains("Install Failed:") || excerpt.contains("didFailWithError:") {
                break
            }
        }
        let summary = InstallFailureDiagnosis.summary(
            installerSummary: result.summary,
            installLog: excerpt
        )
        return InstallerRunResult(exitCode: result.exitCode, summary: summary)
    }

    private static func invoke(
        executablePath: String,
        arguments: [String],
        progress: @escaping (InstallerProgressEvent) -> Void
    ) -> InstallerRunResult {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: executablePath)
        process.arguments = arguments
        process.currentDirectoryURL = URL(fileURLWithPath: "/")
        process.standardOutput = output
        process.standardError = output
        process.environment = [
            "LANG": "en_US.UTF-8",
            "LC_ALL": "en_US.UTF-8",
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"
        ]

        do {
            try process.run()
        } catch {
            return InstallerRunResult(
                exitCode: Int(EX_OSERR),
                summary: "Could not start macOS Installer: \(error.localizedDescription)"
            )
        }

        var pending = Data()
        var recentLines: [String] = []

        while true {
            let data = output.fileHandleForReading.availableData
            guard !data.isEmpty else { break }
            pending.append(data)
            consumeLines(
                from: &pending,
                recentLines: &recentLines,
                progress: progress
            )
        }

        if !pending.isEmpty, let tail = String(data: pending, encoding: .utf8) {
            consume(
                line: tail,
                recentLines: &recentLines,
                progress: progress
            )
        }

        process.waitUntilExit()
        let code = Int(process.terminationStatus)
        let fallback = code == 0 ? "Installed" : "macOS Installer exited with status \(code)."
        let summary = recentLines.last(where: { !$0.isEmpty }) ?? fallback
        return InstallerRunResult(exitCode: code, summary: summary)
    }

    private static func shouldRetryWithRosetta(_ result: InstallerRunResult) -> Bool {
        // Rosetta only exists on Apple Silicon, so this also excludes Intel Macs.
        guard FileManager.default.fileExists(
            atPath: "/Library/Apple/usr/share/rosetta/rosetta"
        ) else { return false }

        // Packages.app templates blank the failure message to a single space,
        // leaving a bare "installer: Error -"; other gate failures say the
        // package cannot be installed on this computer.
        if result.summary == "installer: Error -" { return true }
        if result.summary.contains("cannot be installed") { return true }
        return false
    }

    private static func consumeLines(
        from buffer: inout Data,
        recentLines: inout [String],
        progress: (InstallerProgressEvent) -> Void
    ) {
        let newline = Data([0x0A])
        while let range = buffer.range(of: newline) {
            let lineData = buffer[..<range.lowerBound]
            buffer.removeSubrange(...range.lowerBound)
            if let line = String(data: lineData, encoding: .utf8) {
                consume(line: line, recentLines: &recentLines, progress: progress)
            }
        }
    }

    private static func consume(
        line: String,
        recentLines: inout [String],
        progress: (InstallerProgressEvent) -> Void
    ) {
        let clean = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }

        recentLines.append(clean)
        if recentLines.count > 20 {
            recentLines.removeFirst(recentLines.count - 20)
        }

        if let event = InstallerOutputParser.event(from: clean) {
            progress(event)
        }
    }
}

enum InstallLogReader {
    private static let path = "/var/log/install.log"
    private static let maximumBytes: UInt64 = 4 * 1_024 * 1_024

    static func currentSize() -> UInt64 {
        let attributes = try? FileManager.default.attributesOfItem(atPath: path)
        return (attributes?[.size] as? NSNumber)?.uint64Value ?? 0
    }

    /// Reads what was appended since `offset`, or the tail if the log was
    /// rotated meanwhile.
    static func read(from offset: UInt64) -> String {
        guard let handle = FileHandle(forReadingAtPath: path) else { return "" }
        defer { try? handle.close() }
        guard let end = try? handle.seekToEnd() else { return "" }
        var start = offset <= end ? offset : 0
        if end - start > maximumBytes { start = end - maximumBytes }
        do {
            try handle.seek(toOffset: start)
            let data = try handle.readToEnd() ?? Data()
            return String(decoding: data, as: UTF8.self)
        } catch {
            return ""
        }
    }
}
