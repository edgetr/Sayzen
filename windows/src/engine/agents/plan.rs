//! The step list an agent keeps while it works (Claude Code's todo list, Codex's plan), reduced to what the island
//! shows: which step it is on out of how many (`AgentPlan` in AgentRuntime.swift).

use serde_json::{json, Value};

pub const LIMIT: usize = 64;

fn status(value: Option<&Value>) -> &'static str {
    match value.and_then(Value::as_str).unwrap_or("").to_lowercase().as_str() {
        "completed" | "complete" | "done" => "completed",
        "in_progress" | "inprogress" | "in-progress" | "active" => "in_progress",
        "deleted" => "deleted",
        _ => "pending",
    }
}

fn text(value: Option<&Value>) -> String { value.and_then(Value::as_str).unwrap_or("").chars().take(200).collect() }

/// Claude Code rewrites its whole list with TodoWrite, or edits it one item at a time with TaskCreate/TaskUpdate.
/// `None` when the tool doesn't touch the plan.
pub fn claude(tool: &str, input: &Value, current: &[Value]) -> Option<Vec<Value>> {
    match tool {
        "TodoWrite" => {
            let todos = input.get("todos")?.as_array()?;
            if !todos.iter().all(Value::is_object) { return None; }
            Some(todos.iter().take(LIMIT).map(|todo| json!({
                "id": todo.get("id").and_then(Value::as_str).unwrap_or(""), "title": text(todo.get("content")), "status": status(todo.get("status")),
            })).collect())
        }
        "TaskCreate" => {
            if current.len() >= LIMIT { return Some(current.to_vec()); }
            let mut next = current.to_vec();
            next.push(json!({"id": (current.len() + 1).to_string(), "title": text(input.get("subject").or(input.get("description"))), "status": "pending"}));
            Some(next)
        }
        "TaskUpdate" => {
            let id = match input.get("taskId")? { Value::String(id) => id.clone(), Value::Number(n) if n.is_i64() => n.to_string(), _ => return None };
            let value = input.get("status")?;
            let new = status(Some(value));
            if new == "deleted" { return Some(current.iter().filter(|step| step["id"].as_str() != Some(id.as_str())).cloned().collect()); }
            Some(current.iter().map(|step| {
                let mut step = step.clone();
                if step["id"].as_str() == Some(id.as_str()) { step["status"] = new.into(); }
                step
            }).collect())
        }
        _ => None,
    }
}

/// Codex sends its whole plan with every `turn/plan/updated`.
pub fn codex(plan: &[Value]) -> Vec<Value> {
    plan.iter().take(LIMIT).enumerate()
        .map(|(index, item)| json!({"id": (index + 1).to_string(), "title": text(item.get("step")), "status": status(item.get("status"))}))
        .collect()
}

/// `{"current", "done", "total"}`: the step in progress (or the next one), counting from one. `None` without a plan.
pub fn progress(steps: &[Value]) -> Option<Value> {
    if steps.len() <= 1 { return None; }
    let done = steps.iter().filter(|s| s["status"] == "completed").count();
    let active = steps.iter().position(|s| s["status"] == "in_progress");
    Some(json!({"current": steps.len().min(active.map(|a| a + 1).unwrap_or(done + 1)), "done": done, "total": steps.len()}))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn claude_todos_and_tasks_become_steps() {
        let steps = claude("TodoWrite", &json!({"todos": [{"id": "a", "content": "Read", "status": "completed"}, {"id": "b", "content": "Fix", "status": "in_progress"},
            {"id": "c", "content": "Test", "status": "pending"}]}), &[]).unwrap();
        assert_eq!(progress(&steps), Some(json!({"current": 2, "done": 1, "total": 3})));
        let created = claude("TaskCreate", &json!({"subject": "Ship"}), &steps).unwrap();
        assert_eq!(created[3], json!({"id": "4", "title": "Ship", "status": "pending"}));
        let updated = claude("TaskUpdate", &json!({"taskId": "c", "status": "done"}), &created).unwrap();
        assert_eq!(updated[2]["status"], "completed");
        let removed = claude("TaskUpdate", &json!({"taskId": "a", "status": "deleted"}), &updated).unwrap();
        assert_eq!(removed.len(), 3);
        assert!(claude("Bash", &json!({}), &steps).is_none());
    }

    #[test]
    fn codex_plans_number_their_steps() {
        let steps = codex(&[json!({"step": "One", "status": "completed"}), json!({"step": "Two", "status": "inProgress"})]);
        assert_eq!(steps[1], json!({"id": "2", "title": "Two", "status": "in_progress"}));
        assert_eq!(progress(&steps[..1]), None);
    }
}
