import Foundation

enum AGYStartupPolicy {
    static let workspaceFallbackError = "上次选择的项目目录暂不可用，已返回工作区。"

    static func accountProfile(url: URL, accountProfile: String?) -> String {
        url.absoluteString + "#" + (accountProfile ?? "legacy")
    }

    static func validate(status: AGYStatus, available: AGYModels) throws {
        guard status.version == 1, !available.models.isEmpty else {
            throw AGYError.message("服务器协议不兼容或没有可用模型")
        }
    }

    static func candidateActivitySessionID(
        url: URL,
        savedScope: String
    ) -> String? {
        guard !savedScope.isEmpty else { return nil }
        return AGYActivityPolicy.session(from: url, scope: savedScope)
    }

    static func speculativeSessionID(
        url: URL,
        savedProfile: String?,
        pendingSessionID: String?,
        targetSessionID: String?,
        selectedSessionID: String?,
        resumeSessionID: () -> String?
    ) -> String? {
        guard let savedProfile,
              !savedProfile.isEmpty,
              savedProfile.hasPrefix(url.absoluteString + "#") else {
            return nil
        }
        return pendingSessionID ?? targetSessionID ?? selectedSessionID ?? resumeSessionID()
    }

    static func resolvedResumeSessionID(
        profileChanged: Bool,
        pendingSessionID: String?,
        targetSessionID: String?,
        selectedSessionID: String?,
        resumeSessionID: () -> String?
    ) -> String? {
        if let pendingSessionID {
            return pendingSessionID
        }
        if !profileChanged, let targetSessionID {
            return targetSessionID
        }
        return selectedSessionID ?? resumeSessionID()
    }
}
