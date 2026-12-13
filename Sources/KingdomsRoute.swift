import Foundation

/// Where QuickShot reaches the Kingdoms engine. Everything QuickShot sends goes to Pushkin there.
///   KINGDOMS_URL, or KINGDOMS_PORT (default 4777) on 127.0.0.1
///   KINGDOMS_BEARER_TOKEN / KINGDOMS_TOKEN when the engine asks for one
enum KingdomsConfig {
    static var baseURL: String {
        let env = ProcessInfo.processInfo.environment
        if let explicit = env["KINGDOMS_URL"]?.trimmingCharacters(in: .whitespacesAndNewlines), !explicit.isEmpty {
            return explicit.hasSuffix("/") ? String(explicit.dropLast()) : explicit
        }
        let port = env["KINGDOMS_PORT"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedPort = (port?.isEmpty == false) ? port! : "4777"
        return "http://127.0.0.1:\(resolvedPort)"
    }

    static var displayURL: String {
        var s = baseURL
        if s.hasPrefix("http://") { s.removeFirst(7) }
        else if s.hasPrefix("https://") { s.removeFirst(8) }
        return s
    }

    static var bearerToken: String? {
        let env = ProcessInfo.processInfo.environment
        if let t = env["KINGDOMS_BEARER_TOKEN"]?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty { return t }
        if let t = env["KINGDOMS_TOKEN"]?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty { return t }
        return nil
    }
}

/// Sends QuickShot screenshots and prompts to Pushkin via the Kingdoms engine HTTP API:
/// 1. POST /attachments (base64 PNG into the engine attachment store)
/// 2. POST /chat/send   (routing: "auto", attachmentIds, clientId, optional kingdom/threadId)
enum KingdomsClient {
    static func message(prompt: String, context: ScreenContext? = nil, located: String? = nil) -> String {
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        var text = trimmed.isEmpty
            ? "Here is a screenshot. Look at it and tell me what you see, or what needs doing."
            : trimmed
        if let context {
            text += "\n\nTaken in: \(context.summary)"
        }
        if let located, !located.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let project = PushkinSender.project
            let locator = PushkinSender.locator
            let tool = locator.hasPrefix(project + "/") ? String(locator.dropFirst(project.count + 1)) : locator
            text += "\n\nWhere this is in the code, from `\(tool)` run on the screenshot. "
                + "It is already done, so do not run it again. Check the file before relying on it.\n"
                + "```\n\(located)\n```"
        }
        return text
    }

    static func makeClientID(_ raw: String? = nil) -> String {
        let source = raw ?? "qs-\(UUID().uuidString.lowercased())"
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-")
        let filtered = String(source.unicodeScalars.map { allowed.contains($0) ? Character($0) : "-" })
        let trimmed = filtered.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        let base = trimmed.isEmpty ? "qs-\(UUID().uuidString.lowercased())" : trimmed
        return String(base.prefix(64))
    }

    static func planSend(
        imageName: String,
        imageByteCount: Int,
        prompt: String,
        kingdom: String? = nil,
        threadID: String? = nil,
        context: ScreenContext? = nil,
        located: String? = nil,
        clientID: String? = nil
    ) -> [String: Any] {
        let base = KingdomsConfig.baseURL
        let cid = makeClientID(clientID)
        let text = message(prompt: prompt, context: context, located: located)
        let bucket = (kingdom?.isEmpty == false) ? kingdom! : "general"

        var attBody: [String: Any] = [
            "kingdom": bucket,
            "name": imageName,
            "mime": "image/png",
            "dataBytes": imageByteCount,
        ]
        if let context { attBody["note"] = "QuickShot: \(context.summary)" }

        var chatBody: [String: Any] = [
            "text": text,
            "routing": "auto",
            "clientId": cid,
            "attachmentIds": ["<uploaded:\(imageName)>"],
        ]
        if let kingdom, !kingdom.isEmpty { chatBody["kingdom"] = kingdom }
        if let threadID, !threadID.isEmpty { chatBody["threadId"] = threadID }

        return [
            "ok": true,
            "dryRun": true,
            "route": "kingdoms",
            "baseURL": base,
            "attachment": [
                "method": "POST",
                "url": "\(base)/attachments",
                "body": attBody,
            ],
            "chat": [
                "method": "POST",
                "url": "\(base)/chat/send",
                "body": chatBody,
            ],
        ]
    }

    /// Recent Pushkin chat threads, newest first. Empty when the engine is not reachable.
    static func listThreads() -> [(id: String, kingdom: String?, title: String)] {
        let res = request(urlString: "\(KingdomsConfig.baseURL)/chat/threads", method: "GET", body: nil, timeout: 1.5)
        guard res.status == 200, let threads = res.json?["threads"] as? [[String: Any]] else { return [] }
        return threads.compactMap { t in
            guard let id = t["id"] as? String, !id.isEmpty else { return nil }
            let kingdom = (t["kingdom"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            let title = (t["title"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "Chat"
            return (id, kingdom, title)
        }
    }

    static func send(
        imageData: Data,
        imageName: String,
        prompt: String,
        kingdom: String? = nil,
        threadID: String? = nil,
        context: ScreenContext? = nil,
        located: String? = nil,
        clientID: String? = nil
    ) -> (code: Int32, out: String, err: String) {
        let base = KingdomsConfig.baseURL
        let bucket = (kingdom?.isEmpty == false) ? kingdom! : "general"
        let cid = makeClientID(clientID)

        var attBody: [String: Any] = [
            "kingdom": bucket,
            "name": imageName,
            "mime": "image/png",
            "dataBase64": imageData.base64EncodedString(),
        ]
        if let context { attBody["note"] = "QuickShot: \(context.summary)" }

        let attRes = postJSON(urlString: "\(base)/attachments", body: attBody, timeout: 60)
        guard (attRes.status == 200 || attRes.status == 201),
              let attJSON = attRes.json,
              attJSON["ok"] as? Bool == true,
              let record = attJSON["record"] as? [String: Any],
              let attID = record["id"] as? String, !attID.isEmpty else {
            let reason = attRes.error ?? (attRes.json?["error"] as? String) ?? "HTTP \(attRes.status)"
            return (1, "", "Kingdoms attachment upload failed: \(reason)")
        }

        let text = message(prompt: prompt, context: context, located: located)
        var chatBody: [String: Any] = [
            "text": text,
            "routing": "auto",
            "clientId": cid,
            "attachmentIds": [attID],
        ]
        if let kingdom, !kingdom.isEmpty { chatBody["kingdom"] = kingdom }
        if let threadID, !threadID.isEmpty { chatBody["threadId"] = threadID }

        let chatRes = postJSON(urlString: "\(base)/chat/send", body: chatBody, timeout: 240)
        guard chatRes.status == 200,
              let chatJSON = chatRes.json,
              chatJSON["ok"] as? Bool == true else {
            let assistantErr = (chatRes.json?["assistantMessage"] as? [String: Any])?["text"] as? String
            let reason = chatRes.error ?? (chatRes.json?["error"] as? String) ?? assistantErr ?? "HTTP \(chatRes.status)"
            return (1, "", "Kingdoms Pushkin chat failed: \(reason)")
        }

        var result: [String: Any] = [
            "ok": true,
            "route": "kingdoms",
            "attachmentId": attID,
            "clientId": cid,
            "response": chatJSON,
        ]
        if let thread = chatJSON["thread"] as? [String: Any], let tid = thread["id"] as? String {
            result["threadId"] = tid
        }
        let encoded = encodeJSON(result)
        return (0, encoded, "")
    }

    private static func postJSON(
        urlString: String,
        body: [String: Any],
        timeout: TimeInterval
    ) -> (status: Int, json: [String: Any]?, raw: String, error: String?) {
        request(urlString: urlString, method: "POST", body: body, timeout: timeout)
    }

    private static func request(
        urlString: String,
        method: String,
        body: [String: Any]?,
        timeout: TimeInterval
    ) -> (status: Int, json: [String: Any]?, raw: String, error: String?) {
        guard let url = URL(string: urlString) else {
            return (0, nil, "", "Invalid Kingdoms URL: \(urlString)")
        }
        var req = URLRequest(url: url, timeoutInterval: timeout)
        req.httpMethod = method
        if let body {
            guard let payload = try? JSONSerialization.data(withJSONObject: body, options: []) else {
                return (0, nil, "", "Could not encode JSON body")
            }
            req.httpBody = payload
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("QuickShot", forHTTPHeaderField: "User-Agent")
        if let token = KingdomsConfig.bearerToken {
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            req.setValue(token, forHTTPHeaderField: "X-Kingdoms-Token")
        }

        let sem = DispatchSemaphore(value: 0)
        var outStatus = 0
        var outData = Data()
        var outErr: String?
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = timeout
        cfg.timeoutIntervalForResource = timeout
        let session = URLSession(configuration: cfg)
        let task = session.dataTask(with: req) { data, response, error in
            if let error {
                outErr = error.localizedDescription
            }
            if let http = response as? HTTPURLResponse {
                outStatus = http.statusCode
            }
            if let data { outData = data }
            sem.signal()
        }
        task.resume()
        sem.wait()
        session.finishTasksAndInvalidate()

        let raw = String(decoding: outData, as: UTF8.self)
        let parsed = (try? JSONSerialization.jsonObject(with: outData)) as? [String: Any]
        return (outStatus, parsed, raw, outErr)
    }

    static func encodeJSON(_ obj: Any) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]) else {
            return "{}"
        }
        return String(decoding: data, as: UTF8.self)
    }
}

/// Headless CLI entry points on the QuickShot binary for testing and scripting:
///   QuickShot --route-status
///   QuickShot --send --image <png> [--prompt <text>] [--kingdom <k>] [--thread <chat_id>] [--client-id <id>] [--dry-run] [--no-locate]
enum PromptRouteCLI {
    static func runIfRequested(arguments: [String]) -> Int32? {
        let args = Array(arguments.dropFirst())
        if args.contains("--route-status") {
            let payload: [String: Any] = ["ok": true, "target": "kingdoms", "url": KingdomsConfig.baseURL]
            print(KingdomsClient.encodeJSON(payload))
            return 0
        }
        guard args.contains("--send") else { return nil }
        return runSend(args)
    }

    private static func value(of flag: String, in args: [String]) -> String? {
        guard let idx = args.firstIndex(of: flag), idx + 1 < args.count else { return nil }
        return args[idx + 1]
    }

    private static func runSend(_ args: [String]) -> Int32 {
        guard let imagePath = value(of: "--image", in: args), !imagePath.isEmpty else {
            fputs("QuickShot --send requires --image <path>\n", stderr)
            return 2
        }
        let expanded = (imagePath as NSString).expandingTildeInPath
        let imageURL = URL(fileURLWithPath: expanded)
        guard let png = try? Data(contentsOf: imageURL), !png.isEmpty else {
            fputs("QuickShot --send: cannot read image at \(expanded)\n", stderr)
            return 1
        }
        let prompt = value(of: "--prompt", in: args) ?? ""
        let kingdom = value(of: "--kingdom", in: args)
        let threadID = value(of: "--thread", in: args)
        let clientID = value(of: "--client-id", in: args)
        let dryRun = args.contains("--dry-run")
        let locate = !args.contains("--no-locate")
        let located = locate ? PushkinSender.locate(image: imageURL, page: nil) : nil

        if dryRun {
            let plan = KingdomsClient.planSend(
                imageName: imageURL.lastPathComponent,
                imageByteCount: png.count,
                prompt: prompt,
                kingdom: kingdom,
                threadID: threadID,
                context: nil,
                located: located,
                clientID: clientID
            )
            print(KingdomsClient.encodeJSON(plan))
            return 0
        }
        let res = KingdomsClient.send(
            imageData: png,
            imageName: imageURL.lastPathComponent,
            prompt: prompt,
            kingdom: kingdom,
            threadID: threadID,
            context: nil,
            located: located,
            clientID: clientID
        )
        if !res.out.isEmpty { print(res.out) }
        if !res.err.isEmpty { fputs(res.err + "\n", stderr) }
        return res.code
    }
}
