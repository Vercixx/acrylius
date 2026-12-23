import Foundation

enum CodexProgress: String, Codable, Hashable, Sendable {
    case working, question, approval, completed, failed, interrupted

    var finished: Bool {
        switch self {
        case .working, .question, .approval: false
        case .completed, .failed, .interrupted: true
        }
    }
}

#if canImport(ActivityKit)
import ActivityKit

struct CodexActivity: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        let progress: CodexProgress
        let updated: Date
    }
}

extension CodexProgress {
    var label: String {
        switch self {
        case .working: String(localized: "Working")
        case .question: String(localized: "Awaiting input")
        case .approval: String(localized: "Awaiting approval")
        case .completed: String(localized: "Reply ready")
        case .failed: String(localized: "Failed")
        case .interrupted: String(localized: "Interrupted")
        }
    }
}
#endif
