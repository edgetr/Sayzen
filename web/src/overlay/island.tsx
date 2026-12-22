// The island that hangs from the notch (native window "command-modal", 576 points wide, 32–480 tall).
// It shows Commands (listening, a thinking line, the tool calls and approvals, the streamed answer), agent
// handoffs, the minimized marker while agents work, an agent's permission requests, and the notice when an agent
// finishes.
import { Fragment, StrictMode, useCallback, useEffect, useLayoutEffect, useRef, useState, type ReactNode, type Ref, type RefObject } from "react";
import { createRoot } from "react-dom/client";
import { useTranslation } from "react-i18next";
import i18n from "@/lib/i18n";
import "./overlay.css";
import { invoke, listen } from "@/lib/bridge";
import { agentNames } from "@/lib/agents";
import { folderName } from "@/lib/paths";
import { describeRepeat, type Repeat } from "@/screens/home/types";
import { FOLD_EASE, Row, Step, ToolLine, decisionMs, measurePress, primaryArgument, toolName, toolWords, type Pressed, type ToolCall } from "./activity";
import { Answer, Card, Elapsed, Island, KeyButton, Listen, Meta, Progress, Roll, formatDuration, type Ease, type TurnMemory } from "./components";
import { useInterfaceLanguage } from "./language";
import { ConversationView } from "./conversation";
import { AssistantWorkView, sessionTasks, taskWorking } from "./tasks";
import { AgentMarker, Usage } from "./marker";
import { MeetingCard, MeetingDone, MeetingMarker, MeetingOffer, MeetingStrip } from "./meeting";
import { AnnotateBar, AnnotateFailed, AnnotateResultCard, AnnotateSendCard, AnnotateWorking, useAnnotationResult, type AnnotationResult } from "./annotate";
import { capturing, currentSnapshot, setHooks, useSnapshot, type AgentPermission, type Billing, type Computer, type ComputerPractice, type Snapshot } from "./native";
import { reducedMotion } from "./stream";
import { lineParts, namedHidden, returnAnswers, shownLines } from "./approvals";

const EXIT_MS = 380;
const NOTICE_MS = 20_000;
/** An agent's answered request stays as its one-line row this long before the island moves on. */
const ROW_MS = 1_200;
/** The answer follows its content on the app's one curve (--spring), settling without overshoot; the marker too. */
const SPRING: Ease = { duration: 480, easing: "cubic-bezier(0.22, 1, 0.36, 1)" };
const MARKER_EASE: Ease = { duration: 360, easing: "cubic-bezier(0.22, 1, 0.36, 1)" };
const COMPUTER_EASE: Ease = { duration: 220, easing: "cubic-bezier(0.22, 1, 0.36, 1)" };

type Approval = {
  assistantTaskId?: string;
  requestId: string; toolCallId?: string; serverId?: string; serverName?: string; toolName?: string; toolTitle?: string; timeoutMs?: number;
  arguments?: Record<string, unknown>;
  allowsAlwaysAllow?: boolean;
  /** The held-key question's own approval, while its island is on screen: Return and Esc may answer it (native). */
  answersByKey?: boolean;
  preview?: { thumbnailDataUri?: string };
  agentPreview?: {
    op?: string; agent?: string; agentName?: string; brief?: string; title?: string; folder?: string; modelLabel?: string | null; reasoning?: string | null;
    selection?: string; selectionApp?: string | null; pageURL?: string; userWords?: string;
  };
  subject?: Subject;
};
/** What a call acts on, as native holds it (MCPBuiltinApprovalContext.subject): the shared note a write reaches, or
    the schedule a change leaves (with how it was, for a change). Such a call asks every time. */
type ScheduleShown = { title: string; prompt: string; repeat: Repeat; enabled: boolean };
type Subject =
  | { kind: "computer"; detail: string }
  | { kind: "shared_note"; op: "append" | "edit"; title: string; yours: boolean; ownerName?: string; ownerEmail?: string; adds: string; removes?: string; newTitle?: string }
  | ({ kind: "schedule"; op: "create" | "update" | "pause" | "resume" | "delete" | "run"; before?: ScheduleShown } & ScheduleShown);
type Notice = {
  id: number; taskId: string; agent?: string; agentName?: string; outcome: "finished" | "error";
  /** Sayzen's own notes (agent "sayzen"): from the pulse or a schedule, and whether the pulse found nothing new. */
  source?: "pulse" | "schedule"; quiet?: boolean;
  taskTitle?: string; summary?: string; line?: string; answer?: string; folder?: string; canOpen?: boolean; modelLabel?: string;
  durationMs?: number; iconUrl?: string; billing?: Billing;
};
type ReplyKey = { keys?: string[]; press?: boolean; doubleTap?: boolean } | null;
type TaskRow = { id: string; agent?: string; title?: string; project?: string };
/** A tool call as native reports it (WebCoordinator.toolEvent). */
type ToolEvent = {
  id?: string; name?: string; serverId?: string; toolName?: string; toolTitle?: string; arguments?: Record<string, unknown>;
  payload?: { content?: Array<{ type?: string; text?: string }> };
};
/** The current turn's tool calls, and the approvals they asked for (kept so an answered card can fold). */
type Calls = { turn: string; list: ToolCall[]; requests: Record<string, Approval> };
/** An agent's request just answered, folding into its row. */
type Decided = { permission: AgentPermission; pressed: Pressed };

/** A plain tool approval (not a task for an agent, not a picture) is asked in the answer, where its line is. */
const asksInLog = (approval: Approval) => !approval.agentPreview && !approval.preview && approval.subject?.kind !== "computer";
/** Starting or replying to an agent task has its own cards (the task, the handoff), so it gets no line; looking at,
    stopping or discarding one is a line like any tool, and a discard is asked there. */
const hasLine = (call: ToolCall) => !(call.serverId === "sayzen" && call.toolName === "agent_task" && !["status", "list", "stop", "discard"].includes(String(call.args?.op)));
const callId = (approval: Approval) => approval.toolCallId ?? approval.requestId;
const firstLine = (text: string) => text.split("\n").find(line => line.trim())?.trim() ?? "";

function useEvent<T>(name: string, handler: (payload: T) => void) {
  const latest = useRef(handler);
  latest.current = handler;
  useEffect(() => listen<T>(name, payload => latest.current(payload)), [name]);
}

/**
 * On a screen without a notch the island is native Liquid Glass (IslandGlass.swift): this tells native where the
 * island's body is, every frame while it moves or morphs, and rests once nothing has changed for a few frames. A
 * change of `wake` (what the island shows, where it hangs), a resize of its body, or a new epoch (native cleared the
 * glass) wakes it.
 */
function useIslandGlass(enabled: boolean, epoch: number, wake: string) {
  const kick = useRef<() => void>(() => {});
  const generation = useRef(epoch);
  generation.current = epoch;
  useEffect(() => {
    if (!enabled) { invoke("island_glass", {}).catch(() => {}); return; }
    let frame = 0, still = 0, last = "";
    const round = (value: number) => Math.round(value * 2) / 2;
    const report = () => {
      const body = document.querySelector<HTMLElement>(".sz-island-body"), island = body?.parentElement;
      let shape: Record<string, number> | null = null;
      if (body && island) {
        const box = body.getBoundingClientRect(), style = getComputedStyle(body);
        const opacity = Number(getComputedStyle(island).opacity) * Number(style.opacity);
        shape = { x: round(box.x), y: round(box.y), width: round(box.width), height: round(box.height),
                  radius: round(parseFloat(style.borderTopLeftRadius) || 0), opacity: Math.round(opacity * 100) / 100 };
      }
      const key = `${generation.current}:${JSON.stringify(shape)}`;
      if (key === last) return false;
      last = key; invoke("island_glass", shape ? { island: shape } : {}).catch(() => {});
      return true;
    };
    const tick = () => {
      const moving = !!document.querySelector(".sz-island-body")?.getAnimations().length;
      if (report() || moving) still = 0; else still++;
      frame = still < 20 ? requestAnimationFrame(tick) : 0;
    };
    kick.current = () => { still = 0; if (!frame) frame = requestAnimationFrame(tick); };
    // Content that grows on its own (an answer's buttons arriving later) wakes it too.
    const body = document.querySelector(".sz-island-body");
    const resized = new ResizeObserver(() => kick.current());
    if (body) resized.observe(body);
    kick.current();
    return () => { cancelAnimationFrame(frame); resized.disconnect(); kick.current = () => {}; };
  }, [enabled]);
  useEffect(() => kick.current(), [wake, epoch]);
}

function IslandPage() {
  const { t } = useTranslation("overlay");
  const snapshot = useSnapshot();
  useInterfaceLanguage();

  const [toolApproval, setApproval] = useState<Approval | null>(null);
  // The protected detail and the island snapshot arrive independently. A turn change must neither
  // discard an early card nor let an old card answer a later request.
  const [computerCard, setComputerCard] = useState<Approval | null>(null);
  const closedRequest = useRef<string | null>(null);
  const [stopping, setStopping] = useState(false);
  const [answered, setAnswered] = useState<{ id: string; failed: boolean } | null>(null);
  const pending = snapshot.computer?.requestId;
  const replying = !!pending && pending === answered?.id;
  const approval = snapshot.computer
    ? (!stopping && !replying && pending && pending === computerCard?.requestId ? computerCard : null)
    : toolApproval;
  const approvalRef = useRef(approval);
  approvalRef.current = approval;
  // Drop the prior window's details as soon as the native request changes. Keep a new event
  // that arrived just before its matching snapshot.
  const previousRequest = useRef(pending);
  useEffect(() => {
    const previous = previousRequest.current;
    previousRequest.current = pending;
    if (previous && previous !== pending) setComputerCard(current => current?.requestId === previous ? null : current);
  }, [pending]);
  useEffect(() => { if (!snapshot.computer) setStopping(false); }, [snapshot.computer]);
  const [notice, setNotice] = useState<{ notice: Notice; replyKey: ReplyKey } | null>(null);
  const [tasks, setTasks] = useState<Record<string, TaskRow>>({});
  const [calls, setCalls] = useState<Calls>({ turn: "", list: [], requests: {} });
  const [decided, setDecided] = useState<Decided | null>(null);
  const [leaving, setLeaving] = useState(false);
  const turn = useRef(snapshot.turnId);
  // While agents work the island stays at the notch as their marker, so instead of folding away it moves
  // straight into that state.
  const agentsWorking = useRef(false);
  agentsWorking.current = !!snapshot.computer || snapshot.agentsWorking.length > 0 || snapshot.assistantTasks.some(taskWorking);
  const noticeReported = useRef<number | null>(null);

  // What this turn's answer has done so far: when it started thinking, when its first words came, when each word
  // was let out. A new turn starts a new record.
  const memory = useRef<TurnMemory>({ turn: snapshot.turnId, clock: { at: [] } });
  if (memory.current.turn !== snapshot.turnId) memory.current = { turn: snapshot.turnId, clock: { at: [] } };
  const turnMemory = memory.current;
  if (snapshot.mode === "command" && !snapshot.modelPreparing) {
    if (snapshot.answer) turnMemory.firstTextAt ??= performance.now();
    else if ((snapshot.phase === "thinking" || snapshot.phase === "transcribing") && !capturing(snapshot)) turnMemory.thinkingAt ??= performance.now();
  }

  useEffect(() => { invoke("mark_command_modal_webview_ready").catch(() => {}); }, []);

  // A new turn starts clean.
  useEffect(() => {
    if (snapshot.turnId === turn.current) return;
    turn.current = snapshot.turnId;
    setApproval(null);
  }, [snapshot.turnId]);

  // Native asks the island to go: fold it back into the notch, then acknowledge.
  useEffect(() => {
    setHooks({ leave: done => {
      if (agentsWorking.current) { done(); return; }
      setLeaving(true); setTimeout(() => { done(); setLeaving(false); }, EXIT_MS);
    } });
  }, []);
  useEffect(() => { if (snapshot.phase !== "idle" && snapshot.mode === "command") setLeaving(false); }, [snapshot.phase, snapshot.mode]);

  // Tool calls of the current turn, one line each. Events carry no turn, so they join the turn native is on.
  const updateCalls = useCallback((change: (current: Calls) => Calls) => {
    const turnId = currentSnapshot().turnId;
    setCalls(current => change(current.turn === turnId ? current : { turn: turnId, list: [], requests: {} }));
  }, []);
  const track = useCallback((event: ToolEvent, status: ToolCall["status"]) => {
    if (!event?.id) return;
    const id = event.id, now = performance.now();
    const error = status === "failed" ? firstLine(event.payload?.content?.find(part => part.type === "text")?.text ?? "").replace(/^error:\s*/i, "").slice(0, 200) : "";
    updateCalls(current => {
      const known = current.list.find(call => call.id === id);
      const call: ToolCall = known
        ? { ...known, status, endedAt: status === "running" ? undefined : now, reason: error || undefined }
        : { id, serverId: event.serverId ?? "", toolName: event.toolName ?? event.name ?? "", title: event.toolTitle ?? event.toolName ?? event.name ?? "",
            args: event.arguments ?? {}, status, startedAt: now, endedAt: status === "running" ? undefined : now, reason: error || undefined };
      return { ...current, list: known ? current.list.map(item => (item.id === id ? call : item)) : [...current.list, call] };
    });
  }, [updateCalls]);
  useEvent<ToolEvent>("command-tool-call-started", event => track(event, "running"));
  useEvent<ToolEvent>("command-tool-call-finished", event => track(event, "done"));
  useEvent<ToolEvent>("command-tool-call-failed", event => track(event, "failed"));

  // Approvals expire natively; mirror the timeout so a stale card never lingers. A plain tool approval is shown
  // in place of its tool's line (a line is added if its call was not reported first).
  useEvent<Approval>("command-tool-approval-requested", payload => {
    if (!payload?.requestId) return;
    if (payload.subject?.kind === "computer") {
      if (stopping || payload.requestId === answered?.id || payload.requestId === closedRequest.current) return;
      const active = currentSnapshot().computer?.requestId;
      // Ignore a delayed replay rather than replacing the matching card on screen.
      setComputerCard(current => current && current.requestId === active && payload.requestId !== active ? current : payload);
      return;
    }
    setApproval(payload);
    if (!asksInLog(payload)) return;
    const id = callId(payload);
    updateCalls(current => {
      const requests = { ...current.requests, [id]: payload };
      if (current.list.some(call => call.id === id)) return { ...current, requests };
      return { ...current, requests, list: [...current.list, { id, serverId: payload.serverId ?? "", toolName: payload.toolName ?? "",
        title: payload.toolTitle ?? payload.toolName ?? "", args: payload.arguments ?? {}, status: "running", startedAt: performance.now() }] };
    });
  });
  useEvent<{ requestId: string }>("command-tool-approval-closed", payload => {
    closedRequest.current = payload.requestId;
    if (approvalRef.current?.requestId === payload.requestId) approvalRef.current = null;
    setComputerCard(current => current?.requestId === payload.requestId ? null : current);
  });
  useEffect(() => {
    if (!toolApproval) return;
    const timer = setTimeout(() => setApproval(current => (current === toolApproval ? null : current)), toolApproval.timeoutMs ?? 60_000);
    return () => clearTimeout(timer);
  }, [toolApproval]);
  useEffect(() => {
    if (!computerCard) return;
    const timer = setTimeout(() => setComputerCard(current => current === computerCard ? null : current), computerCard.timeoutMs ?? 60_000);
    return () => clearTimeout(timer);
  }, [computerCard]);
  const stopComputer = () => {
    approvalRef.current = null;
    setStopping(true);
    setComputerCard(null);
    return invoke<boolean>("computer_stop");
  };
  const changingAttachment = useRef(false);
  // The cards whose detail has been seen to its end (it all fits, or it was scrolled there): only those can be
  // allowed, so nothing an approval allows stays below its fold.
  const seen = useRef(new Set<string>());
  const onSeen = useCallback((key: string, value: boolean) => { if (value) seen.current.add(key); else seen.current.delete(key); }, []);
  // An answer goes to the approval its card shows, and only while that one is still waiting: a card folding away,
  // or one a newer approval replaced, answers nothing.
  const respond = useCallback((requestId: string, decision: "allow_once" | "always_allow" | "deny") => {
    if (changingAttachment.current && decision !== "deny") return;
    const current = approvalRef.current;
    if (!current || current.requestId !== requestId) return;
    if (decision !== "deny" && !seen.current.has(`approval:${requestId}`)) return;
    if (current.subject?.kind === "computer") {
      if (decision === "always_allow" || currentSnapshot().computer?.requestId !== requestId) return;
      approvalRef.current = null;
      setComputerCard(null);
      setAnswered({ id: requestId, failed: false });
      invoke("respond_mcp_tool_approval", { requestId, decision }).catch(() => {
        setAnswered(last => last?.id === requestId ? { ...last, failed: true } : last);
      });
      return;
    }
    invoke("respond_mcp_tool_approval", { requestId: current.requestId, decision }).catch(() => {});
    // The decision is sent at once; the card then folds into its line, so note how it looked when the key went.
    if (asksInLog(current)) {
      const id = callId(current);
      const pressed: Pressed = { at: performance.now(), allow: decision !== "deny", choice: decision, from: reducedMotion() ? null : measurePress(decision) };
      updateCalls(value => ({ ...value, list: value.list.map(call => (call.id === id ? { ...call, pressed } : call)) }));
    }
    setApproval(null);
  }, [updateCalls]);
  // A running agent's request is shown when nothing more immediate (an approval, a live command) is.
  const commandActive = snapshot.mode === "command" && snapshot.phase !== "idle" && !snapshot.modelPreparing;
  const permission = !approval && !commandActive ? snapshot.agentPermission : null;
  const permissionRef = useRef(permission);
  permissionRef.current = permission;
  // An agent's request is answered from its own card, once: the request answered a moment ago, still flashing as it
  // folds, can't answer the one that took its place in the queue.
  const answeredPermission = useRef<string | null>(null);
  const respondPermission = useCallback((request: AgentPermission, decision: "allow" | "always" | "deny") => {
    if (permissionRef.current?.id !== request.id || answeredPermission.current === request.id) return;
    if (decision !== "deny" && !seen.current.has(`permission:${request.id}`)) return;
    answeredPermission.current = request.id;
    invoke("respond_agent_permission", { id: request.id, decision }).catch(() => {});
    setDecided({ permission: request, pressed: { at: performance.now(), allow: decision !== "deny", choice: decision, from: reducedMotion() ? null : measurePress(decision) } });
  }, []);
  // A plain approval during a live command shows only in that command's answer, as its call's line: one from
  // elsewhere (a paused conversation), or one while the command is still listening, isn't on screen.
  const listeningNow = commandActive && (snapshot.phase === "preparing" || snapshot.phase === "listening" || capturing(snapshot));
  const approvalShown = !!approval && (!(commandActive && asksInLog(approval))
    || (!listeningNow && calls.turn === snapshot.turnId && calls.list.some(call => call.id === callId(approval))));
  const annotation = useAnnotationResult(snapshot.annotate);
  const annotationRef = useRef(annotation);
  annotationRef.current = annotation;
  // Send answers the card on screen: native sends only if that card is still the current one.
  const sendAnnotation = useCallback(() => {
    const shown = annotationRef.current;
    if (shown) invoke("annotate_send", { result: shown.id, revision: shown.revision ?? -1 }).catch(() => {});
  }, []);
  const backAnnotation = useCallback(() => { invoke("annotate_back").catch(() => {}); }, []);
  // Enter and Esc answer only the held-key question's own approval while it is on screen (native says which, and
  // checks again): the person has just asked and is looking at its answer. Every other approval, an agent's request
  // and Annotate's send card are clicked, so a key typed into another app answers nothing. The island names the card
  // it shows; a key answers only that card, Enter once the card has been on screen long enough to read.
  const keyed = approvalShown && approval?.answersByKey === true && approval.subject?.kind !== "computer" ? approval.requestId : null;
  const keyedShown = useRef<{ requestId: string; since: number } | null>(null);
  useLayoutEffect(() => { keyedShown.current = keyed ? { requestId: keyed, since: performance.now() } : null; }, [keyed]);
  useEffect(() => { invoke("set_island_confirmation", keyed ? { active: true, requestId: keyed } : { active: false }).catch(() => {}); }, [keyed]);
  useEvent<{ requestId?: string } | null>("island-confirm", key => {
    const shown = keyedShown.current;
    if (shown && returnAnswers(shown, key, performance.now())) respond(shown.requestId, "allow_once");
  });
  useEvent<{ requestId?: string } | null>("island-decline", key => {
    const shown = keyedShown.current;
    if (shown && key?.requestId === shown.requestId) respond(shown.requestId, "deny");
  });
  // An answered request shows as its row, then gives way: sooner when another request is already waiting.
  const nextWaiting = !!snapshot.agentPermission && snapshot.agentPermission.id !== decided?.permission.id;
  useEffect(() => {
    if (!decided) return;
    const hold = (nextWaiting ? decisionMs : ROW_MS) - (performance.now() - decided.pressed.at);
    const timer = setTimeout(() => setDecided(current => (current === decided ? null : current)), Math.max(0, hold));
    return () => clearTimeout(timer);
  }, [decided, nextWaiting]);

  // Agent tasks, for titles and projects on cards.
  useEvent<TaskRow>("agent-task-updated", row => { if (row?.id) setTasks(current => ({ ...current, [row.id]: row })); });

  // Notices.
  const endNotice = useCallback((id: number, animate: boolean) => {
    const finish = () => {
      setNotice(current => (current?.notice.id === id ? null : current));
      noticeReported.current = null;
      invoke("island_notice_ended", { id }).catch(() => {});
    };
    if (!animate || agentsWorking.current) return finish();
    setLeaving(true);
    setTimeout(() => { finish(); setLeaving(false); }, EXIT_MS);
  }, []);
  useEvent<{ notice: Notice; replyKey?: ReplyKey }>("island-notice-show", payload => {
    if (!payload?.notice) return;
    noticeReported.current = null;
    setLeaving(false);
    setNotice({ notice: payload.notice, replyKey: payload.replyKey ?? null });
  });
  useEvent<{ id: number }>("island-notice-leave", ({ id }) => endNotice(id, true));
  useEvent<{ id: number }>("island-notice-dismiss", ({ id }) => endNotice(id, false));
  useEvent<{ id: number }>("island-notice-continue", ({ id }) => {
    setNotice(current => (current?.notice.id === id ? null : current));
    noticeReported.current = null;
  });
  // The notice stays 20 seconds; hovering pauses the countdown and leaving resumes it.
  const [hovering, setHovering] = useState(false);
  const remaining = useRef(NOTICE_MS);
  const noticeKey = notice?.notice.id;
  useEffect(() => { remaining.current = NOTICE_MS; }, [noticeKey]);
  useEffect(() => {
    if (noticeKey === undefined || hovering) return;
    const started = performance.now();
    const timer = setTimeout(() => endNotice(noticeKey, true), remaining.current);
    return () => { clearTimeout(timer); remaining.current = Math.max(0, remaining.current - (performance.now() - started)); };
  }, [noticeKey, hovering, endNotice]);

  // Once an agent has the task the island folds straight into the marker at the notch; resting the pointer on the
  // marker brings the task's card back.
  const handoffTask = snapshot.phase === "answer" ? snapshot.handoff?.taskId : undefined;
  useEffect(() => {
    if (!handoffTask || snapshot.handoff?.refused) return;
    invoke("close_command_modal").catch(() => {});
  }, [handoffTask, snapshot.handoff?.refused]);

  const dismissNotice = useCallback(() => { if (notice) endNotice(notice.notice.id, true); }, [notice, endNotice]);
  // The picture going to an agent can be taken off before sending; native drops it from the pending request.
  const removeAttachment = useCallback((field: "picture" | "selection" | "pageURL" | "userWords") => {
    const current = approvalRef.current;
    if (!current || changingAttachment.current) return;
    changingAttachment.current = true;
    invoke(field === "picture" ? "remove_agent_task_picture" : "remove_agent_task_context", { requestId: current.requestId, ...(field === "picture" ? {} : { field }) })
      .then(() => setApproval(value => value?.requestId !== current.requestId ? value : field === "picture"
        ? { ...value, preview: undefined, arguments: { ...value.arguments, attach_image: false } }
        : { ...value, agentPreview: { ...value.agentPreview, [field]: undefined } }))
      .catch(() => {}).finally(() => { changingAttachment.current = false; });
  }, []);
  // A meeting's offer or its finished note is asked about; it comes before the assistant's work.
  const meetingCard = snapshot.meeting?.state === "offer" || snapshot.meeting?.state === "done";
  // Tasks with no conversation on screen: the marker at the notch, and their rail while the pointer rests on it.
  // A conversation shows its own words, tools and reply, with its tasks under its top line.
  const taskView = !snapshot.computer && !snapshot.computerPractice && !approval && !permission && !notice && !meetingCard && !snapshot.annotate && !capturing(snapshot) && !snapshot.modelPreparing &&
    !snapshot.conversation && snapshot.assistantTasks.length > 0;
  const chosen: View | null = taskView ? { key: "assistant", compact: !snapshot.agentsExpanded, ease: MARKER_EASE, node: <AssistantWorkView snapshot={snapshot} t={t} /> }
    : chooseView({ snapshot, approval, permission, decided, notice, tasks, calls, memory: turnMemory, respond, respondPermission, onSeen, dismissNotice, removeAttachment,
                   annotation, sendAnnotation, backAnnotation, t });
  // A recording never goes out of sight: whatever else takes the island keeps Recording, the time and Stop under it.
  const recording = snapshot.meeting?.state === "recording" ? snapshot.meeting : null;
  const content: View | null = chosen && recording && !chosen.key.startsWith("meeting")
    ? { ...chosen, ease: chosen.ease ?? MARKER_EASE, node: (
      <div className="sz-with-meeting">
        {chosen.node}
        {/* A marker alone lets clicks through to the menu bar; a conversation or a live command takes them. */}
        <MeetingStrip meeting={recording} compact={chosen.compact} stop={!chosen.compact || !!snapshot.conversation || commandActive} t={t} />
      </div>
    ) }
    : chosen;
  // Stop has a fixed position above the answer, including when the card changes, or the answer goes away.
  // Keep only the content keyed by request so a new approval always starts at the top.
  const practice = snapshot.computerPractice;
  const listening = snapshot.conversation?.phase === "listening" && !snapshot.conversation.thinking && !snapshot.conversation.speaking;
  const inConversation = content?.key.startsWith("conversation:");
  const canPractice = practice && !snapshot.computer && !approval && !recording && !capturing(snapshot) && !snapshot.modelPreparing
    && (!content || inConversation || (content.key.startsWith("answer:") && snapshot.phase === "answer"));
  const view: View | null = snapshot.computer ? { key: "computer", ease: COMPUTER_EASE, node: (
    <div className="sz-computer">
      <ComputerStrip computer={snapshot.computer} t={t} stop={stopComputer} stopping={stopping}
        status={replying ? (answered?.failed ? "reply_failed" : "replying") : snapshot.computer.phase === "waiting" && !approval ? "loading" : snapshot.computer.phase} />
      {content && <div className="sz-computer-content" key={content.key}>{content.node}</div>}
    </div>
  ) } : canPractice ? { key: content?.key ?? "practice", ease: MARKER_EASE, node: (
    <div className="sz-with-practice">
      {content?.node}
      {(!inConversation || listening) && <PracticeHint practice={practice} listening={listening} t={t} />}
    </div>
  ) } : content;

  // Keep showing the last content while folding away.
  const lastView = useRef<View | null>(null);
  // Don't keep a picture, a window title or the approval arguments in a hidden island.
  if (view) lastView.current = snapshot.computer || approval?.subject?.kind === "computer" ? null : view;
  const shown = view ?? lastView.current;

  // Report the island's height so native sizes the window around it.
  // offsetHeight ignores the open/close scale, so the window gets the island's real size.
  const surface = useRef<HTMLDivElement>(null);
  const reported = useRef("");
  const visible = !!view;
  const noticeId = notice?.notice.id ?? null;
  useLayoutEffect(() => {
    const element = surface.current;
    if (!element || !visible) return;
    const report = () => {
      // The window fits whichever is taller: the island as drawn (mid-animation) or its content at rest.
      const content = element.querySelector<HTMLElement>(".sz-island-content");
      const style = getComputedStyle(element);
      const rest = content ? content.offsetHeight + parseFloat(style.paddingTop) + parseFloat(style.paddingBottom) : 0;
      const height = Math.max(element.offsetHeight, rest);
      const key = `${noticeId ?? ""}:${height}`;
      if (reported.current === key) return;
      reported.current = key;
      if (noticeId === null) invoke("resize_command_modal", { height }).catch(() => {});
      else if (noticeReported.current !== noticeId) {
        noticeReported.current = noticeId;
        invoke("island_notice_ready", { id: noticeId, height }).catch(() => {});
      } else invoke("resize_command_modal", { height, noticeId }).catch(() => {});
    };
    report();
    const observer = new ResizeObserver(report);
    observer.observe(element);
    const content = element.querySelector(".sz-island-content");
    if (content) observer.observe(content);
    return () => observer.disconnect();
  }, [visible, noticeId, shown?.key]);

  // Native watches the pointer over the marker (which lets clicks through), so it needs the marker's drawn size.
  const markerShown = (shown?.key === "agents" || shown?.key === "assistant" || shown?.key === "meeting") && visible;
  useLayoutEffect(() => {
    const marker = markerShown ? surface.current?.querySelector<HTMLElement>(".sz-compact") : null;
    if (!marker) return;
    const report = () => {
      // A meeting's line under the marker counts as the marker: resting on it opens the island, where Stop is.
      const strip = surface.current?.querySelector<HTMLElement>(".sz-meeting-strip.compact")?.getBoundingClientRect();
      const own = marker.getBoundingClientRect();
      const inner = strip ? { width: Math.max(own.width, strip.width), height: strip.bottom - own.top, top: own.top } : own;
      const box = surface.current?.getBoundingClientRect();
      // Under a notch the marker reaches up to the screen's edge; a glass one starts below the menu bar, and only the
      // marker itself (not the gap above it) counts as resting on it.
      const top = snapshot.islandGlass && box ? Math.max(0, Math.round(inner.top - box.top)) : 0;
      const height = snapshot.islandGlass ? inner.height : box?.height || inner.height;
      invoke("island_marker", { width: Math.round(inner.width), height: Math.round(height), top }).catch(() => {});
    };
    report();
    const observer = new ResizeObserver(report);
    observer.observe(marker);
    const strip = surface.current?.querySelector(".sz-meeting-strip.compact");
    if (strip) observer.observe(strip);
    return () => observer.disconnect();
  }, [markerShown, shown?.compact, snapshot.islandGlass, !!recording]);

  // Content starts below the hardware notch; glass has none to clear, so only the marker keeps a capsule's height.
  const notch = snapshot.islandGlass ? (shown?.compact ? 30 : 4) : Math.max(32, snapshot.notchHeight);
  // What can move or reshape the island wakes the measuring; a snapshot that changes none of it (voice levels, a
  // streamed word: the body's own resize is watched) doesn't.
  useIslandGlass(snapshot.islandGlass, snapshot.islandGlassEpoch, `${shown?.key}|${visible}|${leaving}|${shown?.compact}|${notch}|${snapshot.notchWidth}|${snapshot.menuBarHeight}`);
  return (
    <div className="sz-surface" ref={surface} onMouseEnter={() => setHovering(true)} onMouseLeave={() => setHovering(false)}>
      <Island on={!!view && (!leaving || !!snapshot.computer)} compact={shown?.compact} notch={notch} notchWidth={snapshot.notchWidth} glass={snapshot.islandGlass} viewKey={shown?.key} ease={shown?.ease} immediate={!!snapshot.computer}>{shown?.node}</Island>
    </div>
  );
}

/** What the island shows. `key` names the state, so a change of state animates from one shape to the next;
    `ease` eases the island to each new size within the state. */
type View = { key: string; node: ReactNode; compact?: boolean; ease?: Ease };
type T = (key: string, values?: Record<string, unknown>) => string;

/** The practice file is the user's explicit request for a hint. No reminders in other windows. */
function PracticeHint({ practice, listening, t }: { practice: ComputerPractice; listening: boolean; t: T }) {
  const [busy, setBusy] = useState(false);
  const [failed, setFailed] = useState(false);
  const start = async () => {
    setBusy(true);
    try { setFailed(!await invoke<boolean>("computer_practice_start")); }
    catch { setFailed(true); }
    finally { setBusy(false); }
  };
  const close = () => invoke("computer_practice_close").catch(() => {});
  const phrase = i18n.getFixedT(null, "settings")(`computer.${practice.step}`);
  return (
    <div className="sz-practice">
      <div role="status">
        <span>{t("computer.sample")}</span>
        {!listening && practice.shortcut && <span>{practice.shortcut}</span>}
        <p>{failed ? t("computer.failed") : phrase}</p>
      </div>
      {!listening && <KeyButton primary disabled={busy} onClick={start}>{t("computer.talk")}</KeyButton>}
      <KeyButton onClick={close}>{t("dismiss")}</KeyButton>
    </div>
  );
}

function ComputerStrip({ computer, t, stop, stopping, status }: {
  computer: Computer; t: T; stop: () => Promise<boolean>; stopping: boolean; status: string;
}) {
  const [failed, setFailed] = useState(false);
  // Keep Stop usable if the bridge stalls, with the independent Escape shortcut still in sight.
  useEffect(() => {
    if (!stopping) return;
    const timer = window.setTimeout(() => setFailed(true), 1500);
    return () => window.clearTimeout(timer);
  }, [stopping]);
  const cancel = () => { stop().then(ok => { if (!ok) setFailed(true); }, () => setFailed(true)); };
  return (
    <div className="sz-computer-strip" data-stationary>
      <div role="status">
        <bdi title={namedHidden(computer.app)}>{namedHidden(computer.app)}</bdi>
        {computer.background && <span>{t("computer.background")}</span>}
        <span>{!stopping && status === "verified" && computer.points
          ? t("computer.size_verified", { size: computer.points })
          : t(`computer.${stopping ? (failed ? "stop_failed" : "stopping") : status}`)}</span>
      </div>
      <span className="sz-label">{t(failed ? "computer.retry" : "computer.escape")}</span>
      <button type="button" className="sz-button" aria-label={t("computer.stop")}
        onPointerDown={event => { if (event.isPrimary && event.button === 0) cancel(); }}
        onClick={event => { if (!event.detail) cancel(); }}>{t("stop")}</button>
    </div>
  );
}

/** Key names are English ("Right ⌘"); lang="en" keeps them uppercased the English way. */
function replyHint(replyKey: ReplyKey, t: T): ReactNode {
  if (!replyKey?.keys?.length) return undefined;
  const kind = replyKey.press ? "press" : replyKey.doubleTap ? "double" : "hold";
  return <span className="sz-hint">{t(`reply_${kind}_before`)} {replyKey.keys.map(key => <kbd key={key} lang="en">{key}</kbd>)} {t(`reply_${kind}_after`)}</span>;
}

/** Every argument of a tool call, in full and one per line (the block scrolls), so an approval always shows exactly
    what it allows. The argument that says what the call is about is marked, so it can slide into the call's line
    once answered. */
function ArgumentLines({ args, box, t }: { args?: Record<string, unknown>; box?: Ref<HTMLPreElement>; t: T }) {
  const entries = Object.entries(args ?? {}).filter(([key]) => !key.startsWith("_"));
  if (!entries.length) return null;
  const primary = primaryArgument(args ?? {});
  return (
    <pre className="sz-command" ref={box}>
      {entries.map(([key, value], index) => {
        const text = <Exact text={typeof value === "string" ? value : JSON.stringify(value)} t={t} />;
        return <Fragment key={key}>{index ? "\n" : ""}<Exact text={key} t={t} />: {key === primary ? <span className="sz-val">{text}</span> : text}</Fragment>;
      })}
    </pre>
  );
}

/** A value exactly as it would be used, with nothing hidden in it (approvals.ts): a character that draws nothing or
    changes the order text is drawn in is named by its code point, and a long run of empty lines is counted. */
function Exact({ text, t }: { text: string; t: T }) {
  return <>{shownLines(text).map((line, index) => (
    <Fragment key={index}>{index ? "\n" : ""}{typeof line === "string"
      ? lineParts(line).map((part, at) => <Fragment key={at}>{"hidden" in part ? <span className="sz-hidden">{part.hidden}</span> : part.text}</Fragment>)
      : <span className="sz-gap">{t("empty_lines", { count: line.empty })}</span>}</Fragment>
  ))}</>;
}

/**
 * A long detail scrolls inside its box and fades at the bottom while there is more below. It counts as seen once its
 * end has been in view (at once when it all fits): what allows waits for that, so nothing an approval allows stays
 * below the fold. `key` names the card; `onSeen` tells the island, whose keys wait for it too.
 */
function useSeenToEnd<E extends HTMLElement>(key: string, onSeen: (key: string, seen: boolean) => void, ready = true) {
  const ref = useRef<E>(null);
  const [state, setState] = useState({ key, seen: false });
  useLayoutEffect(() => {
    if (!ready) return;
    const element = ref.current;
    if (!element) { setState({ key, seen: true }); return; }
    let reached = false, reachedHeight = 0;
    const update = () => {
      const more = !element.clientHeight || element.scrollTop + element.clientHeight < element.scrollHeight - 2;
      element.classList.toggle("more", more);
      // Grown since its end was seen (a panel opened, more arrived): it has to be seen to its new end. What shrank
      // (an attachment removed) lowers the mark, so growing back past it counts too.
      if (reached) reachedHeight = Math.min(reachedHeight, element.scrollHeight);
      if (reached && element.scrollHeight > reachedHeight + 2) reached = false;
      if (!reached && !more) { reached = true; reachedHeight = element.scrollHeight; }
      setState(current => (current.key === key && current.seen === reached ? current : { key, seen: reached }));
    };
    update();
    const observer = new ResizeObserver(update);
    observer.observe(element);
    for (const child of element.children) observer.observe(child);
    element.addEventListener("scroll", update, { passive: true });
    return () => { observer.disconnect(); element.removeEventListener("scroll", update); };
  }, [key, ready]);
  const seen = ready && state.key === key && state.seen;
  useEffect(() => { onSeen(key, seen); }, [key, seen, onSeen]);
  useEffect(() => () => onSeen(key, false), [key, onSeen]);
  return [ref, seen] as const;
}

/** What the account has left (5-hour and weekly windows) on a subscription, or what an API run cost. */
function billingText(billing: Billing | null | undefined, t: T): string[] {
  if (!billing) return [];
  if (billing.kind === "api") return [`$${billing.costUsd < 0.01 ? billing.costUsd.toFixed(3) : billing.costUsd.toFixed(2)}`];
  return [billing.fiveHour !== undefined ? t("usage_five_hour", { value: Math.round(billing.fiveHour) }) : "",
          billing.weekly !== undefined ? t("usage_week", { value: Math.round(billing.weekly) }) : ""].filter(Boolean);
}

/** The marker's usage: the first window left on a subscription, or the cost so far, its number rolling. */
function usageNode(billing: Billing | null | undefined, t: T): ReactNode {
  if (!billing) return undefined;
  if (billing.kind === "api") return <span className="sz-usage"><Roll value={billingText(billing, t)[0]} /></span>;
  const [key, value] = billing.fiveHour !== undefined ? ["usage_five_hour", billing.fiveHour] : billing.weekly !== undefined ? ["usage_week", billing.weekly] : [];
  return key ? <Usage text={mark => t(key, { value: mark })} value={String(Math.round(value as number))} /> : undefined;
}

type Respond = (requestId: string, decision: "allow_once" | "always_allow" | "deny") => void;
type RespondPermission = (request: AgentPermission, decision: "allow" | "always" | "deny") => void;
type OnSeen = (key: string, seen: boolean) => void;

function chooseView({ snapshot, approval, permission, decided, notice, tasks, calls, memory, respond, respondPermission, onSeen, dismissNotice, removeAttachment,
                      annotation, sendAnnotation, backAnnotation, t }: {
  snapshot: Snapshot; approval: Approval | null; permission: AgentPermission | null; decided: Decided | null;
  notice: { notice: Notice; replyKey: ReplyKey } | null; tasks: Record<string, TaskRow>; calls: Calls; memory: TurnMemory;
  respond: Respond; respondPermission: RespondPermission; onSeen: OnSeen; dismissNotice: () => void;
  removeAttachment: (field: "picture" | "selection" | "pageURL" | "userWords") => void;
  annotation: AnnotationResult | null; sendAnnotation: () => void; backAnnotation: () => void; t: T;
}): View | null {
  const active = snapshot.mode === "command" && snapshot.phase !== "idle" && !snapshot.modelPreparing;
  const workerApproval = approval?.assistantTaskId && snapshot.assistantTasks.some(item => item.id === approval.assistantTaskId);
  if (approval && (workerApproval || !(active && asksInLog(approval)))) {
    // Confirm before a task goes to Claude Code or Codex.
    if (approval.agentPreview) {
      return { key: `agent:${approval.requestId}`, node: <AgentCard approval={approval} respond={respond} onSeen={onSeen} removeAttachment={removeAttachment} t={t} /> };
    }
    if (approval.preview && approval.subject?.kind !== "computer") {
      return { key: `picture:${approval.requestId}`, node: <PictureCard approval={approval} respond={respond} onSeen={onSeen} t={t} /> };
    }
    // Outside a live answer (rare), a tool approval stands on its own.
    return { key: `tool:${approval.requestId}`, node: <ToolCard approval={approval} respond={respond} onSeen={onSeen} t={t} /> };
  }

  if (active) {
    if (snapshot.phase === "preparing" || snapshot.phase === "listening" || capturing(snapshot)) {
      return { key: `listen:${snapshot.turnId}`, node: <Listen levels={snapshot.voice?.firstPCM ? snapshot.levels : undefined} label={t("listening")} /> };
    }
    // The task was sent: the island folds straight into the marker, the same view it settles into.
    if (snapshot.phase === "answer" && snapshot.handoff?.taskId && !snapshot.handoff.refused) {
      const marker = agentsView(snapshot, tasks, t);
      if (marker) return marker;
    }
    const answered = snapshot.phase === "answer";
    const close = () => invoke("close_command_modal").catch(() => {});
    const paste = () => invoke("paste_command_offer").catch(() => {});
    const actions = answered && snapshot.offersPaste
      ? <><KeyButton primary keyLabel="↵" onClick={paste}>{t("paste")}</KeyButton><KeyButton keyLabel="esc" onClick={close}>{t("close")}</KeyButton></>
      : answered || snapshot.phase === "error" ? <KeyButton keyLabel="esc" onClick={close}>{t("close")}</KeyButton> : undefined;
    // Tool calls as lines above the answer; a plain approval in place of its call's line, folding into it once
    // answered.
    const list = calls.turn === snapshot.turnId ? calls.list.filter(hasLine) : [];
    const asking = approval && asksInLog(approval) ? callId(approval) : null;
    const now = performance.now();
    const folding = list.some(call => call.pressed && now - call.pressed.at < decisionMs);
    const log = list.length ? (
      <div className="sz-log">
        {list.map(call => {
          const request = call.id === asking ? approval! : calls.requests[call.id];
          return (
            <Step key={call.id} asking={call.id === asking} pressed={call.pressed} rowLabel={toolWords(call, t).label}
              row={<ToolLine call={call} t={t} />} card={pressed => request && <ToolCard approval={request} respond={respond} onSeen={onSeen} t={t} pressed={pressed} inline />} />
          );
        })}
      </div>
    ) : undefined;
    // While a tool runs (or waits for an answer) its own line carries the light, so "Thinking" holds still.
    const working = !asking && !list.some(call => call.status === "running" && call.pressed?.allow !== false);
    const thought = memory.thinkingAt !== undefined && memory.firstTextAt !== undefined ? {
      parts: [t("thought_before"), t("thought_seconds", { seconds: Math.max(1, Math.round((memory.firstTextAt - memory.thinkingAt) / 1000)) }), t("thought_after")] as [string, string, string],
      at: memory.firstTextAt,
    } : undefined;
    return { key: `answer:${snapshot.turnId}`, ease: folding ? FOLD_EASE : SPRING, node: (
      <Answer text={snapshot.phase === "error" ? "" : snapshot.answer} streaming={!answered} status={t("thinking")} working={working} thought={thought}
        log={log} asking={asking} error={snapshot.phase === "error" ? snapshot.error : undefined} complete={answered || snapshot.phase === "error"} actions={actions} memory={memory} />
    ) };
  }

  // A running agent asks before doing something: exactly what it wants, answered here. Once answered, the card
  // folds into one line ("Ran npm test", "Denied rm -rf build") and then gives way.
  if (decided && (!permission || permission.id === decided.permission.id || performance.now() - decided.pressed.at < decisionMs)) {
    const { permission: request, pressed } = decided;
    const verb = !pressed.allow ? t("decided.denied") : request.kind === "command" ? t("decided.ran") : t("decided.allowed");
    return { key: `permission:${request.id}`, ease: FOLD_EASE, node: (
      <div className="sz-card">
        <Step asking={false} pressed={pressed} rowLabel={verb} row={<Row verb={verb} detail={firstLine(request.detail) || request.tool} />}
          card={choice => <PermissionCard permission={request} respond={respondPermission} onSeen={onSeen} t={t} pressed={choice} />} />
      </div>
    ) };
  }
  if (permission) {
    return { key: `permission:${permission.id}`, node: (
      <div className="sz-card">
        <Step asking rowLabel="" row={null} card={() => <PermissionCard permission={permission} respond={respondPermission} onSeen={onSeen} t={t} />} />
      </div>
    ) };
  }

  // Annotate: its bar while recording, the line while it is written up, its result, its send card, or why it failed.
  const annotate = snapshot.annotate;
  if (annotate?.state === "recording") return { key: "annotate-bar", compact: true, ease: MARKER_EASE, node: <AnnotateBar annotate={annotate} notchWidth={snapshot.notchWidth} t={t} /> };
  if (annotate?.state === "processing") return { key: "annotate-working", compact: true, ease: MARKER_EASE, node: <AnnotateWorking notchWidth={snapshot.notchWidth} t={t} /> };
  if (annotate?.state === "confirm" && annotation?.confirmation) {
    return { key: `annotate-send:${annotation.id}`, node: <AnnotateSendCard result={annotation} onSend={sendAnnotation} onBack={backAnnotation} t={t} /> };
  }
  if (annotate?.state === "ready" || annotate?.state === "confirm") return { key: `annotate-result:${annotate.resultId ?? ""}`, node: <AnnotateResultCard annotate={annotate} result={annotation} t={t} /> };
  if (annotate?.state === "failed") return { key: `annotate-failed:${annotate.failure ?? ""}`, node: <AnnotateFailed annotate={annotate} t={t} /> };

  // A call started (record it?), or its note is ready.
  const meeting = snapshot.meeting;
  if (meeting?.state === "offer") return { key: `meeting-offer:${meeting.service}`, node: <MeetingOffer meeting={meeting} t={t} /> };
  if (meeting?.state === "done") return { key: `meeting-done:${meeting.service}:${meeting.noteId ?? ""}`, node: <MeetingDone meeting={meeting} t={t} /> };

  // Sayzen speaking up on its own: what the pulse noticed, or what a schedule did.
  if (notice?.notice.agent === "sayzen") {
    const n = notice.notice;
    const failed = n.outcome === "error";
    const openHome = () => invoke("open_home").then(() => dismissNotice()).catch(() => {});
    return { key: `notice:${n.id}`, node: (
      <Card
        meta={<Meta items={[n.source === "schedule" ? n.taskTitle || t("schedule_label") : t("pulse_label"), failed && t("failed_short")]} />}
        text={n.quiet ? t("pulse_quiet") : n.answer || n.line}
        actions={<>
          <KeyButton primary onClick={openHome}>{t("open_home")}</KeyButton>
          <KeyButton keyLabel="esc" onClick={dismissNotice}>{t("dismiss")}</KeyButton>
        </>}
        follow
      />
    ) };
  }

  // An agent finished: who, how long it took, its summary, and what you can do next.
  if (notice) {
    const { notice: n, replyKey } = notice;
    const agent = n.agentName || agentNames[n.agent ?? ""] || t("agent_fallback");
    const finished = n.outcome === "finished";
    const open = () => invoke("open_agent_task", { taskId: n.taskId }).then(() => invoke("close_command_modal")).catch(() => {});
    return { key: `notice:${n.id}`, node: (
      <Card
        meta={<Meta items={[agent, ...billingText(n.billing, t), !finished && t("failed_short")]} />}
        text={n.answer || n.summary || n.line || n.taskTitle}
        actions={<>
          {n.canOpen && <KeyButton primary onClick={open}>{t("open")}</KeyButton>}
          <KeyButton keyLabel="esc" onClick={dismissNotice}>{t("dismiss")}</KeyButton>
          <span className="spacer" />
          {replyHint(replyKey, t)}
        </>}
        time={n.durationMs ? <span className="sz-elapsed">{formatDuration(n.durationMs)}</span> : undefined}
        follow
      />
    ) };
  }

  // A hands-free conversation, below anything that asks the person something: an agent's request answered with
  // Return or Esc must be the thing on screen.
  if (snapshot.conversation && !active) {
    const end = () => invoke("conversation_end").catch(() => {});
    const close = () => invoke("conversation_close").catch(() => {});
    return { key: `conversation:${snapshot.conversation.id}`, ease: SPRING, node: <ConversationView conversation={snapshot.conversation} tasks={sessionTasks(snapshot)} t={t} onEnd={end} onClose={close} /> };
  }

  // A meeting being recorded: the marker at the notch, its card with Stop while the pointer rests on it.
  if (meeting?.state === "recording" && snapshot.agentsExpanded) return { key: "meeting-expanded", node: <MeetingCard meeting={meeting} t={t} /> };
  if (meeting?.state === "recording" || meeting?.state === "writing") {
    return { key: "meeting", compact: true, ease: MARKER_EASE, node: <MeetingMarker meeting={meeting} notchWidth={snapshot.notchWidth} t={t} /> };
  }

  // Native disables marker hover during a window action or the sample. Keep the sample's Talk button in reach.
  return snapshot.computer || snapshot.computerPractice ? null : agentsView(snapshot, tasks, t);
}

/** The agents at work: the minimised marker, or, while the pointer rests on it, each task's card. */
function agentsView(snapshot: Snapshot, tasks: Record<string, TaskRow>, t: T): View | null {
  if (snapshot.agentsWorking.length && snapshot.agentsExpanded) {
    return { key: "agents-expanded", node: <AgentCards working={snapshot.agentsWorking.slice(0, 3)} tasks={tasks} t={t} /> };
  }
  // Minimised: the agents' icons left of the notch; the step and the usage of the one that started first right of
  // it; its clock on a slim row below.
  if (snapshot.agentsWorking.length) {
    const working = snapshot.agentsWorking;
    const lead = working.reduce((first, agent) => ((agent.startedAtMs ?? Infinity) < (first.startedAtMs ?? Infinity) ? agent : first));
    const since = Math.min(...working.map(agent => agent.startedAtMs ?? Date.now()));
    const agents = [...new Map(working.map(agent => [agent.agent, agent])).values()].map(agent => ({ key: agent.agent, iconUrl: agent.iconUrl, label: agent.agentName }));
    return { key: "agents", compact: true, ease: MARKER_EASE, node: (
      <AgentMarker agents={agents} progress={lead.progress} usage={usageNode(lead.billing, t)} since={since} notchWidth={snapshot.notchWidth}
        title={t("agents_working", { count: working.length })} awake={snapshot.awake ? t("awake") : undefined} />
    ) };
  }
  return null;
}

/** The working agents' cards while the pointer rests on the marker. With more than one, numbered tabs by project
    switch between them; each card can open its task in the agent's app or stop it. */
function AgentCards({ working, tasks, t }: { working: Snapshot["agentsWorking"]; tasks: Record<string, TaskRow>; t: T }) {
  const [chosen, setChosen] = useState<string | null>(null);
  const summary = working.find(item => item.taskId === chosen) ?? working[0];
  const row = tasks[summary.taskId];
  const project = summary.project || row?.project;
  const billing = billingText(summary.billing, t);
  const open = () => invoke("open_agent_task", { taskId: summary.taskId }).catch(() => {});
  const stop = () => invoke("stop_agent_task", { taskId: summary.taskId }).catch(() => {});
  const name = summary.agentName || agentNames[summary.agent] || t("agent_fallback");
  return (
    <div className="sz-agent-cards">
      {working.length > 1 && (
        <div className="sz-agent-tabs" role="tablist" aria-label={t("agents_working", { count: working.length })}>
          {working.map((item, index) => (
            <button key={item.taskId} type="button" role="tab" aria-selected={item.taskId === summary.taskId}
              className={item.taskId === summary.taskId ? "on" : undefined} onClick={() => setChosen(item.taskId)}>
              <kbd>{index + 1}</kbd><span>{folderName(item.project || tasks[item.taskId]?.project) || item.agentName}</span>
            </button>
          ))}
        </div>
      )}
      <Card key={summary.taskId}
        meta={<Meta items={[name, ...(billing.length ? billing : [project && { project: folderName(project) }])]} />}
        corner={summary.progress && <Progress current={summary.progress.current} total={summary.progress.total} />}
        body={summary.title || row?.title}
        actions={<><KeyButton onClick={open}>{t("open_task")}</KeyButton><KeyButton onClick={stop}>{t("stop")}</KeyButton></>}
        time={<Elapsed since={summary.startedAtMs} />} />
    </div>
  );
}

/** The keys shown on an approval's buttons: only the held-key question's own approval is answered by key. */
const keyLabels = (approval: Approval) => (approval.answersByKey === true ? { allow: "↵", deny: "esc" } : { allow: undefined, deny: undefined });

/** A schedule as a change leaves it (or as it was): its name and when it runs, then its whole prompt. */
function ScheduleLines({ schedule, t }: { schedule: ScheduleShown; t: T }) {
  return (
    <>
      <p className="sz-subject">
        <span>{schedule.title}</span>
        <span>{describeRepeat(schedule.repeat, i18n.getFixedT(null, "home"), i18n.language)}{!schedule.enabled && <> <span className="sz-status">{t("schedule_card.paused")}</span></>}</span>
      </p>
      <pre className="sz-command sz-brief" data-subject="prompt"><Exact text={schedule.prompt} t={t} /></pre>
    </>
  );
}

/** Keep a long excerpt from pushing the purpose of a change out of view. Only
    render validated numbers here. Exact, untrusted input stays in the scrollable details. */
function computerQuestion({ arguments: args, preview }: Approval, t: T) {
  if (args?.action === "excalidraw") return t("computer.excalidraw");
  if (preview) return t("computer.send");
  switch (args?.action) {
    case "observe": return t("computer.read");
    case "vision": return t("computer.capture");
    case "format_all": {
      const size = typeof args.value === "string" ? Number(args.value) : NaN;
      return Number.isInteger(size) && size >= 6 && size <= 144 && String(size) === args.value
        ? t("computer.format", { size }) : t("computer.allow");
    }
    case "open_app": case "select": case "replace": case "append": case "select_all": case "type": case "press": case "set":
    case "increment": case "decrement": case "shortcut":
      return t(`computer.${args.action}`);
    case "scroll": return t("computer.scroll_window");
    default: return t("computer.allow");
  }
}

function drawingMark(mark: unknown): string {
  if (mark && typeof mark === "object") {
    const { kind, label, x, y, w, h } = mark as Record<string, unknown>;
    if (typeof kind === "string" && typeof label === "string" && [x, y, w, h].every(Number.isInteger)) {
      return [kind, label && JSON.stringify(label), "·", "x=" + x, "y=" + y, "w=" + w, "h=" + h].filter(Boolean).join(" ");
    }
  }
  return JSON.stringify(mark);
}

/** The target of an approval (window, shared note or schedule) before its exact arguments. */
function SubjectLines({ subject, args, box, t, preview }: { subject: Subject; args?: Record<string, unknown>; box?: Ref<HTMLDivElement>; t: T; preview?: ReactNode }) {
  if (subject.kind === "computer") return (
    <div className="sz-approval-content" data-subject="computer" role="region" aria-label={t("computer.details")} tabIndex={0} ref={box}>
      <pre className="sz-command"><Exact text={subject.detail} t={t} /></pre>
      {preview}
      {/* Keep the exact input beside the human-readable action without making every short change scroll. */}
      {args?.action === "excalidraw" && Array.isArray(args.marks) ? (
        <pre className="sz-command sz-computer-args">
          {args.marks.map((mark: unknown, index: number) => (
            <span key={index}><Exact text={drawingMark(mark)} t={t} /></span>
          ))}
        </pre>
      ) : args && <pre className="sz-command sz-computer-args">
        {Object.entries(args).map(([name, value]) => (
          <span key={name}><Exact text={name} t={t} /> <Exact text={JSON.stringify(value)} t={t} /></span>
        ))}
      </pre>}
    </div>
  );
  let lines: ReactNode;
  if (subject.kind === "shared_note") {
    const title = subject.title || t("shared_note.untitled");
    const owner = [subject.ownerName, subject.ownerEmail && (subject.ownerName ? `(${subject.ownerEmail})` : subject.ownerEmail)].filter(Boolean).join(" ");
    lines = <>
      <p className="sz-context" data-subject="shared">{subject.yours ? t("shared_note.yours", { title }) : owner ? t("shared_note.theirs", { title, owner }) : t("shared_note.with_you", { title })}</p>
      {subject.newTitle && <p className="sz-context">{t("shared_note.renames", { title: subject.newTitle })}</p>}
      {subject.op === "edit" && subject.removes && <><p className="sz-context">{t("shared_note.takes_out")}</p><pre className="sz-command" data-subject="removes"><Exact text={subject.removes} t={t} /></pre></>}
      {subject.adds && <>{subject.op === "edit" && <p className="sz-context">{t("shared_note.puts_in")}</p>}<pre className="sz-command" data-subject="adds"><Exact text={subject.adds} t={t} /></pre></>}
    </>;
  } else {
    lines = <>
      <ScheduleLines schedule={subject} t={t} />
      {subject.before && <details className="sz-approval-details" data-subject="before"><summary>{t("schedule_card.before")}</summary><ScheduleLines schedule={subject.before} t={t} /></details>}
    </>;
  }
  return (
    <div className="sz-approval-content" ref={box}>
      {lines}
      <details className="sz-approval-details" data-subject="arguments"><summary>{t("call_details")}</summary><ArgumentLines args={args} t={t} /></details>
    </div>
  );
}

/** The image in a computer approval is the exact picture to be shared. Keep its viewport in the
    scrollable detail even at actual size so neither the decision buttons nor Stop can move out of reach. */
function WindowPicture({ src, loaded, onReady, t, drawing }: { src: string; drawing: boolean; loaded: boolean; onReady: (ok: boolean) => void; t: T }) {
  const [zoomed, setZoomed] = useState(false);
  const frame = useRef<HTMLSpanElement>(null);
  const image = useRef<HTMLImageElement>(null);
  const point = useRef({ x: 0.5, y: 0.5 });
  useLayoutEffect(() => {
    const box = frame.current, picture = image.current;
    if (!box || !picture) return;
    box.scrollLeft = zoomed ? point.current.x * picture.naturalWidth - box.clientWidth / 2 : 0;
    box.scrollTop = zoomed ? point.current.y * picture.naturalHeight - box.clientHeight / 2 : 0;
  }, [zoomed]);
  return (
    <button type="button" className="sz-window-picture" data-zoomed={zoomed} disabled={!loaded}
      aria-label={t(zoomed ? "computer.fit" : "computer.zoom")} aria-description={zoomed ? t("computer.pan") : undefined}
      onClick={event => {
        const rect = image.current?.getBoundingClientRect();
        // Centre the clicked area. Keyboard activation starts in the middle.
        point.current = rect && event.target === image.current && event.detail
          ? { x: (event.clientX - rect.left) / rect.width, y: (event.clientY - rect.top) / rect.height }
          : { x: 0.5, y: 0.5 };
        setZoomed(!zoomed);
      }}
      onKeyDown={event => {
        const box = frame.current;
        if (!zoomed || !box || event.metaKey || event.altKey || event.ctrlKey) return;
        const x = event.key === "ArrowRight" ? 1 : event.key === "ArrowLeft" ? -1 : 0;
        const y = event.key === "ArrowDown" ? 1 : event.key === "ArrowUp" ? -1 : 0;
        if (!x && !y) return;
        const { scrollTop, scrollLeft } = box;
        box.scrollBy(x * 64, y * 64);
        if (scrollLeft !== box.scrollLeft || scrollTop !== box.scrollTop) event.preventDefault();
      }}>
      <span>{t(zoomed ? "computer.fit" : "computer.zoom")}</span>
      {zoomed && <span className="sz-pan-hint">{t("computer.pan")}</span>}
      <span ref={frame} className="sz-window-frame">
        <img ref={image} src={src} alt={t(drawing ? "computer.drawing_preview" : "computer.preview")} draggable={false} onLoad={() => onReady(true)} onError={() => onReady(false)} />
      </span>
    </button>
  );
}

/** A tool asking to run, with every argument it would run with. `pressed` flashes the answer just given. Allow waits
    until the arguments (or what a call that always asks acts on) have been seen to their end. */
function ToolCard({ approval, respond, onSeen, t, pressed, inline }: { approval: Approval; respond: Respond; onSeen: OnSeen; t: T; pressed?: string; inline?: boolean }) {
  const subject = approval.subject;
  const computer = subject?.kind === "computer";
  // Sending an image is a separate approval. An absent or unreadable preview must never be sent.
  const [image, setImage] = useState<{ id: string; loaded: boolean }>();
  const sending = computer && !!approval.preview;
  const loaded = image?.id === approval.requestId ? image.loaded : undefined;
  const src = approval.preview?.thumbnailDataUri;
  const failed = sending && (!src || loaded === false);
  const ready = !sending || failed || loaded === true;
  const [detail, seen] = useSeenToEnd<HTMLElement>(`approval:${approval.requestId}`, onSeen, ready);
  const preview = sending && (failed
    ? <p className="sz-context" role="alert">{t("computer.unreadable")}</p>
    : src && <WindowPicture key={approval.requestId} drawing={approval.arguments?.action === "excalidraw"} src={src} loaded={!!loaded} t={t} onReady={ok => {
        // Someone might have scrolled past the placeholder while the picture decoded.
        if (detail.current) detail.current.scrollTop = 0;
        setImage({ id: approval.requestId, loaded: ok });
      }} />);
  const keys = computer ? { allow: undefined, deny: undefined } : keyLabels(approval);
  const review = () => {
    const node = detail.current;
    if (!node) return;
    // A mouse with no wheel can still read each page. Leave an overlapping line and return focus
    // to the details when the button goes away, never to Allow.
    node.scrollTop += Math.max(1, node.clientHeight - 32);
    if (node.scrollTop + node.clientHeight >= node.scrollHeight - 2) node.focus({ preventScroll: true });
  };
  const answer = (decision: Parameters<Respond>[1]) => () => respond(approval.requestId, decision);
  // Allowing this one throws a task's work away, or a schedule: its main action isn't the accent.
  const removes = (approval.serverId === "sayzen" && approval.toolName === "agent_task" && String(approval.arguments?.op) === "discard")
    || (subject?.kind === "schedule" && subject.op === "delete");
  return (
    <Card inline={inline}
      meta={computer ? undefined : <Meta items={[approval.serverName, approval.toolName]} />}
      body={computer ? computerQuestion(approval, t)
        : subject ? t(subject.kind === "schedule" ? `schedule_card.${subject.op}` : `shared_note.${subject.op}`)
        : t("tool_title", { tool: toolName(approval.serverId ?? "", approval.toolName ?? "", approval.toolTitle || approval.toolName || "", t, approval.arguments ?? {}) })}
      extra={subject ? <SubjectLines subject={subject} args={approval.arguments} box={detail as RefObject<HTMLDivElement | null>} t={t} preview={preview} />
        : <ArgumentLines args={approval.arguments} box={detail as RefObject<HTMLPreElement | null>} t={t} />}
      actions={<>
        <KeyButton primary danger={removes} keyLabel={keys.allow} choice="allow_once" pressed={pressed === "allow_once"}
          clickOnly={computer} disabled={!seen || failed} onClick={answer("allow_once")}>{t(computer ? "allow_once" : "allow")}</KeyButton>
        {!computer && approval.allowsAlwaysAllow !== false && <KeyButton choice="always_allow" pressed={pressed === "always_allow"} disabled={!seen} onClick={answer("always_allow")}>{t("always")}</KeyButton>}
        <KeyButton keyLabel={keys.deny} choice="deny" pressed={pressed === "deny"} clickOnly={computer} onClick={answer("deny")}>{t("deny")}</KeyButton>
        {computer && ready && !seen && <KeyButton onClick={review}>{t("computer.scroll")}</KeyButton>}
      </>} />
  );
}

/** Before a task goes to Claude Code or Codex: the brief, the agent and project, and everything that travels
    with the task (selected text, the page, a picture). Send waits until it has all been seen to its end. */
function AgentCard({ approval, respond, onSeen, removeAttachment, t }: {
  approval: Approval; respond: Respond; onSeen: OnSeen; removeAttachment: (field: "picture" | "selection" | "pageURL" | "userWords") => void; t: T;
}) {
  const [content, seen] = useSeenToEnd<HTMLDivElement>(`approval:${approval.requestId}`, onSeen);
  const agent = approval.agentPreview ?? {};
  const keys = keyLabels(approval);
  const name = agent.agentName || agentNames[agent.agent ?? ""] || t("agent_fallback");
  const level = agent.reasoning ? t(`reasoning_levels.${agent.reasoning}`, { defaultValue: agent.reasoning }) : "";
  const selection = agent.selection ? t("with_selection", { chars: agent.selection.length, app: agent.selectionApp || "?" }) : "";
  const picture = approval.preview?.thumbnailDataUri;
  return (
    <Card
      meta={<Meta items={[name, { project: agent.folder ? folderName(agent.folder) : t("no_project") }, agent.modelLabel, level]} />}
      extra={<div className="sz-approval-content" ref={content}>
        <pre className="sz-command sz-brief"><Exact text={agent.brief || agent.title || ""} t={t} /></pre>
        <details className="sz-approval-details"><summary>{t("task_details")}</summary>
          <pre className="sz-command"><Exact text={JSON.stringify({ arguments: approval.arguments, prepared: { ...agent, brief: undefined, selection: undefined, userWords: undefined, pageURL: undefined } }, null, 2)} t={t} /></pre>
        </details>
        {/* What travels with the task is always shown, never folded away: it is part of what Send waits to have been seen. */}
        {(["userWords", "selection", "pageURL"] as const).map(field => agent[field] && <div className="sz-approval-details" key={field} data-context={field}>
          <p className="sz-context">{field === "selection" ? selection : t(field === "pageURL" ? "attached_page" : "attached_words")}</p>
          <pre className="sz-command"><Exact text={agent[field]!} t={t} /></pre>
          <KeyButton onClick={() => removeAttachment(field)}>{t(field === "selection" ? "remove_selection" : field === "pageURL" ? "remove_page" : "remove_words")}</KeyButton>
        </div>)}
        {picture && <div className="sz-attachment"><img className="sz-thumb" src={picture} alt={t("with_picture")} />
          <KeyButton onClick={() => removeAttachment("picture")}>{t("remove_picture")}</KeyButton></div>}
      </div>}
      actions={<>
        <KeyButton primary keyLabel={keys.allow} disabled={!seen} onClick={() => respond(approval.requestId, "allow_once")}>{t("send")}</KeyButton>
        <KeyButton keyLabel={keys.deny} onClick={() => respond(approval.requestId, "deny")}>{t("cancel")}</KeyButton>
      </>} />
  );
}

/** A picture going to the provider with the question. */
function PictureCard({ approval, respond, onSeen, t }: { approval: Approval; respond: Respond; onSeen: OnSeen; t: T }) {
  useSeenToEnd(`approval:${approval.requestId}`, onSeen);
  const keys = keyLabels(approval);
  return (
    <Card
      meta={<Meta items={[t("image_subtitle")]} />}
      body={t("image_title")}
      extra={approval.preview?.thumbnailDataUri && <img className="sz-thumb" src={approval.preview.thumbnailDataUri} alt="" />}
      actions={<>
        <KeyButton primary keyLabel={keys.allow} onClick={() => respond(approval.requestId, "allow_once")}>{t("allow")}</KeyButton>
        <KeyButton keyLabel={keys.deny} onClick={() => respond(approval.requestId, "deny")}>{t("deny")}</KeyButton>
      </>} />
  );
}

/** An agent's request: exactly what it wants to run or change, and how long its task has run. It comes while the
    person may be typing elsewhere, so it is answered by clicking, and Allow waits until the request has been seen to
    its end. */
function PermissionCard({ permission, respond, onSeen, t, pressed }: { permission: AgentPermission; respond: RespondPermission; onSeen: OnSeen; t: T; pressed?: string }) {
  const [detail, seen] = useSeenToEnd<HTMLPreElement>(`permission:${permission.id}`, onSeen);
  const body = permission.kind === "command" ? t("wants_command", { agent: permission.agentName })
    : permission.kind === "edit" ? t("wants_edit", { agent: permission.agentName })
    : t("wants_tool", { agent: permission.agentName, tool: permission.tool });
  const [head, ...rest] = permission.detail.split("\n");
  const links = Array.isArray(permission.throughLinks) ? permission.throughLinks.filter(link => typeof link?.path === "string" && typeof link.target === "string") : [];
  return (
    <Card inline
      meta={<Meta items={[permission.agentName, permission.project && { project: folderName(permission.project) }]} />}
      corner={permission.waiting > 1 ? <span className="sz-meta-note">{t("more_waiting", { count: permission.waiting - 1 })}</span> : undefined}
      body={body}
      extra={<>
        {permission.detail && <pre className="sz-command" ref={detail}><span className="sz-val"><Exact text={head} t={t} /></span>{rest.length ? <>{"\n"}<Exact text={rest.join("\n")} t={t} /></> : null}</pre>}
        {links.map(link => <p key={link.path} className="sz-context" data-link>{t("writes_through_link", { path: link.path, target: link.target })}</p>)}
        {permission.reason && <p className="sz-context">{permission.reason}</p>}
      </>}
      actions={<>
        <KeyButton primary choice="allow" pressed={pressed === "allow"} disabled={!seen} onClick={() => respond(permission, "allow")}>{t("allow")}</KeyButton>
        {permission.allowsAlways && <KeyButton choice="always" pressed={pressed === "always"} disabled={!seen} onClick={() => respond(permission, "always")}>{t("always")}</KeyButton>}
        <KeyButton choice="deny" pressed={pressed === "deny"} onClick={() => respond(permission, "deny")}>{t("deny")}</KeyButton>
      </>}
      time={<Elapsed since={permission.startedAtMs} />} />
  );
}

createRoot(document.getElementById("root")!).render(<StrictMode><IslandPage /></StrictMode>);
