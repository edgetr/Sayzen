import { useCallback, useEffect, useRef, useState, type SetStateAction } from "react";
import { invoke, listen, type BridgeError } from "./bridge";

/** The last result of each command and its arguments, so a screen opened again shows what it showed before at once
 *  and refreshes it in the background, instead of a spinner on every visit. */
const cache = new Map<string, unknown>();
const cacheLimit = 200;
/** When each cached result arrived. A screen and the sidebar that mount together ask once: an answer younger than
 *  this is shown as it is instead of asking again. */
const cacheAt = new Map<string, number>();
const FRESH_MS = 500;
/** Requests on their way, by slot, so callers that ask for the same thing at once share one call to the engine. */
const inflight = new Map<string, Promise<unknown>>();
/** Slots asked for again by an event in this task: every listener of one event shares one fresh call. */
const forcedThisTask = new Map<string, Promise<unknown>>();
/** Each slot's latest request, so an older answer arriving last never replaces a newer one. */
const latest = new Map<string, number>();
let serial = 0;

function remember(slot: string, value: unknown) {
  cache.delete(slot);
  cacheAt.delete(slot);
  if (value === undefined) return;
  cache.set(slot, value);
  cacheAt.set(slot, performance.now());
  if (cache.size > cacheLimit) { const oldest = cache.keys().next().value!; cache.delete(oldest); cacheAt.delete(oldest); }
}

const parseArgs = (key: string): Record<string, unknown> => (key === "{}" ? {} : JSON.parse(key));

/** Runs `command` for `slot`, sharing a request already on its way. `force` (an explicit reload, an event) skips a
 *  request that started earlier, which may have been answered before the change, but still shares one with the other
 *  forced callers of the same task. */
function request<T>(command: string, key: string, slot: string, force: boolean): Promise<T> {
  const shared = force ? forcedThisTask.get(slot) : inflight.get(slot);
  if (shared) return shared as Promise<T>;
  const id = ++serial;
  latest.set(slot, id);
  const call = invoke<T>(command, parseArgs(key)).then(result => {
    if (latest.get(slot) === id) remember(slot, result);
    return result;
  }).finally(() => { if (inflight.get(slot) === call) inflight.delete(slot); });
  inflight.set(slot, call);
  if (force) {
    forcedThisTask.set(slot, call);
    queueMicrotask(() => { if (forcedThisTask.get(slot) === call) forcedThisTask.delete(slot); });
  }
  return call;
}

const fresh = (slot: string) => cache.has(slot) && performance.now() - (cacheAt.get(slot) ?? -Infinity) < FRESH_MS;

/** Runs a command ahead of time, so its screen first opens on a result instead of filling in a moment later. A result
 *  already known is left alone; a failure is ignored (the screen asks again when it opens). */
export function prefetchNative<T>(command: string, args: Record<string, unknown> = {}): Promise<T | undefined> {
  const key = JSON.stringify(args);
  const slot = `${command}\u0000${key}`;
  if (cache.has(slot)) return Promise.resolve(cache.get(slot) as T);
  return request<T>(command, key, slot, false).then(result => result, () => undefined);
}

/** Whether each of `commands` (asked with no arguments) has answered once, or failed. A page whose layout depends on
 *  several answers waits for them and then draws whole, instead of filling in as each lands and pushing what is
 *  already on screen. Its parts start from the same answers (useNative reads this cache) and ask again as usual; a
 *  failure is theirs to show. */
export function useAnswered(commands: readonly string[]) {
  const key = commands.join("\u0000");
  const [answered, setAnswered] = useState(() => commands.every(command => cache.has(`${command}\u0000{}`)));
  useEffect(() => {
    if (answered) return;
    let live = true;
    void Promise.all(commands.map(command => prefetchNative(command))).then(() => { if (live) setAnswered(true); });
    return () => { live = false; };
  }, [key]); // eslint-disable-line react-hooks/exhaustive-deps
  return answered;
}

/** Loads a native command's result, reloading when args change or when one of `refreshOn` events fires.
 *  Most screens can show a cached result during refresh. A live recording status must be checked
 *  on every visit, even if the previous visit was only a moment ago. */
export function useNative<T>(command: string, args: Record<string, unknown> = {}, refreshOn: string[] = [], mode: "cached" | "live" = "cached") {
  const key = JSON.stringify(args);
  const slot = `${command}\u0000${key}`;
  const [data, setState] = useState<T | undefined>(() => mode === "live" ? undefined : cache.get(slot) as T | undefined);
  const [error, setError] = useState<BridgeError | undefined>(undefined);
  const generation = useRef(0);

  // New arguments: show what they returned last time, if anything, until the new result arrives.
  const [shownSlot, setShownSlot] = useState(slot);
  if (shownSlot !== slot) {
    setShownSlot(slot);
    if (mode === "live") setState(undefined);
    else if (cache.has(slot)) setState(cache.get(slot) as T);
  }

  /** Asks the engine. On mount and new arguments a request already on its way, or an answer from the last moment, is
   *  shared; `reload()` itself (a retry, an event) always asks again. */
  const load = useCallback((force: boolean) => {
    const current = ++generation.current;
    // A change may have started a refresh before this screen subscribed. Join it even
    // when the cached result is recent, or this screen will miss the change entirely.
    if (!force && !inflight.has(slot) && fresh(slot)) { setState(cache.get(slot) as T); setError(undefined); return; }
    request<T>(command, key, slot, force).then(
      result => { if (current === generation.current) { setState(result); setError(undefined); } },
      failure => { if (current === generation.current) setError(failure as BridgeError); },
    );
  }, [command, key, slot]);
  const reload = useCallback(() => load(true), [load]);

  /** Replaces the shown result (after a save, or from an event) and what the next visit starts from. */
  const setData = useCallback((next: SetStateAction<T | undefined>) => {
    setState(current => {
      const value = typeof next === "function" ? (next as (value: T | undefined) => T | undefined)(current) : next;
      remember(slot, value);
      return value;
    });
  }, [slot]);

  useEffect(() => load(mode === "live"), [load, mode]);
  useEffect(() => {
    const stops = refreshOn.map(event => listen(event, reload));
    return () => stops.forEach(stop => stop());
  }, [reload, refreshOn.join("|")]); // eslint-disable-line react-hooks/exhaustive-deps

  return { data, error, reload, setData };
}
