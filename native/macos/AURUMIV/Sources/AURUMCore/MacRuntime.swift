import Foundation

enum MacRuntime: Equatable {
    case rust, hybrid, newHybrid, opera

    static func select(mode: AurumProductMode, root: URL, vault: URL,
                       forceHybrid: Bool, requireRust: Bool) throws -> Self {
        if mode == .opera && !forceHybrid { return .opera }

        let fm = FileManager.default
        func refuse(_ reason: String) -> NSError {
            NSError(domain: "AURUMIV.Vault", code: 1, userInfo: [
                NSLocalizedDescriptionKey: reason + " Startup stopped to protect your identity."
            ])
        }
        func entries(_ dir: URL) throws -> Set<String> {
            Set(try fm.contentsOfDirectory(atPath: dir.path))
        }
        func check(_ url: URL, type: FileAttributeType = .typeRegular) throws {
            let attrs = try fm.attributesOfItem(atPath: url.path)
            guard attrs[.type] as? FileAttributeType == type,
                  type == .typeDirectory || (attrs[.size] as? NSNumber)?.intValue ?? 0 > 0 else {
                throw refuse("Invalid or incomplete vault at \(url.lastPathComponent).")
            }
        }

        let names = try entries(vault)
        guard names.isDisjoint(with: ["vault.sqlite", "client.sqlite", "aurum_client.sqlite3"]) else {
            throw refuse("Legacy database in the active vault.")
        }
        let rust = names.contains("aurum_rust_state.enc")
        let hybrid = !names.isDisjoint(with: ["device", "relay"])
        if hybrid {
            guard !rust else { throw refuse("Both Rust and hybrid vaults are present.") }
            guard forceHybrid || !requireRust else {
                throw refuse("This hybrid vault requires Python. Disable the Rust override.")
            }
            guard names.contains("device") else { throw refuse("Hybrid vault is missing its device.") }
            let device = vault.appendingPathComponent("device")
            try check(device, type: .typeDirectory)
            guard try entries(device).contains("aurum_client.sqlite3") else {
                throw refuse("Hybrid vault is missing its identity database.")
            }
            try check(device.appendingPathComponent("aurum_client.sqlite3"))
            return .hybrid
        }
        if rust {
            guard !forceHybrid else { throw refuse("Disable AURUM_FORCE_HYBRID for this Rust vault.") }
            try check(vault.appendingPathComponent("aurum_rust_state.enc"))
            return .rust
        }

        // Creation is safe only in an empty mode, with no unclaimed pre-mode vault.
        var metadata: Set<String> = [".DS_Store", ".aurum_boot_marker.json"]
        if mode == .opera { metadata.formUnion(["opera_engine", "opera_workspace"]) }
        guard names.isSubset(of: metadata),
              try entries(root).isSubset(of: ["modes", "mode.prefs.json", ".DS_Store", ".aurum_boot_marker.json"]) else {
            throw refuse("Unrecognized or legacy vault data. Check the selected data directory.")
        }
        return forceHybrid ? .newHybrid : .rust
    }
}
