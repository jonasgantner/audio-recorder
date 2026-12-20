import Foundation
import ServiceManagement

/// Explicit setup commands use the installed app's own identity, with no helper daemon.
@MainActor enum LoginItemControl {
    static func runIfRequested()->Bool {
        let enable=CommandLine.arguments.contains("--enable-login")
        guard enable || CommandLine.arguments.contains("--login-status") else { return false }
        do {
            let service=SMAppService.mainApp
            if enable,service.status != .enabled { try service.register() }
            let status=service.status
            let name:String
            switch status {
            case .notRegistered:name="notRegistered"
            case .enabled:name="enabled"
            case .requiresApproval:name="requiresApproval"
            case .notFound:name="notFound"
            @unknown default:name="unknown"
            }
            let result:[String:Any]=["app":Bundle.main.bundleURL.path,"launchAtLogin":name]
            let data=try JSONSerialization.data(withJSONObject:result,options:[.sortedKeys])
            FileHandle.standardOutput.write(data);FileHandle.standardOutput.write(Data([10]))
            if enable,status != .enabled { exit(2) }
        } catch {
            FileHandle.standardError.write(Data("Login-item setup failed: \(error.localizedDescription)\n".utf8));exit(1)
        }
        return true
    }
}
