import Foundation

/// A session's work has a stable identity even when an instruction changes or a worker is replaced.
@MainActor final class AssistantTasks {
    struct Item {
        let id: UUID
        let number: Int
        /// The conversation session it was started in (`beginSession`).
        let session: Int
        var title: String
        var prompt: String
        var status = "queued"
        var reply = ""
        var revision = 0
        var operation = UUID()
        /// The Home turn that requested this revision. Never part of a model message or saved task.
        var homeTurn: UUID?
        var history: [[String: Any]] = []
        var tools: [[String: Any]] = []
        var agentID: String?
        var handoffRevision: Int?
        var agentGeneration: String?
        var finishedAt: Date?
        var personalResultNotice = MenuStrings(language: "en")["assistant_tasks.personal_result"]
        var usedPersonalTools: Bool { tools.contains { PersonalTools.contains($0["name"] as? String ?? "") } }
        var retainedReply: String { usedPersonalTools ? personalResultNotice : reply }
        var active: Bool { ["queued", "running", "waiting", "delegated"].contains(status) }
        var contextPayload: [String: Any] {
            var value = payload
            value["reply"] = retainedReply
            return value
        }
        var payload: [String: Any] {
            ["id": id.uuidString, "number": number, "title": title, "status": status, "reply": reply,
             "agentTaskId": agentID as Any? ?? NSNull()]
        }
    }
    struct Report {
        let id: UUID
        let revision: Int
        let number: Int
        let title: String
        let status: String
        let reply: String
        init(_ item: Item) {
            id = item.id; revision = item.revision; number = item.number
            title = item.title; status = item.status; reply = item.reply
        }
        var payload: [String: String] { ["title": title, "status": status, "result": String(reply.prefix(6_000))] }
    }
    typealias Run = (Item, @escaping @MainActor ([String: Any]) -> Void) async throws -> String
    private(set) var items: [Item] = []
    /// Each spoken conversation starts a session: its tasks are numbered from 1 again, and the island and the
    /// orchestrator's list leave out what earlier sessions finished.
    private(set) var session = 0
    private var running: [UUID: (revision: Int, task: Task<Void, Never>)] = [:]
    /// The latest report of an agent task, by task and execution, kept only where an item may still need it: for the
    /// agent task an item has, and, while a worker is running, for any agent task (a handoff still on its way may be
    /// about to say that task is its item's). Each holds only what `agentChanged` reads.
    private var agentSnapshots: [String: [String: [String: Any]]] = [:]
    var agentSnapshotCount: Int { agentSnapshots.values.reduce(0) { $0 + $1.count } }
    var language: () -> String = { MenuStrings.language(setting: nil) }
    private var words: MenuStrings { MenuStrings(language: language()) }
    var run: Run?
    var changed: (() -> Void)?
    var completed: ((Item) -> Void)?
    var cancelOperation: ((UUID) -> Void)?
    let limit: Int
    init(limit: Int = 3) { self.limit = max(1, limit) }
    var active: Bool { items.contains(where: \.active) }
    /// This session's tasks, and older ones still at work.
    var current: [Item] { items.filter { $0.active || $0.session == session } }

    func beginSession() { session += 1 }

    /// What the island shows: work under way, and what finished in this session while its conversation is on screen,
    /// or, once it's gone, a moment ago. A stopped task leaves at once; History keeps every result.
    func shown(sessionOnScreen: Bool, now: Date = Date()) -> [Item] {
        items.filter { item in
            item.active || item.status != "stopped"
                && (sessionOnScreen ? item.session == session : item.finishedAt.map { now.timeIntervalSince($0) < 12 } == true)
        }
    }

    @discardableResult func submit(title: String, prompt: String, id: UUID? = nil, homeTurn: UUID? = nil) throws -> Item {
        guard !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, prompt.count <= 65_536,
              !title.isEmpty, title.count <= 120 else { throw LocalCommandError(message: words["assistant_tasks.instruction"]) }
        let index: Int
        if let id {
            guard let found = items.firstIndex(where: { $0.id == id }) else { throw LocalCommandError(message: words["assistant_tasks.choose"]) }
            index = found
            running[id]?.task.cancel()
            cancelOperation?(items[index].operation)
            items[index].revision += 1
            items[index].operation = UUID()
            items[index].title = title
            items[index].prompt = prompt
            items[index].status = "queued"
            items[index].reply = ""
            items[index].finishedAt = nil
        } else {
            // Room is made from what earlier conversations ended: History has those, and nothing here shows them
            // again. Without it, the two-hundredth task was the last until Sayzen was quit.
            while items.count >= 200, let old = items.firstIndex(where: { !$0.active && $0.session != session }) {
                let gone = items.remove(at: old)
                forgetSnapshots(of: gone.agentID)
            }
            guard items.count < 200 else { throw LocalCommandError(message: words["assistant_tasks.limit"]) }
            let number = (current.map(\.number).max() ?? 0) + 1
            items.append(Item(id: UUID(), number: number, session: session, title: title, prompt: prompt, personalResultNotice: words["assistant_tasks.personal_result"]))
            index = items.count - 1
        }
        items[index].homeTurn = homeTurn
        let result = items[index]
        changed?(); pump()
        return result
    }

    func stop(_ id: UUID) throws {
        guard let index = items.firstIndex(where: { $0.id == id }) else { throw LocalCommandError(message: words["assistant_tasks.choose"]) }
        let wasActive = items[index].active
        items[index].revision += 1
        items[index].status = "stopped"
        items[index].finishedAt = Date()
        running[id]?.task.cancel()
        cancelOperation?(items[index].operation)
        // Kept in History like any other end (its worker no longer reports: the revision moved on). A task an agent
        // has keeps that agent's own record.
        if wasActive, items[index].agentID == nil { completed?(items[index]) }
        changed?()
    }

    func isCurrent(_ item: Item) -> Bool {
        items.contains { $0.id == item.id && $0.revision == item.revision && $0.active }
    }

    func replaceHistory(_ history: [[String: Any]], for item: Item) {
        guard let index = items.firstIndex(where: { $0.id == item.id && $0.revision == item.revision }), items[index].active else { return }
        items[index].history = history
    }

    /// The island can show a private answer while History and Activity keep only a notice.
    /// Give the requesting chat the same live answer, without adding it to its conversation history.
    func homeResults(for turn: UUID?) -> [[String: String]] {
        guard let turn else { return [] }
        return items.compactMap { item in
            guard item.homeTurn == turn, item.status == "completed", item.usedPersonalTools,
                  !item.reply.isEmpty else { return nil }
            return ["id": item.id.uuidString, "title": item.title, "reply": item.reply]
        }
    }

    func expirePersonalResults() {
        for index in items.indices where !items[index].active && items[index].usedPersonalTools {
            items[index].reply = items[index].retainedReply
            items[index].homeTurn = nil
        }
        changed?()
    }

    func toolEvent(_ event: [String: Any], item: Item) {
        guard let index = items.firstIndex(where: { $0.id == item.id && $0.revision == item.revision }), items[index].active else { return }
        let id = event["id"] as? String ?? UUID().uuidString
        var kept = event
        let name = event["name"] as? String ?? ""
        kept["result"] = StoredToolEntry.kept(event["result"] as? String ?? "", name: name)
        if PersonalTools.contains(name) { kept["input"] = [:] as [String: Any] }
        if let at = items[index].tools.firstIndex(where: { $0["id"] as? String == id }) { items[index].tools[at] = kept }
        else { items[index].tools.append(kept) }
        let op = (event["input"] as? [String: Any])?["op"] as? String ?? "start"
        if name == AgentToolDefinition.name, ["start", "reply"].contains(op), let result = event["result"] as? String,
           let object = try? JSONSerialization.jsonObject(with: Data(result.utf8)) as? [String: Any],
           (object["handoff"] as? [String: Any])?["refused"] == nil,
           let taskID = object["taskId"] as? String {
            let previous = items[index].agentID
            items[index].agentID = taskID
            if previous != taskID { forgetSnapshots(of: previous) }
            items[index].handoffRevision = item.revision
            items[index].agentGeneration = object["executionGeneration"] as? String
            // Keep only observations of the execution this instruction accepted.
            let key = items[index].agentGeneration ?? ""
            agentSnapshots[taskID] = agentSnapshots[taskID].map { snapshots in
                snapshots.filter { $0.key == key }
            }
        }
    }

    func agentChanged(_ task: [String: Any]) {
        guard let id = task["id"] as? String ?? task["taskId"] as? String else { return }
        let generation = task["executionGeneration"] as? String
        if let item = items.first(where: { $0.agentID == id }), item.handoffRevision == item.revision,
           item.agentGeneration != generation { return }
        // Separate generations also preserve an early completion until its handoff returns. An agent task no item
        // has is remembered only while a worker runs: nothing else could come to ask for it.
        if !running.isEmpty || items.contains(where: { $0.agentID == id }) {
            agentSnapshots[id, default: [:]][generation ?? ""] = task.filter { Self.observedKeys.contains($0.key) }
        }
        guard let index = items.firstIndex(where: { $0.agentID == id }), items[index].status == "delegated", items[index].agentGeneration == generation else { return }
        let state = task["status"] as? String ?? ""
        // A coding process can finish before its worktree has been delivered.
        if state == "done", task["outcome"] == nil { return }
        guard ["done", "completed", "failed", "interrupted"].contains(state) else { return }
        items[index].reply = task["finalText"] as? String ?? task["answer"] as? String ?? items[index].reply
        items[index].status = state == "interrupted" ? "stopped" : state == "done" ? "completed" : state
        items[index].finishedAt = Date()
        changed?(); completed?(items[index])
    }

    /// What `agentChanged` reads from an agent task's report.
    private static let observedKeys: Set<String> = ["id", "taskId", "executionGeneration", "status", "outcome", "finalText", "answer"]

    /// An agent task no item has any more has no report worth keeping.
    private func forgetSnapshots(of agentID: String?) {
        guard let agentID, !items.contains(where: { $0.agentID == agentID }) else { return }
        agentSnapshots[agentID] = nil
    }

    /// With no worker left that could take an agent task as its own, only the items' own agent tasks are remembered.
    private func dropUnownedSnapshots() {
        guard running.isEmpty, !agentSnapshots.isEmpty else { return }
        let owned = Set(items.compactMap(\.agentID))
        agentSnapshots = agentSnapshots.filter { owned.contains($0.key) }
    }

    func digest() -> String {
        WebSurface.json(current.map { item -> [String: Any] in
            var value = item.contextPayload
            value["reply"] = String(item.retainedReply.prefix(1_200))
            return value
        })
    }

    private func pump() {
        guard let run else { return }
        for index in items.indices where running.count < limit {
            guard items[index].status == "queued", running[items[index].id] == nil else { continue }
            items[index].status = "running"
            let item = items[index]
            let task = Task { [weak self] in
                guard let self else { return }
                do {
                    let reply = try await run(item) { [weak self] event in self?.toolEvent(event, item: item) }
                    try Task.checkCancellation()
                    guard let at = self.items.firstIndex(where: { $0.id == item.id && $0.revision == item.revision }), self.items[at].active else {
                        self.retire(item); return
                    }
                    self.items[at].reply = reply
                    self.items[at].history += [["role": "user", "content": item.prompt], ["role": "assistant", "content": self.items[at].retainedReply]]
                    self.items[at].status = self.items[at].handoffRevision == item.revision ? "delegated" : "completed"
                    if self.items[at].status == "completed" {
                        self.items[at].finishedAt = Date()
                        self.completed?(self.items[at])
                    } else if let agent = self.items[at].agentID, let snapshot = self.agentSnapshots[agent]?[self.items[at].agentGeneration ?? ""] {
                        self.agentChanged(snapshot)
                    }
                } catch {
                    if let at = self.items.firstIndex(where: { $0.id == item.id && $0.revision == item.revision }), self.items[at].active {
                        self.items[at].status = error is CancellationError ? "stopped" : "failed"
                        self.items[at].reply = error is CancellationError ? "" : error.localizedDescription
                        self.items[at].finishedAt = Date()
                        self.completed?(self.items[at])
                    }
                }
                self.retire(item)
            }
            running[item.id] = (item.revision, task)
        }
        changed?()
    }

    private func retire(_ item: Item) {
        if running[item.id]?.revision == item.revision { running[item.id] = nil }
        dropUnownedSnapshots()
        changed?(); pump()
    }

    static let name = "mcp__sayzen__assistant_task"
    static let schema: [String: Any] = ["type": "object", "properties": [
        "op": ["type": "string", "enum": ["start", "update", "list", "read", "stop"]],
        "task_id": ["type": "string"], "title": ["type": "string"], "instruction": ["type": "string"]
    ], "required": ["op"]]
    static let instructions = """
    You coordinate independent task threads. What one of your other tools here does in a moment (opening something, a quick action in an app), do directly in this turn. For each request that needs longer or independent work, use assistant_task start with a short title and a complete instruction. Start independent requests separately without waiting for them to finish. Use update with the existing task_id for a correction or follow-up; the same thread keeps its identity. Look at the session's task list to resolve references. Ask one spoken clarification only when the target genuinely remains ambiguous. Read completed results through read when asked. If a personal-data result was retained only as a note, update that task to read the source again. Stop only the task the user names. Never claim a queued or started task is finished. Acknowledge started work in one natural sentence; Sayzen already shows the tasks, so don't list them back. Internal task state is context only; never echo tool names, IDs or internal action notes in a reply. Workers do the actual research, tools and coding handoffs. Never send a task another task's private data. Local conversation controls and brief social replies do not need workers. Clicking, typing and pointing inside windows belongs only to an attended voice turn with the computer tool: never route it to a worker, script or coding agent. Opening apps, pages and files, and an app's own scripting commands, are not that.
    """
    static let workerInstructions = """
    You are Sayzen working on one task on the user's Mac. Complete this task using the tools provided, respecting their permissions. Other tasks have independent workers. Do not start unrelated work. Coding goes to the user's coding agent through agent_task; if this thread already owns an agent task, reply to that task rather than creating another. A correction may arrive after earlier actions began: inspect the current state before repeating side effects. Report what actually happened, the useful result and any blocker in plain sentences, with a short list when there are several items: the user reads it in a small panel. If a tool refuses, report it without bypassing the refusal. Open apps, pages and files and use an app's own scripting commands where the task needs them. Never use scripts, agents or tools to simulate clicks or keystrokes or operate controls in a window. For that, the user can ask in an attended voice turn. For a drafting request, return the draft itself and do not discuss saving a file unless the user asked for that. Do not claim an agent's work is complete merely because the agent accepted it.
    """
}
