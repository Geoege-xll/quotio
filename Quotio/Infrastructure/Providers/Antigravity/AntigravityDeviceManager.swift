//
//  AntigravityDeviceManager.swift
//  Quotio
//
//  Manages device fingerprint profiles for Antigravity IDE account switching.
//  Each account gets a unique device profile written to storage.json to prevent
//  session conflicts when switching between accounts.
//

import Foundation

actor AntigravityDeviceManager {
    
    // MARK: - Types
    
    struct DeviceProfile: Codable, Sendable {
        let machineId: String
        let macMachineId: String
        let devDeviceId: String
        let sqmId: String
    }
    
    // MARK: - Paths
    
    private static let profileStorageDir = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".quotio/antigravity-profiles")
    
    // MARK: - Profile Generation
    
    static func generateProfile() -> DeviceProfile {
        DeviceProfile(
            machineId: "auth0|user_\(randomHex(length: 32))",
            macMachineId: generateUUIDv4Style(),
            devDeviceId: UUID().uuidString.lowercased(),
            sqmId: "{\(UUID().uuidString.uppercased())}"
        )
    }
    
    private static func randomHex(length: Int) -> String {
        let chars = "0123456789abcdef"
        return String((0..<length).map { _ in chars.randomElement()! })
    }
    
    private static func generateUUIDv4Style() -> String {
        // xxxxxxxx-xxxx-4xxx-yxxx-xxxxxxxxxxxx (y in 8..b)
        let hex = "0123456789abcdef"
        var result = ""
        for ch in "xxxxxxxx-xxxx-4xxx-yxxx-xxxxxxxxxxxx" {
            switch ch {
            case "-", "4":
                result.append(ch)
            case "y":
                let yChars = ["8", "9", "a", "b"]
                result.append(yChars.randomElement()!)
            default:
                result.append(hex.randomElement()!)
            }
        }
        return result
    }
    
    // MARK: - Profile Persistence (per-account)
    
    func loadOrCreateProfile(forEmail email: String) -> DeviceProfile {
        if let existing = loadProfile(forEmail: email) {
            return existing
        }
        let profile = Self.generateProfile()
        saveProfile(profile, forEmail: email)
        return profile
    }
    
    private func profilePath(forEmail email: String) -> URL {
        let sanitized = email.replacingOccurrences(of: "@", with: "_at_")
            .replacingOccurrences(of: ".", with: "_")
        return Self.profileStorageDir.appendingPathComponent("\(sanitized).json")
    }
    
    private func loadProfile(forEmail email: String) -> DeviceProfile? {
        let path = profilePath(forEmail: email)
        guard let data = try? Data(contentsOf: path) else { return nil }
        return try? JSONDecoder().decode(DeviceProfile.self, from: data)
    }
    
    private func saveProfile(_ profile: DeviceProfile, forEmail email: String) {
        let dir = Self.profileStorageDir
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        
        let path = profilePath(forEmail: email)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .prettyPrinted
        guard let data = try? encoder.encode(profile) else { return }
        try? data.write(to: path)
    }
    
    // MARK: - Storage.json Write
    
    /// 凭据目录中可能还有其他 IDE 状态，原始字节只保留到本次切换结束，不额外落盘。
    nonisolated struct StorageChange: Sendable {
        fileprivate let file: URL
        fileprivate let original: Data
        fileprivate let written: Data
    }

    func writeProfileToStorage(_ profile: DeviceProfile, at file: URL) throws -> StorageChange? {
        // 新安装的 IDE 可能尚未生成该文件，沿用只同步数据库的行为。
        // 只有确实不存在时才跳过，权限、格式错误或符号链接不能按空配置覆盖。
        let attributes: [FileAttributeKey: Any]
        do {
            attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        } catch CocoaError.fileReadNoSuchFile {
            return nil
        }
        guard attributes[.type] as? FileAttributeType == .typeRegular else {
            throw CocoaError(.fileReadUnsupportedScheme)
        }
        let original = try Data(contentsOf: file)
        guard var json = try JSONSerialization.jsonObject(with: original) as? [String: Any],
              json["telemetry"] == nil || json["telemetry"] is [String: Any] else {
            throw CocoaError(.fileReadCorruptFile)
        }

        // Nested telemetry object
        var telemetry = (json["telemetry"] as? [String: Any]) ?? [:]
        telemetry["machineId"] = profile.machineId
        telemetry["macMachineId"] = profile.macMachineId
        telemetry["devDeviceId"] = profile.devDeviceId
        telemetry["sqmId"] = profile.sqmId
        json["telemetry"] = telemetry
        
        // Flat telemetry keys (backward compat)
        json["telemetry.machineId"] = profile.machineId
        json["telemetry.macMachineId"] = profile.macMachineId
        json["telemetry.devDeviceId"] = profile.devDeviceId
        json["telemetry.sqmId"] = profile.sqmId
        
        // serviceMachineId at root level (matches devDeviceId)
        json["storage.serviceMachineId"] = profile.devDeviceId
        
        let updatedData = try JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys])
        try Task.checkCancellation()
        guard updatedData != original else { return nil }
        try replaceStorage(file, expected: original, with: updatedData)
        return StorageChange(file: file, original: original, written: updatedData)
    }

    func restoreStorage(_ change: StorageChange) throws {
        // 取消也必须完成恢复。如果 IDE 在此期间已自行改写，不能用旧快照覆盖新内容。
        try replaceStorage(change.file, expected: change.written, with: change.original)
    }

    private func replaceStorage(_ file: URL, expected: Data, with data: Data) throws {
        let manager = FileManager.default
        let temporary = file.appendingPathExtension(UUID().uuidString)
        try Data().write(to: temporary, options: .withoutOverwriting)
        defer { try? manager.removeItem(at: temporary) }
        try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temporary.path)
        try data.write(to: temporary)
        guard try manager.attributesOfItem(atPath: file.path)[.type] as? FileAttributeType == .typeRegular,
              try Data(contentsOf: file) == expected else {
            throw CocoaError(.fileWriteFileExists)
        }
        // 同目录替换，沿用原文件的权限等元数据，不对目标文件直接截断写入。
        _ = try manager.replaceItemAt(file, withItemAt: temporary)
    }
}
