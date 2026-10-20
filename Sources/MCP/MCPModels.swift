import Foundation

// Base types at the MCP boundary. Foundation only, so the protocol layer
// (this file, MCPHTTP, MCPProtocol, MCPCatalog) can be fed JSON on its own.
// Same conventions as UniReader's and Perch's MCP servers.

/// JSON at the MCP boundary is Foundation's `[String: Any]` (`JSONSerialization`):
/// tool arguments and `inputSchema` are free-form anyway, and a Codable type per
/// tool would be all ceremony.
typealias MCPObject = [String: Any]

enum MCPJSON {
    /// Sorted keys keep responses stable (and logs readable). Unescaped slashes
    /// matter for screenshots: base64 is full of `/`, and escaping each one
    /// bloats an image response for nothing. Unencodable input falls back to `{}`.
    static func data(_ obj: Any) -> Data {
        (try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys, .withoutEscapingSlashes]))
            ?? Data("{}".utf8)
    }

    static func string(_ obj: Any, pretty: Bool = false) -> String {
        var opts: JSONSerialization.WritingOptions = [.sortedKeys, .withoutEscapingSlashes]
        if pretty { opts.insert(.prettyPrinted) }
        guard let d = try? JSONSerialization.data(withJSONObject: obj, options: opts) else { return "{}" }
        return String(decoding: d, as: UTF8.self)
    }

    static func parse(_ data: Data) -> Any? {
        try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
    }
}

/// A tool ran and failed: one sentence the model can act on, returned as a
/// normal `tools/call` result with `isError: true`.
struct MCPToolError: Error, CustomStringConvertible {
    let message: String
    init(_ message: String) { self.message = message }
    var description: String { message }
}

/// Bad arguments (missing, wrong type): a JSON-RPC `-32602` error.
struct MCPInvalidParams: Error, CustomStringConvertible {
    let message: String
    init(_ message: String) { self.message = message }
    var description: String { message }
}

/// Typed readers over a tool's `arguments`. A value of the wrong type is an
/// `MCPInvalidParams`, never silently treated as absent.
struct MCPArgs {
    let raw: MCPObject
    init(_ raw: MCPObject) { self.raw = raw }

    func string(_ key: String) throws -> String? {
        guard let v = raw[key], !(v is NSNull) else { return nil }
        guard let s = v as? String else { throw MCPInvalidParams("argument '\(key)' must be a string") }
        return s
    }

    func requiredString(_ key: String) throws -> String {
        guard let s = try string(key), !s.isEmpty else { throw MCPInvalidParams("argument '\(key)' is required") }
        return s
    }

    func int(_ key: String) throws -> Int? {
        guard let v = raw[key], !(v is NSNull) else { return nil }
        // JSON true/false also decode as NSNumber; check the type id so `true` isn't 1.
        if let n = v as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() {
            let d = n.doubleValue
            guard d == d.rounded(), abs(d) < 1e12 else { throw MCPInvalidParams("argument '\(key)' must be an integer") }
            return n.intValue
        }
        if let s = v as? String, let i = Int(s) { return i }   // some clients send numbers as strings
        throw MCPInvalidParams("argument '\(key)' must be an integer")
    }

    func requiredInt(_ key: String) throws -> Int {
        guard let i = try int(key) else { throw MCPInvalidParams("argument '\(key)' is required") }
        return i
    }

    /// A screen coordinate. Models read them off an image and sometimes answer
    /// with a fraction (`240.5`); round it instead of refusing the tap.
    func coordinate(_ key: String) throws -> Int {
        guard let v = raw[key], !(v is NSNull) else { throw MCPInvalidParams("argument '\(key)' is required") }
        if let n = v as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), n.doubleValue.isFinite {
            return Int(n.doubleValue.rounded())
        }
        if let s = v as? String, let d = Double(s), d.isFinite { return Int(d.rounded()) }
        throw MCPInvalidParams("argument '\(key)' must be a number")
    }

    func bool(_ key: String, default def: Bool) throws -> Bool {
        guard let v = raw[key], !(v is NSNull) else { return def }
        if let n = v as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() { return n.boolValue }
        if let s = v as? String {
            if s == "true" { return true }
            if s == "false" { return false }
        }
        throw MCPInvalidParams("argument '\(key)' must be a boolean")
    }

    func stringArray(_ key: String) throws -> [String]? {
        guard let v = raw[key], !(v is NSNull) else { return nil }
        if let s = v as? String { return [s] }   // a lone string where a list was asked for
        guard let list = v as? [Any] else { throw MCPInvalidParams("argument '\(key)' must be an array of strings") }
        return try list.map {
            guard let s = $0 as? String else { throw MCPInvalidParams("argument '\(key)' must be an array of strings") }
            return s
        }
    }

    func requiredStringArray(_ key: String) throws -> [String] {
        guard let list = try stringArray(key)?.filter({ !$0.isEmpty }), !list.isEmpty else {
            throw MCPInvalidParams("argument '\(key)' needs at least one entry")
        }
        return list
    }
}

/// Builders for `inputSchema` (the JSON Schema subset the protocol needs).
enum MCPSchema {
    static func object(_ properties: [String: MCPObject], required: [String] = []) -> MCPObject {
        var o: MCPObject = ["type": "object", "properties": properties, "additionalProperties": false]
        if !required.isEmpty { o["required"] = required }
        return o
    }
    static func string(_ description: String) -> MCPObject { ["type": "string", "description": description] }
    static func integer(_ description: String, min: Int? = nil, max: Int? = nil) -> MCPObject {
        var o: MCPObject = ["type": "integer", "description": description]
        if let min { o["minimum"] = min }
        if let max { o["maximum"] = max }
        return o
    }
    static func number(_ description: String) -> MCPObject { ["type": "number", "description": description] }
    static func boolean(_ description: String, default def: Bool? = nil) -> MCPObject {
        var o: MCPObject = ["type": "boolean", "description": description]
        if let def { o["default"] = def }
        return o
    }
    static func array(of item: MCPObject, _ description: String) -> MCPObject {
        ["type": "array", "items": item, "description": description]
    }
    static func enumeration(_ values: [String], _ description: String) -> MCPObject {
        ["type": "string", "enum": values, "description": description]
    }
}
