import Darwin
import Foundation
import MacPackShared

private var failures: [String] = []

private func check(_ condition: @autoclosure () -> Bool, _ name: String) {
    if condition() {
        print("✓ \(name)")
    } else {
        failures.append(name)
        print("✗ \(name)")
    }
}

check(
    InstallerOutputParser.event(from: "installer:%42.500000")
        == InstallerProgressEvent(percent: 0.425),
    "parses installer percentage"
)
check(
    InstallerOutputParser.event(from: "installer:%120")
        == InstallerProgressEvent(percent: 1),
    "clamps installer percentage"
)
check(
    InstallerOutputParser.event(from: "installer:PHASE:Preparing the disk…")
        == InstallerProgressEvent(message: "Preparing the disk…"),
    "parses installer phase"
)
check(
    InstallerOutputParser.event(from: "installer: Package name is Example") == nil,
    "ignores ordinary verbose output"
)

let hookManifestJSON = #"""
{
  "schemaVersion": 1,
  "hooks": [
    {
      "id": "vst-cleanup",
      "displayName": "VST cleanup",
      "progressMessage": "Cleaning plug-in duplicates…",
      "phase": "afterSuccessfulInstall",
      "runner": "python3",
      "entrypoint": "VSTCleanup/macpack_hook.py",
      "timeoutSeconds": 900
    }
  ]
}
"""#.data(using: .utf8)!

do {
    let manifest = try JSONDecoder().decode(
        PostInstallHookManifest.self,
        from: hookManifestJSON
    )
    check(
        manifest.hooks.first?.phase == .afterSuccessfulInstall,
        "decodes a built-in post-install hook manifest"
    )
    check(
        manifest.hooks.first?.runner == .python3,
        "decodes the allowlisted Python hook runner"
    )
} catch {
    failures.append("decodes a built-in post-install hook manifest")
    print("✗ decodes a built-in post-install hook manifest: \(error)")
}

check(
    PostInstallHookOutput.summary(
        displayName: "VST cleanup",
        output: "Moved 12 plugin(s) (1.3 GB)\n"
    ) == "VST cleanup: moved 12 plugin(s) (1.3 GB)",
    "summarizes moved plug-ins"
)
check(
    PostInstallHookOutput.summary(
        displayName: "VST cleanup",
        output: "Nothing to clean. No duplicate formats found.\n"
    ) == "VST cleanup: nothing to clean",
    "summarizes an empty cleanup"
)
check(
    PostInstallHookOutput.summary(
        displayName: "VST cleanup",
        output: """
        Moved 2 plugin(s) (151.6 MB)
        MacPack fresh-install VST3 cleanup: moved 1 plugin(s) (25.0 MB)
        """
    ) == "VST cleanup: moved 2 plugin(s) (151.6 MB); new VST3 twins: moved 1 plugin(s) (25.0 MB)",
    "combines canonical and fresh-install cleanup summaries"
)
check(
    PostInstallHookOutput.failureSummary(
        displayName: "VST cleanup",
        output: "MacPack hook stage failed: duplicate cleanup (OSError: boom)\nTraceback…\n",
        logPath: "/Library/Logs/MacPack/vst-cleanup.log"
    ) == "VST cleanup warning: duplicate cleanup (OSError: boom) failed (see /Library/Logs/MacPack/vst-cleanup.log)",
    "names the failed hook stage"
)
check(
    PostInstallHookOutput.failureSummary(
        displayName: "VST cleanup",
        output: "Traceback…\n",
        logPath: "/x.log"
    ) == "VST cleanup warning: failed (see /x.log)",
    "falls back to a generic hook failure summary"
)

// Real install.log excerpt from a Pianoteq plug-in package refused by its
// preinstall while Ableton Live was running. An earlier script's noise must
// not be reported as the reason.
let pianoteqLog = """
2026-10-28 19:20:39+01 paper package_script_service[51038]: PackageKit: Executing script "preinstall" in /tmp/PKInstallSandbox.E2JDky/Scripts/com.orpheus.pianoteq.vst3.abc
2026-10-28 19:20:39+01 paper package_script_service[51038]: ./preinstall: xattr: No such file: /Library/Audio/Plug-Ins/VST3/Other.vst3
2026-10-28 19:20:40+01 paper installd[1094]: PackageKit (package_script_service): Preparing to execute script "./preinstall" in /private/tmp/PKInstallSandbox.E2JDky/Scripts/com.orpheus.pianoteq.au.jZR2qD
2026-10-28 19:20:40+01 paper package_script_service[51038]: PackageKit: Executing script "preinstall" in /tmp/PKInstallSandbox.E2JDky/Scripts/com.orpheus.pianoteq.au.jZR2qD
2026-10-28 19:20:41+01 paper package_script_service[51038]: ./preinstall: + set -e
2026-10-28 19:20:41+01 paper package_script_service[51038]: ./preinstall: Pianoteq installer: Close audio hosts and AU hosting services before installing or restoring.
2026-10-28 19:20:41+01 paper package_script_service[51038]: Responsibility set back to self.
2026-10-28 19:20:42+01 paper installd[1094]: PackageKit: Install Failed: Error Domain=PKInstallErrorDomain Code=112 "An error occurred while running scripts from the package “Install Plugins.pkg”." UserInfo={NSFilePath=./preinstall, NSURL=file:///x/Install%20Plugins.pkg#Pianoteq-AU.pkg, PKInstallPackageIdentifier=com.orpheus.pianoteq.au} {
	    NSFilePath = "./preinstall";
	}
2026-10-28 19:20:42+01 paper installer[74909]: Install failed: The Installer encountered an error that caused the installation to fail. Contact the software manufacturer for assistance.
"""
let genericInstallerLine = "installer: The install failed. (The Installer encountered an error that caused the installation to fail. Contact the software manufacturer for assistance. An error occurred while running scripts from the package “Install Plugins.pkg”.)"
check(
    InstallFailureDiagnosis.scriptFailure(inInstallLog: pianoteqLog)
        == InstallFailureDiagnosis.ScriptFailure(
            script: "preinstall",
            messages: ["Pianoteq installer: Close audio hosts and AU hosting services before installing or restoring."]
        ),
    "extracts the failing package script and its own message"
)
let pianoteqSummary = InstallFailureDiagnosis.summary(
    installerSummary: genericInstallerLine,
    installLog: pianoteqLog
)
check(
    pianoteqSummary
        == "preinstall script refused: Pianoteq installer: Close audio hosts and AU hosting services before installing or restoring.",
    "replaces Installer's generic failure with the package's reason"
)
check(
    InstallFailureDiagnosis.isBlockedByRunningSoftware(pianoteqSummary),
    "recognises a package blocked by running audio hosts"
)
check(
    InstallFailureDiagnosis.summary(
        installerSummary: "installer: Error -",
        installLog: "2026-10-28 paper installer[1]: Install failed: something\n"
    ) == "installer: Error -",
    "keeps Installer's summary when no package script failed"
)
for blocked in [
    "Please quit Logic Pro before continuing.",
    "Ableton Live is currently running.",
    "Close all DAWs first"
] {
    check(InstallFailureDiagnosis.isBlockedByRunningSoftware(blocked), "blocked: \(blocked)")
}
for unrelated in [
    "installer: Error -",
    "There is not enough space on the disk.",
    "This package is incompatible with this version of macOS."
] {
    check(!InstallFailureDiagnosis.isBlockedByRunningSoftware(unrelated), "not blocked: \(unrelated)")
}
check(
    ["Live", "Logic Pro X", "REAPER", "Cubase 13", "Bitwig Studio", "Pro Tools"]
        .allSatisfy { AudioHostCatalog.isAudioHost(executableName: $0) },
    "recognises common audio hosts"
)
check(
    !["Lively", "Safari", "Liveness", "AUHostingService"]
        .contains { AudioHostCatalog.isAudioHost(executableName: $0) },
    "does not treat unrelated processes as audio hosts"
)
check(
    AudioHostCatalog.isAUHostingService(executableName: "AUHostingServiceXPC_arrow"),
    "recognises AU hosting services"
)

let primaryHUDOrigin = HUDScreenPlacement.origin(
    visibleFrame: CGRect(x: 0, y: 0, width: 1_880, height: 1_050),
    windowSize: CGSize(width: 218, height: 40),
    margin: 10
)
check(
    primaryHUDOrigin == CGPoint(x: 1_652, y: 1_000),
    "keeps the HUD inside a visible frame reduced by the Dock"
)

let leftScreenFrame = CGRect(x: -1_920, y: -120, width: 1_920, height: 1_080)
let leftHUDOrigin = HUDScreenPlacement.origin(
    visibleFrame: leftScreenFrame,
    windowSize: CGSize(width: 218, height: 40),
    margin: 10
)
check(
    leftHUDOrigin.x >= leftScreenFrame.minX
        && leftHUDOrigin.x + 218 <= leftScreenFrame.maxX
        && leftHUDOrigin.y >= leftScreenFrame.minY
        && leftHUDOrigin.y + 40 <= leftScreenFrame.maxY,
    "clamps the HUD on a negative-coordinate secondary display"
)
check(
    OpenPackagePath.root(
        from: "/Users/producer/Ümlaut.pkg/Contents/distribution",
        fileExists: { $0 == "/Users/producer/Ümlaut.pkg" }
    ) == "/Users/producer/Ümlaut.pkg",
    "finds the outer package from an open file descriptor"
)
check(
    OpenPackagePath.root(
        from: "/Users/producer/session.wav",
        fileExists: { _ in true }
    ) == nil,
    "ignores non-package file descriptors"
)

let packageURL = FileManager.default.temporaryDirectory
    .appendingPathComponent("macpack-self-test-\(UUID().uuidString).pkg")
do {
    try Data().write(to: packageURL)
    defer { try? FileManager.default.removeItem(at: packageURL) }
    let validatedPath = try PackagePathValidator.validatedPath(packageURL.path)
    check(
        validatedPath == packageURL.path,
        "accepts an existing flat package"
    )
} catch {
    failures.append("accepts an existing flat package")
    print("✗ accepts an existing flat package: \(error)")
}

do {
    _ = try PackagePathValidator.validatedPath("Example.pkg")
    check(false, "rejects a relative path")
} catch {
    check(
        error as? PackagePathValidator.ValidationError == .notAbsolute,
        "rejects a relative path"
    )
}

let zipURL = FileManager.default.temporaryDirectory
    .appendingPathComponent("macpack-self-test-\(UUID().uuidString).zip")
do {
    try Data().write(to: zipURL)
    defer { try? FileManager.default.removeItem(at: zipURL) }
    do {
        _ = try PackagePathValidator.validatedPath(zipURL.path)
        check(false, "rejects an unsupported extension")
    } catch {
        check(
            error as? PackagePathValidator.ValidationError == .unsupportedExtension,
            "rejects an unsupported extension"
        )
    }
} catch {
    failures.append("rejects an unsupported extension")
    print("✗ prepares unsupported-extension fixture: \(error)")
}

check(
    PackageOrigin.isInsideForeignAppContainer(
        "/Users/xc/Library/Containers/cc.ffitch.shottr/Data/Library/Application Support/Shottr-1.9.2.pkg",
        homeDirectory: "/Users/xc"
    ),
    "defers packages inside another app's sandbox container"
)
check(
    PackageOrigin.isInsideForeignAppContainer(
        "/Users/xc/Library/Group Containers/group.com.example.shared/Update.pkg",
        homeDirectory: "/Users/xc"
    ),
    "defers packages inside group containers"
)
check(
    !PackageOrigin.isInsideForeignAppContainer(
        "/Users/xc/Downloads/Example.pkg",
        homeDirectory: "/Users/xc"
    ),
    "still intercepts packages in ordinary folders"
)
check(
    !PackageOrigin.isInsideForeignAppContainer(
        "/Users/xc/Library/Containers.plist.pkg",
        homeDirectory: "/Users/xc"
    ),
    "does not match container-like names outside container directories"
)
check(
    PackageOrigin.isInsideForeignAppContainer(
        "/Users/xc/Library/Containers/com.example.app/Data/Update.pkg",
        homeDirectory: "/Users/xc/"
    ),
    "accepts a home directory with a trailing slash"
)

if failures.isEmpty {
    print("All MacPack self-tests passed.")
    exit(EXIT_SUCCESS)
}

print("\(failures.count) self-test(s) failed: \(failures.joined(separator: ", "))")
exit(EXIT_FAILURE)
