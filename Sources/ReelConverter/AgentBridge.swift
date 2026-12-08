import Darwin
import Foundation

enum ReelConverterTools {
    static let names: Set<String> = [
        "get_status",
        "update_settings",
        "manage_queue",
        "start_conversion",
        "control_conversion"
    ]

    static let definitions: [[String: Any]] = [
        [
            "name": "get_status",
            "description": "Read the current ReelConverter window state: queued and converted files, conversion settings, progress, elapsed time, and estimated remaining time.",
            "inputSchema": [
                "type": "object",
                "properties": [:] as [String: Any],
                "additionalProperties": false
            ]
        ],
        [
            "name": "update_settings",
            "description": "Update conversion parameters in ReelConverter. Any omitted parameter keeps its current value.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "codec": [
                        "type": "string",
                        "enum": ["H.264", "H.265"],
                        "description": "Video codec."
                    ],
                    "bitrate": [
                        "type": "string",
                        "description": "Target video bitrate in Mbps (e.g. '2', '5', '8', or custom value up to 10000)."
                    ],
                    "frameRate": [
                        "type": "string",
                        "description": "Output frame rate in fps ('Original', '10', '24', '25', '30', '60', or custom number up to 240)."
                    ],
                    "resolution": [
                        "type": "string",
                        "description": "Output video height ('Original', '2160p', '1440p', '1080p', '720p', '480p', or custom pixel height)."
                    ],
                    "speed": [
                        "type": "string",
                        "description": "Playback speed multiplier ('0.5', '1', '2', '16', or custom between 0.1 and 100)."
                    ],
                    "encodingPreset": [
                        "type": "string",
                        "enum": ConverterStore.validEncodingPresets,
                        "description": "FFmpeg encoding preset."
                    ],
                    "keepAudio": [
                        "type": "boolean",
                        "description": "Whether to preserve and speed-adjust audio."
                    ],
                    "resourceMode": [
                        "type": "string",
                        "enum": ["full", "balanced", "quiet"],
                        "description": "Machine resources: 'full' (default thread count), 'balanced' (fewer threads at utility priority), or 'quiet' (minimal threads with macOS background scheduling). Thread limits take effect when the next video starts."
                    ]
                ],
                "additionalProperties": false
            ]
        ],
        [
            "name": "manage_queue",
            "description": "Add, remove, replace, or clear files in ReelConverter. Files added during a run wait for the next run unless queued from the app.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "action": [
                        "type": "string",
                        "enum": ["add", "remove", "replace", "clear"],
                        "description": "Queue operation to perform."
                    ],
                    "paths": [
                        "type": "array",
                        "items": ["type": "string"],
                        "description": "File paths to add, remove, or replace the queue with."
                    ]
                ],
                "required": ["action"],
                "additionalProperties": false
            ]
        ],
        [
            "name": "start_conversion",
            "description": "Start converting the queued videos using the current settings. Optionally add file paths first or wait until the run finishes.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "paths": [
                        "type": "array",
                        "items": ["type": "string"],
                        "description": "Optional video file paths to add before starting."
                    ],
                    "wait": [
                        "type": "boolean",
                        "description": "If true, wait until conversion finishes or is cancelled before returning."
                    ]
                ],
                "additionalProperties": false
            ]
        ],
        [
            "name": "control_conversion",
            "description": "Pause, resume, or cancel an active conversion in ReelConverter.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "action": [
                        "type": "string",
                        "enum": ["pause", "resume", "cancel"],
                        "description": "Control action to apply to the running conversion."
                    ]
                ],
                "required": ["action"],
                "additionalProperties": false
            ]
        ]
    ]
}

enum ReelConverterMCPServer {
    private static let defaultProtocolVersion = "2024-11-05"

    static func run(
        input: FileHandle = .standardInput,
        output: FileHandle = .standardOutput,
        socketPath: String = ControlIPC.socketPath,
        autoLaunch: Bool = !CommandLine.arguments.contains("--no-launch")
    ) {
        var buffer = Data()
        while true {
            let chunk = input.availableData
            if chunk.isEmpty {
                if !buffer.isEmpty {
                    handleLineData(buffer, output: output, socketPath: socketPath, autoLaunch: autoLaunch)
                }
                break
            }
            buffer.append(chunk)
            while let newline = buffer.firstIndex(of: 0x0A) {
                let line = buffer.subdata(in: 0..<newline)
                buffer.removeSubrange(0...newline)
                handleLineData(line, output: output, socketPath: socketPath, autoLaunch: autoLaunch)
            }
        }
    }

    static func handleLineData(
        _ line: Data,
        output: FileHandle,
        socketPath: String = ControlIPC.socketPath,
        autoLaunch: Bool = true
    ) {
        let trimmed = String(decoding: line, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let data = trimmed.data(using: .utf8),
              let request = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return
        }
        guard let response = processJSONRPC(request, socketPath: socketPath, autoLaunch: autoLaunch) else {
            return
        }
        guard var outData = try? JSONSerialization.data(withJSONObject: response) else { return }
        outData.append(0x0A)
        try? output.write(contentsOf: outData)
    }

    static func processJSONRPC(
        _ request: [String: Any],
        socketPath: String = ControlIPC.socketPath,
        autoLaunch: Bool = true
    ) -> [String: Any]? {
        guard let method = request["method"] as? String else {
            if let id = request["id"] {
                return errorResponse(id: id, code: -32600, message: "Invalid Request")
            }
            return nil
        }

        // Notifications have no id and expect no reply.
        guard let id = request["id"] else {
            return nil
        }

        let params = request["params"] as? [String: Any] ?? [:]

        switch method {
        case "initialize":
            let requestedVersion = (params["protocolVersion"] as? String) ?? defaultProtocolVersion
            let version = (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "1.2"
            return resultResponse(id: id, result: [
                "protocolVersion": requestedVersion,
                "capabilities": ["tools": [:] as [String: Any]],
                "serverInfo": ["name": "reelconverter", "version": version]
            ])

        case "ping":
            return resultResponse(id: id, result: [:] as [String: Any])

        case "tools/list":
            return resultResponse(id: id, result: ["tools": ReelConverterTools.definitions])

        case "tools/call":
            guard let name = params["name"] as? String, ReelConverterTools.names.contains(name) else {
                return errorResponse(id: id, code: -32602, message: "Unknown tool.")
            }
            let args = params["arguments"] as? [String: Any] ?? [:]
            do {
                let reply = try LocalControlClient.send(
                    method: name,
                    params: args,
                    socketPath: socketPath,
                    autoLaunch: autoLaunch
                )
                let ok = (reply["ok"] as? Bool) ?? false
                let payload: Any = ok ? (reply["result"] ?? [:]) : ["error": reply["error"] ?? "Command failed"]
                let text = prettyJSON(payload)
                return resultResponse(id: id, result: [
                    "content": [["type": "text", "text": text]],
                    "isError": !ok
                ])
            } catch {
                return resultResponse(id: id, result: [
                    "content": [["type": "text", "text": error.localizedDescription]],
                    "isError": true
                ])
            }

        default:
            return errorResponse(id: id, code: -32601, message: "Method not found: \(method)")
        }
    }

    private static func resultResponse(id: Any, result: [String: Any]) -> [String: Any] {
        ["jsonrpc": "2.0", "id": id, "result": result]
    }

    private static func errorResponse(id: Any, code: Int, message: String) -> [String: Any] {
        ["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": message]]
    }

    private static func prettyJSON(_ value: Any) -> String {
        guard JSONSerialization.isValidJSONObject(value),
              let data = try? JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys]),
              let text = String(data: data, encoding: .utf8) else {
            return "\(value)"
        }
        return text
    }
}

enum ReelConverterCLI {
    static func run(args: [String], socketPath: String = ControlIPC.socketPath) -> Int32 {
        let filtered = args.filter { $0 != "--cli" && $0 != "--no-launch" }
        let autoLaunch = !args.contains("--no-launch")

        guard let method = filtered.first, method != "--help", method != "-h" else {
            print("""
            Usage: ReelConverter --cli <command> [json-params] [--no-launch]
            Commands: get_status, update_settings, manage_queue, start_conversion, control_conversion
            MCP server mode: ReelConverter --mcp [--no-launch]
            """)
            return 0
        }

        var params: [String: Any] = [:]
        if filtered.count > 1 {
            guard let data = filtered[1].data(using: .utf8),
                  let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                fputs("Invalid JSON parameters.\n", stderr)
                return 2
            }
            params = parsed
        }

        do {
            let response = try LocalControlClient.send(
                method: method,
                params: params,
                socketPath: socketPath,
                autoLaunch: autoLaunch
            )
            if let data = try? JSONSerialization.data(withJSONObject: response, options: [.prettyPrinted, .sortedKeys]),
               let text = String(data: data, encoding: .utf8) {
                print(text)
            }
            return (response["ok"] as? Bool) == true ? 0 : 1
        } catch {
            fputs("\(error.localizedDescription)\n", stderr)
            return 1
        }
    }
}
