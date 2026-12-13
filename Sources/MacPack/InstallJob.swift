import Foundation

enum InstallJobStatus: String, Codable, CaseIterable {
    case staging
    case waiting
    case queued
    case installing
    case postProcessing
    case installed
    case failed
    /// The package refused to install while an audio host or other app is
    /// running. Retried automatically once the blocking apps quit.
    case blocked
    /// The user chose to finish this package manually in Installer.app.
    case handedOff
    case cancelled

    var label: String {
        switch self {
        case .staging: return "Staging"
        case .waiting: return "Waiting"
        case .queued: return "Queued"
        case .installing: return "Installing"
        case .postProcessing: return "Cleaning up"
        case .installed: return "Installed"
        case .failed: return "Failed"
        case .blocked: return "Waiting for apps"
        case .handedOff: return "In Installer"
        case .cancelled: return "Cancelled"
        }
    }

    var isPending: Bool {
        self == .staging
            || self == .waiting
            || self == .queued
            || self == .installing
            || self == .postProcessing
    }

    var isFinished: Bool {
        self == .installed || self == .failed || self == .cancelled
            || self == .handedOff
    }

    /// Jobs whose staged copy must survive a relaunch.
    var keepsStagedCopy: Bool {
        isPending || self == .failed || self == .blocked
    }
}

struct InstallJob: Codable, Identifiable, Equatable {
    let id: UUID
    var path: String
    let sourcePath: String?
    let fileName: String
    let createdAt: Date
    var status: InstallJobStatus
    var progress: Double?
    var message: String

    init(path: String, status: InstallJobStatus) {
        id = UUID()
        self.path = path
        sourcePath = path
        fileName = URL(fileURLWithPath: path).lastPathComponent
        createdAt = Date()
        self.status = status
        progress = nil
        message = status.label
    }
}
