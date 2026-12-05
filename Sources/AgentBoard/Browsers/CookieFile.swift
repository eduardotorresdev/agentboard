import Foundation

/// Logins in a file, in Playwright's `storageState` shape: cookies and, per origin, its local
/// storage. Read from an exported cookie file (or a profile's file from before pages ran in
/// this process) and handed to WebKit's cookie store.
struct CookieFile {
    var cookies: [[String: Any]]
    var origins: [[String: Any]]

    /// Reads a `storageState` file, or a bare array of cookies (what most "export cookies"
    /// browser extensions produce). Cookies are normalized to Playwright's field names.
    static func read(_ url: URL) throws -> CookieFile {
        let object = try JSONSerialization.jsonObject(with: Data(contentsOf: url))
        let rawCookies: [[String: Any]]
        var origins: [[String: Any]] = []
        if let state = object as? [String: Any] {
            rawCookies = (state["cookies"] as? [[String: Any]]) ?? []
            origins = (state["origins"] as? [[String: Any]]) ?? []
        } else if let array = object as? [[String: Any]] {
            rawCookies = array
        } else {
            throw BrowserStore.ImportError.unreadable
        }
        return CookieFile(cookies: rawCookies.compactMap(normalize), origins: origins)
    }

    /// A cookie in Playwright's shape (`name`, `value`, `domain`, `path`, …) from whatever an
    /// export used, or nil when it has no name or domain to place it by.
    private static func normalize(_ cookie: [String: Any]) -> [String: Any]? {
        guard let name = cookie["name"] as? String else { return nil }
        let host = (cookie["domain"] ?? cookie["host"] ?? cookie["hostKey"]) as? String
        guard let domain = host, !domain.isEmpty else { return nil }
        var result: [String: Any] = [
            "name": name,
            "value": cookie["value"] as? String ?? "",
            "domain": domain,
            "path": cookie["path"] as? String ?? "/",
        ]
        if let expires = expiry(cookie["expires"] ?? cookie["expirationDate"] ?? cookie["expiry"]) { result["expires"] = expires }
        result["httpOnly"] = asBool(cookie["httpOnly"]) ?? false
        result["secure"] = asBool(cookie["secure"]) ?? false
        if let sameSite = sameSite(cookie["sameSite"]) { result["sameSite"] = sameSite }
        return result
    }

    private static func expiry(_ value: Any?) -> Double? {
        switch value {
        case let number as Double: number > 0 ? number : nil
        case let number as Int: number > 0 ? Double(number) : nil
        case let string as String: Double(string)
        default: nil
        }
    }

    private static func asBool(_ value: Any?) -> Bool? {
        switch value {
        case let bool as Bool: bool
        case let number as Int: number != 0
        default: nil
        }
    }

    /// Playwright takes `Strict`, `Lax`, or `None`.
    private static func sameSite(_ value: Any?) -> String? {
        guard let raw = (value as? String)?.lowercased() else { return nil }
        switch raw {
        case "strict": return "Strict"
        case "lax": return "Lax"
        case "none", "no_restriction", "unspecified": return "None"
        default: return nil
        }
    }

    /// The cookies as WebKit takes them.
    var httpCookies: [HTTPCookie] {
        cookies.compactMap { cookie in
            var properties: [HTTPCookiePropertyKey: Any] = [
                .name: cookie["name"] as? String ?? "", .value: cookie["value"] as? String ?? "",
                .domain: cookie["domain"] as? String ?? "", .path: cookie["path"] as? String ?? "/",
            ]
            if let expires = cookie["expires"] as? Double { properties[.expires] = Date(timeIntervalSince1970: expires) }
            if cookie["secure"] as? Bool == true { properties[.secure] = "TRUE" }
            if cookie["httpOnly"] as? Bool == true { properties[HTTPCookiePropertyKey("HttpOnly")] = "TRUE" }
            if let sameSite = cookie["sameSite"] as? String, sameSite != "None" { properties[.sameSitePolicy] = sameSite.lowercased() }
            return HTTPCookie(properties: properties)
        }
    }
}
