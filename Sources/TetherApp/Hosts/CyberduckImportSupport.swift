import Foundation
import TetherCore
import SSHConfigKit

/// One host ready to be added by the Cyberduck import.
struct CyberduckImportHost {
    let alias: String
    let options: [(String, String)]
    let notes: String
    let initialDirectory: String?
}

enum CyberduckHostImportError: LocalizedError {
    case invalidAlias(String)
    case aliasExists(String)

    var errorDescription: String? {
        switch self {
        case .invalidAlias(let alias):
            "“\(alias)” is not a valid host name. Use a name without spaces, quotes or #."
        case .aliasExists(let alias):
            "A host named “\(alias)” already exists. Choose another name and try again."
        }
    }
}

extension AppModel {
    /// Adds all imported hosts to the SSH config in one write, after checking every alias first.
    @discardableResult
    func importCyberduckHosts(_ hosts: [CyberduckImportHost], rootID: String? = nil) throws -> Int {
        guard !hosts.isEmpty else { return 0 }
        let existing = Set(config.aliases)
        var incoming = Set<String>()
        for host in hosts {
            guard SSHConfigDocument.isValidAlias(host.alias) else {
                throw CyberduckHostImportError.invalidAlias(host.alias)
            }
            guard !existing.contains(host.alias), !incoming.contains(host.alias) else {
                throw CyberduckHostImportError.aliasExists(host.alias)
            }
            incoming.insert(host.alias)
        }
        try editConfig(alias: nil, rootID: rootID) { doc in
            for host in hosts {
                try doc.addHost(host.alias, options: host.options)
            }
        }
        for host in hosts {
            updateMetadata(for: host.alias) { metadata in
                if !host.notes.isEmpty {
                    metadata.notes = metadata.notes.isEmpty ? host.notes : metadata.notes + "\n\n" + host.notes
                }
                if let directory = host.initialDirectory, metadata.lastRemoteDirectory == nil {
                    metadata.lastRemoteDirectory = directory
                }
            }
        }
        return hosts.count
    }
}
