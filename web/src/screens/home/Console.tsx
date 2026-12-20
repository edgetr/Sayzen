import { RiArrowRightSLine, RiArrowUpLine, RiMicLine, RiStopLine } from "@remixicon/react";
import { useEffect, useState, type KeyboardEvent } from "react";
import { useTranslation } from "react-i18next";
import { errorMessage, invoke, platform } from "@/lib/bridge";
import { dictationShortcut, useFnKeyUsage, type FnKeyUsage } from "@/lib/dictationShortcut";
import { useSettings } from "@/lib/settings";
import { useBindingKeys } from "@/lib/useBindingKeys";
import { useNavigation } from "@/app/navigation";
import { Button, Feature, Kbd, cx, useToast } from "@/ui";
import { type AssistantHome } from "./types";

/** Ask only after a shortcut is known to be unavailable. A delayed grant may not bring
 *  the window back into focus, so check once more after a request. */
function ShortcutSetup({ usage, check }: { usage?: FnKeyUsage; check: () => void }) {
  const { t } = useTranslation("home");
  const { go } = useNavigation();
  const notify = useToast();
  const [permission, setPermission] = useState<"accessibility" | "input_monitoring" | null>();
  const [pending, setPending] = useState(false);
  useEffect(() => {
    // Don't reuse cached permissions. A shortcut can stop immediately after a grant is revoked.
    let live = true;
    invoke<{ accessibility: boolean; input_monitoring: boolean }>("check_permissions").then(data => {
      if (live) setPermission(!data.accessibility ? "accessibility" : !data.input_monitoring ? "input_monitoring" : null);
    }, () => { if (live) setPermission(null); });
    return () => { live = false; };
  }, [usage]);
  useEffect(() => {
    if (!pending) return;
    const timer = window.setTimeout(() => { check(); setPending(false); }, 2000);
    return () => window.clearTimeout(timer);
  }, [check, pending]);
  if (permission === undefined) return null;
  const request = async () => {
    if (!permission) { go("settings", "dictation"); return; }
    setPending(true);
    try { if (await invoke<boolean>(`request_${permission}_permission`)) check(); }
    catch (failure) {
      setPending(false);
      notify({ tone: "danger", title: t("composer.open_failed"), description: errorMessage(failure) });
    }
  };
  return <Button size="sm" disabled={pending} onClick={request}>
    {t(permission ? `composer.open_${permission}` : "composer.check_shortcuts")}
  </Button>;
}

/** Home's composer: one raised panel with the box to tell Sayzen something, Talk and Send beside it, and a quiet
 *  footer with the dictation keys and, while Sayzen works, a word saying so. */
export function Console({ home, working }: { home: AssistantHome | undefined; working: boolean }) {
  const { t } = useTranslation("home");
  const { t: ta } = useTranslation("app");
  const { go } = useNavigation();
  const { settings } = useSettings();
  const notify = useToast();
  const [text, setText] = useState("");
  const [sending, setSending] = useState(false);
  const talking = !!home?.voice && home.voice.phase !== "ended";
  const { usage, check } = useFnKeyUsage();
  const { slot, binding, unavailable } = dictationShortcut(settings?.hotkeys, usage);
  const dictateKeys = useBindingKeys(binding);
  const talkKeys = useBindingKeys(usage?.persistent_command_ready === false ? undefined : settings?.hotkeys?.persistent_command);
  const shortcut = slot === "push_to_talk"
    ? binding?.activation === "double_tap_hold" ? "double_to_dictate" : "hold_to_dictate"
    : binding?.activation === "double_tap_toggle" ? "double_toggle" : "press_to_dictate";
  const dictation = unavailable ? <ShortcutSetup usage={usage} check={check} /> : dictateKeys.length > 0 ? (
    <span className="inline-flex flex-wrap items-center gap-1.5">
      {dictateKeys.map(key => <Kbd key={key}>{key}</Kbd>)}
      <span className="ml-0.5">{t(shortcut)}</span>
    </span>
  ) : !settings || binding ? null : (
    <Button size="sm" variant="ghost" onClick={() => go("settings", "dictation")}>{t("composer.set_shortcut")}</Button>
  );

  const send = async () => {
    const value = text.trim();
    if (!value || sending) return;
    setSending(true);
    try { await invoke("assistant_chat_send", { text: value }); setText(""); }
    catch (failure) { notify({ tone: "danger", title: t("chat.failed"), description: errorMessage(failure) }); }
    finally { setSending(false); }
  };
  const keyDown = (event: KeyboardEvent<HTMLTextAreaElement>) => {
    if (event.key === "Enter" && !event.shiftKey && !event.nativeEvent.isComposing) { event.preventDefault(); send(); }
  };

  return (
    <Feature className="!p-4">
      {home && !home.hasKey ? (
        // As tall as the box it stands in for, so the panel keeps its shape when the engine says there is no key.
        <div className="flex min-h-[44px] items-center justify-between gap-4 rounded-[8px] bg-tint px-3 py-1.5">
          <span className="text-[14px] font-medium text-ink" aria-live="polite">{t(unavailable ? "composer.shortcut_off" : "composer.where")}</span>
          <div className="text-[13.5px] text-ink-2">{dictation}</div>
        </div>
      ) : (
        <div className="flex items-end gap-2">
          <label className="flex min-h-[44px] min-w-0 flex-1 cursor-text items-center">
            <span className="sr-only">{t("composer.placeholder")}</span>
            <textarea
              rows={1} value={text} disabled={!home} onChange={event => setText(event.target.value)} onKeyDown={keyDown}
              placeholder={t("composer.placeholder")}
              className="field-sizing-content max-h-[160px] min-h-[24px] w-full resize-none bg-transparent py-2.5 text-[14.5px] leading-[1.5] text-ink outline-none placeholder:text-faint"
            />
          </label>
          <div className="flex shrink-0 items-center gap-2 pb-1.5">
            <button type="button" onClick={() => invoke("assistant_voice_toggle").catch(failure => notify({ tone: "danger", title: t("composer.talk_failed"), description: errorMessage(failure) }))}
              aria-pressed={talking}
              title={talkKeys.length ? `${t(talking ? "composer.stop_talking" : "composer.talk")} (${talkKeys.join(" ")})` : undefined}
              className={cx("inline-flex h-8 items-center gap-1.5 rounded-[8px] px-3 text-[13px] font-medium transition-[background-color,transform] duration-150 ease-out-soft active:scale-[0.98]",
                talking ? "bg-tint-strong text-ink" : "border border-line-strong text-ink-2 hover:bg-tint hover:text-ink")}>
              {talking ? <RiStopLine size={15} /> : <RiMicLine size={15} />}
              {t(talking ? "composer.stop_talking" : "composer.talk")}
            </button>
            <button type="button" onClick={send} disabled={!text.trim() || sending} aria-label={t("composer.send")} title={t("composer.send")}
              className="inline-flex size-8 items-center justify-center rounded-[8px] bg-accent text-on-accent transition-[opacity,transform] duration-150 ease-out-soft enabled:hover:opacity-90 enabled:active:scale-[0.98] disabled:opacity-40">
              <RiArrowUpLine size={17} />
            </button>
          </div>
        </div>
      )}
      {/* The footer's line is kept while the keys are still being asked for, so nothing above it jumps when they arrive. */}
      <div className="mt-3 flex h-[22px] items-center justify-between gap-3 border-t border-line pt-3 text-[12px] text-faint [box-sizing:content-box]">
        {home && !home.hasKey ? <>
          <span className="text-muted">{t("composer.no_key")}</span>
          <Button variant="ghost" size="sm" onClick={() => go("settings", platform() === "macos" ? "assistant" : "ai")}>{t("composer.add_key")}</Button>
        </> : <span className="flex items-center gap-1.5">{dictation}</span>}
        {working && <span className="sz-shimmer text-[12px] font-medium" role="status">{ta("state.working")}</span>}
        {platform() === "macos" && home?.hasKey && (
          <button type="button" onClick={() => go("settings", "assistant")}
            className="-mr-1 flex h-7 items-center gap-1 rounded-[8px] px-1 text-muted transition-colors hover:bg-tint hover:text-ink">
            {t("composer.computer")}<RiArrowRightSLine size={14} aria-hidden />
          </button>
        )}
      </div>
    </Feature>
  );
}
