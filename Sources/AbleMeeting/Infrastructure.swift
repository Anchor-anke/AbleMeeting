import AVFoundation
import Foundation
import LocalAuthentication
import Security

final class MeetingStore {
    private let fileManager: FileManager
    private let rootURL: URL
    private let audioDirectoryURL: URL
    private let meetingsDirectoryURL: URL

    init(fileManager: FileManager = .default, rootURL: URL? = nil) {
        self.fileManager = fileManager
        if let rootURL {
            self.rootURL = rootURL
        } else {
            let applicationSupport = fileManager.urls(
                for: .applicationSupportDirectory,
                in: .userDomainMask
            ).first ?? fileManager.homeDirectoryForCurrentUser
            self.rootURL = applicationSupport.appendingPathComponent(
                "AbleMeeting",
                isDirectory: true
            )
        }
        audioDirectoryURL = self.rootURL.appendingPathComponent("Audio", isDirectory: true)
        meetingsDirectoryURL = self.rootURL.appendingPathComponent("Meetings", isDirectory: true)

        try? ensureDirectories()
    }

    var storageURL: URL {
        rootURL
    }

    func audioURL(for meetingID: UUID) -> URL {
        audioDirectoryURL.appendingPathComponent("\(meetingID.uuidString).m4a")
    }

    func loadMeetings() -> [MeetingRecord] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        guard let urls = try? fileManager.contentsOfDirectory(
            at: meetingsDirectoryURL,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        return urls
            .filter { $0.pathExtension == "json" }
            .compactMap { url in
                guard let data = try? Data(contentsOf: url) else {
                    return nil
                }
                return try? decoder.decode(MeetingRecord.self, from: data)
            }
            .sorted { $0.startedAt > $1.startedAt }
    }

    func save(_ meeting: MeetingRecord) throws {
        try ensureDirectories()
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(meeting)
        let url = meetingsDirectoryURL.appendingPathComponent("\(meeting.id.uuidString).json")
        try data.write(to: url, options: [.atomic])
    }

    func delete(_ meeting: MeetingRecord) throws {
        let metadataURL = meetingsDirectoryURL.appendingPathComponent("\(meeting.id.uuidString).json")
        let audioURL = audioURL(for: meeting.id)
        if fileManager.fileExists(atPath: metadataURL.path) {
            try fileManager.removeItem(at: metadataURL)
        }
        if fileManager.fileExists(atPath: audioURL.path) {
            try fileManager.removeItem(at: audioURL)
        }
    }

    private func ensureDirectories() throws {
        try fileManager.createDirectory(
            at: rootURL,
            withIntermediateDirectories: true,
            attributes: nil
        )
        try fileManager.createDirectory(
            at: audioDirectoryURL,
            withIntermediateDirectories: true,
            attributes: nil
        )
        try fileManager.createDirectory(
            at: meetingsDirectoryURL,
            withIntermediateDirectories: true,
            attributes: nil
        )
    }
}

final class LocalAPIKeyStore {
    private let fileManager: FileManager
    private let rootURL: URL
    private let fileURL: URL

    init(fileManager: FileManager = .default, rootURL: URL? = nil) {
        self.fileManager = fileManager
        if let rootURL {
            self.rootURL = rootURL
        } else {
            let applicationSupport = fileManager.urls(
                for: .applicationSupportDirectory,
                in: .userDomainMask
            ).first ?? fileManager.homeDirectoryForCurrentUser
            self.rootURL = applicationSupport.appendingPathComponent(
                "AbleMeeting",
                isDirectory: true
            )
        }
        fileURL = self.rootURL.appendingPathComponent("credentials.json")
    }

    func read() -> String? {
        guard
            let data = try? Data(contentsOf: fileURL),
            let credentials = try? JSONDecoder().decode(Credentials.self, from: data)
        else {
            return nil
        }
        let value = credentials.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    func save(_ value: String) throws {
        try fileManager.createDirectory(
            at: rootURL,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try fileManager.setAttributes(
            [.posixPermissions: 0o700],
            ofItemAtPath: rootURL.path
        )
        let data = try JSONEncoder().encode(Credentials(apiKey: value))
        try data.write(to: fileURL, options: [.atomic])
        try fileManager.setAttributes(
            [.posixPermissions: 0o600],
            ofItemAtPath: fileURL.path
        )
    }

    func delete() {
        try? fileManager.removeItem(at: fileURL)
    }

    private struct Credentials: Codable {
        let apiKey: String
    }
}

enum MicrophonePermission {
    static func request() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return true
        case .denied, .restricted:
            return false
        case .notDetermined:
            return await withCheckedContinuation { continuation in
                AVCaptureDevice.requestAccess(for: .audio) { granted in
                    continuation.resume(returning: granted)
                }
            }
        @unknown default:
            return false
        }
    }
}

enum KeychainError: LocalizedError {
    case saveFailed(OSStatus)

    var errorDescription: String? {
        switch self {
        case let .saveFailed(status):
            return "无法保存 API Key（Keychain 错误 \(status)）。"
        }
    }
}

final class KeychainStore {
    private let service: String
    private let account = "openai-api-key"

    init(service: String = "com.ablemeeting.app") {
        self.service = service
    }

    var hasValue: Bool {
        read() != nil
    }

    func read() -> String? {
        let authenticationContext = LAContext()
        authenticationContext.interactionNotAllowed = true
        let query = baseQuery.merging([
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecUseAuthenticationContext as String: authenticationContext
        ]) { _, new in new }

        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    func save(_ value: String) throws {
        let data = Data(value.utf8)
        let query = baseQuery.merging([
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock
        ]) { _, new in new } as CFDictionary

        let deleteStatus = SecItemDelete(baseQuery as CFDictionary)
        guard deleteStatus == errSecSuccess || deleteStatus == errSecItemNotFound else {
            throw KeychainError.saveFailed(deleteStatus)
        }

        let addStatus = SecItemAdd(query, nil)
        guard addStatus == errSecSuccess else {
            throw KeychainError.saveFailed(addStatus)
        }
    }

    func delete() {
        SecItemDelete(baseQuery as CFDictionary)
    }

    private var baseQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
    }
}
