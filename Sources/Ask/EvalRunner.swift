import Foundation

/// Headless runner for the comparison test. Uses exactly the app's request code and prompts.
///
///   Ask --eval --prompts prompts.json --out results.json [--style efficient|chatgpt|plain]
///       [--effort medium] [--verbosity medium] [--model gpt-6.2-sol] [--images-dir DIR] [--only id,id] [--repeat N] [--concurrency 4]
///
/// Reads the key from OPENAI_API_KEY. Set ASK_DATA_DIR to keep test images out of the user's data folder.
@MainActor
enum EvalRunner {
    struct Case { var id: String; var turns: [String]; var image: String? }

    static func run(_ args: [String]) async {
        func opt(_ name: String) -> String? {
            guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
            return args[i + 1]
        }
        guard let promptsPath = opt("--prompts"), let outPath = opt("--out") else {
            print("usage: Ask --eval --prompts FILE --out FILE [--style S] [--effort E] [--model M] [--images-dir D] [--only a,b] [--repeat N]")
            return
        }
        guard let key = ProcessInfo.processInfo.environment["OPENAI_API_KEY"], !key.isEmpty else {
            print("OPENAI_API_KEY is not set"); return
        }
        let style = opt("--style") ?? "chatgpt"
        let effort = opt("--effort") ?? "medium"
        let model = opt("--model") ?? "gpt-6.2-sol"
        let imagesDir = opt("--images-dir").map { URL(fileURLWithPath: $0) }
        let only = opt("--only").map { Set($0.split(separator: ",").map(String.init)) }
        let repeats = Int(opt("--repeat") ?? "1") ?? 1
        let concurrency = Int(opt("--concurrency") ?? "4") ?? 4
        let webSearch = (opt("--web-search") ?? "on") != "off"
        let verbosity = opt("--verbosity") ?? "medium"

        guard let data = try? Data(contentsOf: URL(fileURLWithPath: promptsPath)),
              let raw = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            print("cannot read prompts"); return
        }
        var cases = raw.map { Case(id: $0["id"] as? String ?? "?", turns: $0["turns"] as? [String] ?? [], image: $0["image"] as? String) }
        if let only { cases = cases.filter { only.contains($0.id) } }

        var jobs: [(Case, Int)] = []
        for r in 0..<repeats { for c in cases { jobs.append((c, r)) } }

        var results: [[String: Any]] = []
        var next = 0
        await withTaskGroup(of: [String: Any].self) { group in
            func launch() {
                guard next < jobs.count else { return }
                let (c, r) = jobs[next]
                next += 1
                group.addTask { @MainActor in
                    await runCase(c, run: r, style: style, effort: effort, verbosity: verbosity, model: model, webSearch: webSearch, imagesDir: imagesDir, key: key)
                }
            }
            for _ in 0..<max(1, concurrency) { launch() }
            for await res in group {
                results.append(res)
                let first = (res["turns"] as? [[String: Any]])?.first
                print("done \(res["id"] ?? "?") run \(res["run"] ?? 0): \(first?["status"] ?? "?") \(String(format: "%.1f", first?["seconds"] as? Double ?? 0))s")
                launch()
            }
        }
        results.sort { "\($0["id"]!)-\($0["run"]!)" < "\($1["id"]!)-\($1["run"]!)" }
        let out: [String: Any] = ["style": style, "effort": effort, "verbosity": verbosity, "model": model, "results": results]
        if let d = try? JSONSerialization.data(withJSONObject: out, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) {
            try? d.write(to: URL(fileURLWithPath: outPath))
            print("wrote \(outPath)")
        }
    }

    private static func runCase(_ k: Case, run: Int, style: String, effort: String, verbosity: String, model: String, webSearch: Bool,
                                imagesDir: URL?, key: String) async -> [String: Any] {
        var conv = Conversation(model: model, requestEffort: effort, effort: effort, promptStyle: style,
                                developerPrompt: PromptBuilder.developerPrompt(style: style),
                                dateTold: PromptBuilder.localDate(), location: PromptBuilder.userLocation())
        conv.verbosity = verbosity
        var turnsOut: [[String: Any]] = []
        for (i, q) in k.turns.enumerated() {
            var images: [ImageRef] = []
            if i == 0, let name = k.image {
                let url = (imagesDir ?? URL(fileURLWithPath: ".")).appendingPathComponent(name)
                if let d = try? Data(contentsOf: url), let r = ImageProcessing.process(d),
                   let ref = Store.shared.saveImage(r.data, mime: r.mime, width: r.width, height: r.height) {
                    images.append(ref)
                }
            }
            conv.turns.append(Turn(userText: q, images: images))
            let body = PromptBuilder.requestBody(for: conv, webSearch: webSearch)
            let t0 = Date()
            var answer = ""
            var phases: [String: String] = [:]
            var answerItems: Set<String> = []
            var done: [Int: JSONValue] = [:]
            var cites: [[String: String]] = []
            var status = "failed"
            var errMsg: String?
            var usage: JSONValue?
            var searches: [String] = []
            do {
                try await OpenAIClient.stream(body: body, apiKey: key) { ev in
                    switch ev {
                    case .itemAdded(_, let item):
                        if item["type"]?.string == "message", let id = item["id"]?.string { phases[id] = item["phase"]?.string ?? "final_answer" }
                    case .textDelta(let at, _, var d):
                        let id = at.id ?? ""
                        guard phases[id] != "commentary" else { return }
                        if !answerItems.contains(id) { if !answerItems.isEmpty { d = "\n\n" + d }; answerItems.insert(id) }
                        answer += d
                    case .itemDone(let idx, let item):
                        done[idx ?? done.count] = item
                        if item["type"]?.string == "web_search_call", let q = item["action"]?["query"]?.string { searches.append(q) }
                    case .annotation(_, let a):
                        if let u = a["url"]?.string { cites.append(["url": u, "title": a["title"]?.string ?? ""]) }
                    case .finished(let resp):
                        status = resp["status"]?.string ?? "completed"
                        usage = resp["usage"]
                        if status == "failed" { errMsg = resp["error"]?["message"]?.string }
                    case .error(let m, _):
                        errMsg = m
                    default: break
                    }
                }
            } catch {
                status = "failed"
                errMsg = OpenAIClient.describe(error)
            }
            let last = conv.turns.count - 1
            conv.turns[last].output = done.keys.sorted().compactMap { done[$0] }
            conv.turns[last].answer = answer
            conv.turns[last].status = TurnStatus(rawValue: status) ?? .failed
            turnsOut.append([
                "q": q,
                "answer": answer,
                "status": status,
                "error": errMsg ?? NSNull(),
                "seconds": Date().timeIntervalSince(t0),
                "citations": cites,
                "searches": searches,
                "usage": usage?.any ?? NSNull(),
            ])
        }
        return ["id": k.id, "run": run, "turns": turnsOut]
    }
}
