import { invoke, listen } from "./bridge";

// A WebSocket for the shared notes' Convex client that goes through the engine (ConvexRelay.swift). Pages may not open
// sockets (the CSP allows only Sayzen's own pages, and the bridge replaces window.WebSocket), and they never hold the
// account's token: the engine opens the real connection, only to the configured deployment, and puts the token in
// place of the placeholder the client sends. Convex's client uses only what is here (onopen, onmessage, onclose,
// onerror, send, close, readyState).

type RelayEvent = { socket: number; type: "open" | "message" | "close"; data?: string; code?: number; reason?: string };

const sockets = new Map<number, RelaySocket>();
/** Events for a socket the page hasn't heard the id of yet (the engine's answer and its first event can cross). */
const early = new Map<number, RelayEvent[]>();
/** Sockets that are gone. What the engine still sends for one (its own close, a frame on its way) is dropped: kept as
 *  "early", it would wait forever for a socket that never comes. The newest few hundred ids are enough to know them. */
const retired = new Set<number>();
let listening = false;

function retire(socket: number) {
  sockets.delete(socket);
  early.delete(socket);
  retired.add(socket);
  if (retired.size > 512) retired.delete(retired.values().next().value!);
}

function route(event: RelayEvent) {
  const socket = sockets.get(event.socket);
  if (socket) { socket.receive(event); return; }
  if (retired.has(event.socket)) return;
  const waiting = early.get(event.socket) ?? [];
  if (waiting.length < 256) waiting.push(event);
  early.set(event.socket, waiting);
}

export class RelaySocket {
  static readonly CONNECTING = 0;
  static readonly OPEN = 1;
  static readonly CLOSING = 2;
  static readonly CLOSED = 3;
  readyState = RelaySocket.CONNECTING;
  onopen: ((event: Event) => void) | null = null;
  onmessage: ((event: { data: string }) => void) | null = null;
  onclose: ((event: { code: number; reason: string; wasClean: boolean }) => void) | null = null;
  onerror: ((event: Event & { message?: string }) => void) | null = null;
  private id: number | null = null;
  /** Sends go one after another, so the engine forwards frames in the order the client wrote them. */
  private sending: Promise<unknown> = Promise.resolve();

  constructor(readonly url: string) {
    if (!listening) { listening = true; listen<RelayEvent>("account-relay", route); }
    invoke<{ socket: number }>("account_relay_open", { url }).then(({ socket }) => {
      if (this.readyState >= RelaySocket.CLOSING) { retire(socket); void invoke("account_relay_close", { socket }).catch(() => {}); return; }
      this.id = socket;
      sockets.set(socket, this);
      for (const event of early.get(socket) ?? []) this.receive(event);
      early.delete(socket);
    }, failure => this.closed(1006, failure?.message ?? ""));
  }

  send(data: string) {
    if (this.readyState !== RelaySocket.OPEN || this.id === null) throw new Error("The connection isn't open.");
    const socket = this.id;
    this.sending = this.sending.then(() => invoke("account_relay_send", { socket, data })).catch(() => {});
  }

  close(code = 1000, reason = "") {
    if (this.readyState >= RelaySocket.CLOSING) return;
    this.readyState = RelaySocket.CLOSING;
    const socket = this.id;
    if (socket !== null) void this.sending.then(() => invoke("account_relay_close", { socket, code, reason })).catch(() => {});
    // The client waits to hear the socket close before it opens another.
    setTimeout(() => this.closed(code, reason), 0);
  }

  receive(event: RelayEvent) {
    if (event.type === "open" && this.readyState === RelaySocket.CONNECTING) {
      this.readyState = RelaySocket.OPEN;
      this.onopen?.(new Event("open"));
    } else if (event.type === "message" && this.readyState === RelaySocket.OPEN && typeof event.data === "string") {
      this.onmessage?.({ data: event.data });
    } else if (event.type === "close") {
      this.closed(event.code ?? 1006, event.reason ?? "");
    }
  }

  private closed(code: number, reason: string) {
    if (this.readyState === RelaySocket.CLOSED) return;
    this.readyState = RelaySocket.CLOSED;
    if (this.id !== null) retire(this.id);
    this.onclose?.({ code, reason, wasClean: code === 1000 });
  }
}
