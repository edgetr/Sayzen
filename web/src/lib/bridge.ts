// Typed access to the native engine through window.sayzen (public/sayzen-bridge.js).

/** `detail`: what a page needs to act on some failures beyond the code (AppBackend.swift LocalCommandError.payload). */
export type BridgeError = { kind: string; code: string; message: string; retryable: boolean; detail?: Record<string, unknown> };

type Bridge = {
  invoke(command: string, args?: Record<string, unknown>): Promise<unknown>;
  listen(event: string, handler: (payload: unknown) => void): () => void;
  surface: string;
  /** Which engine answers: the Mac's, the Windows one's, or none in a plain browser (the dev mock). */
  platform?: "macos" | "windows" | "browser";
};

declare global {
  interface Window { sayzen?: Bridge }
}

function bridge(): Bridge {
  if (!window.sayzen) throw new Error("Sayzen's engine is not available. Open this page inside the app or with a dev engine.");
  return window.sayzen;
}

export function invoke<T = unknown>(command: string, args: Record<string, unknown> = {}): Promise<T> {
  return bridge().invoke(command, args) as Promise<T>;
}

/** Subscribes to an event the engine sends to this window. Returns a function that stops listening. */
export function listen<T = unknown>(event: string, handler: (payload: T) => void): () => void {
  return bridge().listen(event, payload => handler(payload as T));
}

/** A readable message for anything an invoke can reject with. */
export function errorMessage(error: unknown): string {
  if (error && typeof error === "object" && "message" in error && typeof (error as { message: unknown }).message === "string") return (error as { message: string }).message;
  return String(error);
}

/** The system Sayzen runs on, for the few places where the Mac and Windows differ (key names, window chrome). */
export function platform(): "macos" | "windows" {
  if (window.sayzen?.platform === "windows") return "windows";
  return new URLSearchParams(location.search).get("platform") === "windows" ? "windows" : "macos";
}

/** ARIA uses the KeyboardEvent key names, even when the visible shortcut uses a glyph. */
export function primaryShortcut(key: string): string {
  return `${platform() === "windows" ? "Control" : "Meta"}+${key}`;
}
