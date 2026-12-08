import Foundation

enum AgentToolDefinition {
    static let name = "mcp__sayzen__agent_task"
    static let schema: [String: Any] = try! JSONSerialization.jsonObject(with: Data(json.utf8)) as! [String: Any]
    static let description = "Start a background Claude Code, Codex or T3 Code task, reply to (steer) an earlier task, check how tasks are going (status), stop one, or discard one and its changes. Use status for progress questions. A start may wait for the person's approval, depending on their settings."
    static let systemInstructions = """
    Background work can be sent to Claude Code, Codex or T3 Code using mcp__sayzen__agent_task. Use op status for status or progress questions (with task_id or project for one task). Up to three tasks run at once; more wait their turn. A task in a git project works on its own branch; when it finishes, its work is pushed and a pull request is opened by the project's rule, so never tell an agent to push. op stop stops a task and keeps its work; op discard stops it and throws its changes away (and closes its pull request). T3 Code tasks are threads in the T3 Code app, which owns their branch, worktree, model and permission requests: Sayzen pushes nothing for them, and can't stop or discard them (it opens them in T3 Code instead, so say so); a T3 Code task waiting for the user is answered in T3 Code. Work and answers about an earlier task go to op reply with that task_id, including later turns without the agent's name. Answer a quick question yourself; unrelated input is a new command. A successful handoff is separate from the agent's later result: never claim the work finished just because it was sent. If the user declines a handoff, say nothing was sent; do not do or retry the task yourself. If no agent is connected, direct the user to Commands → Agents. Never silently substitute a different unavailable or disconnected agent. Respect an openInApp refusal and direct the user to that app. The request comes from speech recognition: "codecs" or "code x" in the agent's place mean Codex, and "cloud code" means Claude Code; "T3", "T-3", "tee three" or "T3 code" mean T3 Code. Claude, Codex and T3 Code are never each other.
    """
    private static let json = #"""
{
  "type": "object",
  "properties": {
    "op": {
      "type": "string",
      "enum": [
        "start",
        "reply",
        "status",
        "list",
        "stop",
        "discard"
      ],
      "description": "start a new task; reply to steer or follow up an earlier task; status for how tasks are going (all, or one by task_id or project); stop to stop a running task and keep its work; discard to stop it and throw its changes away. Asking whether a task is done or how it is going is op status, never start or reply."
    },
    "agent": {
      "type": "string",
      "enum": [
        "claude",
        "codex",
        "t3"
      ],
      "description": "claude when the user says Claude or Claude Code, codex when they say Codex, t3 when they say T3 Code or T3. Leave out to use the default agent."
    },
    "title": {
      "type": "string",
      "description": "start: a 3 to 7 word label for the task in the language of the user's latest request, for example 'Reply to Mark about Thursday'."
    },
    "task": {
      "type": "string",
      "description": "start and reply: a complete brief the agent can act on without this conversation: the goal and every detail, name and date the user said. Write it in the language of the user's latest request."
    },
    "project": {
      "type": "string",
      "description": "The project, repo or folder the user named, as they said it, for example 'the API' or 'sayzen-docs'; or a path when they say where it is, for example '~/Desktop/Volplane' for 'Volplane, it's on my desktop'. For status, the project whose task to report. Leave out when none is named."
    },
    "attach_image": {
      "type": "boolean",
      "description": "true when the user refers to what is on screen, or mentions a screenshot, picture or image. Sayzen attaches the screen as it was when they spoke, or the picture they copied when they say so; never ask the user for it. Not for T3 Code, which takes no picture."
    },
    "task_id": {
      "type": "string",
      "description": "reply, status, stop, discard: the task id from status or an earlier result. Leave out to reply to the latest task of that agent."
    },
    "model": {
      "type": "string",
      "description": "start and reply: only when the user names a model for this task, as said, for example 'opus', 'sonnet', 'haiku' or a GPT or Codex model name. Leave out otherwise: the agent's default model runs. Not for T3 Code, which picks its own."
    },
    "reasoning": {
      "type": "string",
      "enum": [
        "minimal",
        "low",
        "medium",
        "high",
        "xhigh",
        "max",
        "ultra"
      ],
      "description": "start and reply: only when the user asks for more or less thinking or reasoning for this task. Leave out otherwise: the agent's default reasoning runs."
    }
  },
  "required": [
    "op"
  ]
}
"""#
}
