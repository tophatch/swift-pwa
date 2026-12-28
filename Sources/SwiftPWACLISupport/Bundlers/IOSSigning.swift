import Foundation
#if canImport(CryptoKit)
    import CryptoKit
#endif

/// Resolves iOS signing inputs from a `--team` id, so `swift-pwa build
/// --target ios --team <TEAMID>` can fill in the signing identity,
/// provisioning profile, and entitlements that a device build otherwise needs
/// spelled out via `--sign` / `--provisioning-profile` / `--entitlements`.
///
/// It's a **convenience over the existing manual path**, for a developer who
/// already has Xcode-managed signing set up (i.e. an installed profile for the
/// app's bundle id). It does NOT create a profile from nothing — that needs a
/// generated app-target Xcode project, which a SwiftPM package doesn't have.
/// See docs/ios-setup.md.
///
/// The parsing / matching is split into pure functions so it's unit-testable
/// without a real keychain or on-disk profiles.
enum IOSSigning {
    /// A code-signing certificate in the keychain. `codesign` is given the hash:
    /// a renewed or second certificate has the same name as the first, and
    /// `codesign` refuses a name that matches two.
    struct Identity: Equatable, CustomStringConvertible {
        /// The certificate's SHA-1, in hex.
        var hash: String
        var name: String

        var description: String {
            "\"\(name)\" (\(hash.prefix(8))…)"
        }
    }

    /// Signing inputs resolved from a team id. Any field may be `nil` if it
    /// couldn't be resolved; the caller only fills gaps the user didn't pass.
    struct Resolved: Equatable {
        /// Matched on the team id alone. A profile names the certificates that
        /// may sign it, so ``identity(forProfileAt:)`` comes before this.
        var identity: Identity?
        var profile: URL?
        var entitlements: URL?
        /// Profiles that match the app id, team and expiry but don't list the
        /// target device, so they can't be installed on it. Populated only
        /// when a device UDID was supplied; the caller reports them, because
        /// the platform's own failure (`0xe8008012`) can't say which profile
        /// or which device it means.
        var profilesExcludedByDevice: [URL] = []
    }

    /// The outcome of choosing among installed profiles: the one to embed,
    /// plus the ones rejected *only* because they don't cover the target
    /// device. The two travel together because a caller that finds no profile
    /// needs to know whether that means "none installed" or "none for this
    /// device" — those want different advice.
    struct ProfileChoice: Equatable {
        var profile: URL?
        var excludedByDevice: [URL] = []
    }

    // MARK: - Pure logic (unit-tested)

    /// Parse `security find-identity -v -p codesigning` output into
    /// identities. Lines look like:
    /// `  1) ABCD…1234 "Apple Development: you@example.com (TEAMID)"`.
    ///
    /// `-v` still lists a revoked certificate, with the reason after its name
    /// (`(CSSMERR_TP_CERT_REVOKED)`); a line with one is skipped. The reason
    /// can also be missing until macOS has checked, so this isn't enough to
    /// choose between two certificates — the profile is.
    static func parseIdentities(_ output: String) -> [Identity] {
        var result: [Identity] = []
        for line in output.split(separator: "\n") {
            // index) <40-hex> "<name>", and nothing after it
            guard let open = line.firstIndex(of: "\""), line.hasSuffix("\"") else { continue }
            let name = String(line[line.index(after: open) ..< line.index(before: line.endIndex)])
            let prefix = line[line.startIndex ..< open]
                .split(whereSeparator: { $0 == " " || $0 == ")" })
            // prefix is [index, hash]; take the last token that looks like a hash.
            guard let hash = prefix.last.map(String.init), hash.allSatisfy(\.isHexDigit), hash.count >= 16
            else { continue }
            result.append(Identity(hash: hash, name: name))
        }
        return result
    }

    /// Pick the signing identity for `team` — the 10-char id that
    /// appears as `(TEAMID)` in the cert's common name. Prefers an "Apple
    /// Development" identity (the device-development cert) over others.
    static func selectIdentity(team: String, from identities: [Identity]) -> Identity? {
        let matches = identities.filter { $0.name.contains("(\(team))") }
        return matches.first(where: { $0.name.hasPrefix("Apple Development") }) ?? matches.first
    }

    /// The app-id pattern a profile authorizes, with the team prefix stripped:
    /// `<team>.com.example.app` → `com.example.app`, `<team>.*` → `*`.
    static func appIDPattern(team: String, plist: [String: Any]) -> String? {
        guard let ent = plist["Entitlements"] as? [String: Any],
              let appID = ent["application-identifier"] as? String else { return nil }
        let prefix = "\(team)."
        return appID.hasPrefix(prefix) ? String(appID.dropFirst(prefix.count)) : appID
    }

    /// Whether a decoded provisioning-profile plist matches `bundleID` + `team`
    /// and is unexpired as of `now`.
    static func profileMatches(bundleID: String, team: String, plist: [String: Any], now: Date) -> Bool {
        let teams = (plist["TeamIdentifier"] as? [String]) ?? []
        guard teams.contains(team) else { return false }
        if let expiry = plist["ExpirationDate"] as? Date, expiry <= now { return false }
        guard let pattern = appIDPattern(team: team, plist: plist) else { return false }
        if pattern == bundleID { return true }
        if pattern == "*" { return true }
        if pattern.hasSuffix("*") { return bundleID.hasPrefix(String(pattern.dropLast())) }
        return false
    }

    /// The devices a profile authorizes, or `nil` when it lists none — a
    /// distribution profile isn't device-restricted, so "no list" means "any
    /// device", not "no device".
    static func provisionedDevices(from plist: [String: Any]) -> Set<String>? {
        guard let devices = plist["ProvisionedDevices"] as? [String] else { return nil }
        return Set(devices.map { $0.uppercased() })
    }

    /// Whether a profile can be installed on `deviceUDID`. A development
    /// profile lists the devices it was minted for and the OS refuses it on
    /// any other (`0xe8008012`), which is why this has to be checked *before*
    /// a profile is embedded rather than discovered at install time.
    static func profileCovers(deviceUDID: String, plist: [String: Any]) -> Bool {
        guard let devices = provisionedDevices(from: plist) else { return true }
        return devices.contains(deviceUDID.uppercased())
    }

    /// Whether `value` has the shape of a device UDID rather than a device
    /// name. `--device` takes either, and an unlisted value is passed through
    /// verbatim as the udid, so anything keyed on it has to check first — a
    /// name compared against `ProvisionedDevices` would reject every profile.
    /// Both live shapes: 40 hex digits (pre-A12) and `<8 hex>-<16 hex>`.
    static func isDeviceUDID(_ value: String) -> Bool {
        if value.count == 40, value.allSatisfy(\.isHexDigit) { return true }
        let parts = value.split(separator: "-", omittingEmptySubsequences: false)
        return parts.count == 2 && parts[0].count == 8 && parts[1].count == 16
            && parts.allSatisfy { $0.allSatisfy(\.isHexDigit) }
    }

    /// Best matching profile among candidates: an exact (non-wildcard) app-id
    /// match wins over a wildcard, then the latest expiration date. When
    /// `deviceUDID` is known, a profile that doesn't list it is not a
    /// candidate at all — it is current, correctly signed, and still
    /// uninstallable — and is reported separately so the caller can say so.
    static func bestProfile(
        bundleID: String, team: String, deviceUDID: String? = nil,
        candidates: [(url: URL, plist: [String: Any])], now: Date
    ) -> ProfileChoice {
        let matches = candidates.filter { profileMatches(bundleID: bundleID, team: team, plist: $0.plist, now: now) }
        let excluded = deviceUDID.map { udid in
            matches.filter { !profileCovers(deviceUDID: udid, plist: $0.plist) }.map(\.url)
        } ?? []
        let usable = matches.filter { !excluded.contains($0.url) }
        func isExact(_ plist: [String: Any]) -> Bool {
            appIDPattern(team: team, plist: plist) == bundleID
        }
        func expiry(_ plist: [String: Any]) -> Date {
            (plist["ExpirationDate"] as? Date) ?? .distantPast
        }
        let best = usable.sorted { a, b in
            if isExact(a.plist) != isExact(b.plist) { return isExact(a.plist) }
            return expiry(a.plist) > expiry(b.plist)
        }.first?.url
        return ProfileChoice(profile: best, excludedByDevice: excluded)
    }

    /// The `Entitlements` dict embedded in a profile plist.
    static func entitlements(from plist: [String: Any]) -> [String: Any]? {
        plist["Entitlements"] as? [String: Any]
    }

    /// The signing identity to use *for a specific profile* — matched by the
    /// profile's own embedded `DeveloperCertificates` rather than by the team id
    /// in the cert's common name. This is what makes **free personal teams**
    /// work: their "Apple Development" cert's CN carries a *different* 10-char id
    /// than the team id you pass as `--team` (the profile's `TeamIdentifier` and
    /// the id in the authorized cert's `Apple Development: … (XXXXXXXXXX)` name
    /// don't match), so `selectIdentity(team:)` can't find it — but the profile
    /// lists the exact cert that may sign it, so we match on the cert's SHA-1
    /// (which is what `security find-identity` prints as the identity hash). It
    /// is also what tells two certificates with the same name apart, since the
    /// profile may list only one of them.
    static func identityForProfile(
        plist: [String: Any], identities: [Identity]
    ) -> Identity? {
        #if canImport(CryptoKit)
            guard let certs = plist["DeveloperCertificates"] as? [Data] else { return nil }
            let profileCertHashes = Set(certs.map(sha1Hex))
            return identities.first { profileCertHashes.contains($0.hash.uppercased()) }
        #else
            return nil
        #endif
    }

    #if canImport(CryptoKit)
        private static func sha1Hex(_ data: Data) -> String {
            Insecure.SHA1.hash(data: data).map { String(format: "%02X", $0) }.joined()
        }
    #endif

    /// Resolve the signing identity for a profile *on disk* — decodes it and
    /// matches its certs against the installed identities. Returns `nil` if
    /// nothing matches.
    static func identity(forProfileAt url: URL) async -> Identity? {
        guard let out = try? await Shell.capture(
                  "/usr/bin/env", ["security", "find-identity", "-v", "-p", "codesigning"], discardStderr: true
              ),
              let xml = try? await Shell.capture(
                  "/usr/bin/env", ["security", "cms", "-D", "-i", url.path], discardStderr: true
              ),
              let plist = try? PropertyListSerialization.propertyList(
                  from: Data(xml.utf8), format: nil
              ) as? [String: Any]
        else { return nil }
        return identityForProfile(plist: plist, identities: parseIdentities(out))
    }

    // MARK: - IO

    /// Directories Xcode stores provisioning profiles in (the path moved in
    /// Xcode 16; check both).
    static var profileDirectories: [URL] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return [
            home.appendingPathComponent("Library/MobileDevice/Provisioning Profiles"),
            home.appendingPathComponent("Library/Developer/Xcode/UserData/Provisioning Profiles")
        ]
    }

    /// Resolve missing signing inputs for `team`. Shells out to `security` to
    /// read the keychain identities and decode installed profiles, runs the
    /// pure matchers, and writes the chosen profile's entitlements to
    /// `scratch`. Best-effort: any field that can't be resolved stays `nil`.
    ///
    /// Pass `deviceUDID` when the build is aimed at a known device: a profile
    /// that doesn't list it is treated exactly like no profile at all, so the
    /// caller falls through to minting one that does.
    static func resolve(
        team: String, bundleID: String, scratch: URL, deviceUDID: String? = nil, now: Date = Date()
    ) async -> Resolved {
        var resolved = Resolved()

        if let out = try? await Shell.capture(
            "/usr/bin/env", ["security", "find-identity", "-v", "-p", "codesigning"], discardStderr: true
        ) {
            resolved.identity = selectIdentity(team: team, from: parseIdentities(out))
        }

        var candidates: [(url: URL, plist: [String: Any])] = []
        let fm = FileManager.default
        for dir in profileDirectories {
            for entry in (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
                where ["mobileprovision", "provisionprofile"].contains(entry.pathExtension)
            {
                guard let xml = try? await Shell.capture(
                          "/usr/bin/env", ["security", "cms", "-D", "-i", entry.path], discardStderr: true
                      ),
                      let data = xml.data(using: .utf8),
                      let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
                else { continue }
                candidates.append((entry, plist))
            }
        }

        let choice = bestProfile(
            bundleID: bundleID, team: team, deviceUDID: deviceUDID, candidates: candidates, now: now
        )
        resolved.profilesExcludedByDevice = choice.excludedByDevice
        if let best = choice.profile {
            resolved.profile = best
            if let plist = candidates.first(where: { $0.url == best })?.plist, let ent = entitlements(from: plist) {
                let entURL = scratch.appendingPathComponent("swift-pwa-\(bundleID).entitlements")
                if let data = try? PropertyListSerialization.data(fromPropertyList: ent, format: .xml, options: 0) {
                    try? fm.createDirectory(at: scratch, withIntermediateDirectories: true)
                    try? data.write(to: entURL)
                    resolved.entitlements = entURL
                }
            }
        }

        return resolved
    }
}
