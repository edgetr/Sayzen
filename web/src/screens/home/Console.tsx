import { RiArrowRightSLine, RiArrowUpLine, RiMicLine, RiStopLine } from "@remixicon/react";
import { useEffect, useState, type KeyboardEvent } from "react";
import { useTranslation } from "react-i18next";
import { errorMessage, invoke, platform } from "@/lib/bridge";
import { dictationShortcut } from "@/lib/dictationShortcut";
import { useDictationSetup } from "@/lib/useDictationSetup";
import { useSettings } from "@/lib/settings";
import { useBindingKeys } from "@/lib/useBindingKeys";
import { useNavigation } from "@/app/navigation";
import { Button, Feature, Kbd, cx, useToast } from "@/ui";
import { type AssistantHome } from "./types";

/** A grant can arrive after the system prompt closes, without a window focus event. */
function PermissionButton({ permission, denied, check }: {
  denied?: boolean;
  permission: "microphone" | "accessibility" | "input_monitoring";
  check: () => void;
}) {
  const { t } = useTranslation("home");
  const notify = useToast();
  const [pending, setPending] = useState(false);
  useEffect(() => {
    if (!pending) return;
    const timer = window.setTimeout(() => { check(); setPending(false); }, 2000);
    return () => window.clearTimeout(timer);
  }, [check, pending]);
  const request = async () => {
    setPending(true);
    try { if (await invoke<boolean>(`request_${permission}_permission`)) check(); }
    catch (failure) {
      setPending(false);
      notify({ tone: "danger", title: t("composer.open_failed"), description: errorMessage(failure) });
    }
  };
  return <Button size="sm" disabled={pending} onClick={request}>
    {t(permission === "microphone" && (denied || platform() === "windows") ? "composer.microphone_settings" : `composer.open_${permission}`)}
  </Button>;
}

function DictationStatus({ usage, check, retry, permissions, provider: model, failed }: ReturnType<typeof useDictationSetup>) {
  const { t } = useTranslation("home");
  const { go } = useNavigation();
  const { settings } = useSettings();
  const { slot, binding, unavailable } = dictationShortcut(settings?.hotkeys, usage);
  const dictateKeys = useBindingKeys(binding);
  const shortcut = slot === "push_to_talk"
    ? binding?.activation === "double_tap_hold" ? "double_to_dictate" : "hold_to_dictate"
    : binding?.activation === "double_tap_toggle" ? "double_toggle" : "press_to_dictate";
  if (failed) return <Button size="sm" onClick={retry}>{t("composer.retry_setup")}</Button>;
  if (!permissions || !model) return null;
  // Registered combinations can keep working without the modifier listener.
  const permission = !permissions.microphone ? "microphone"
    : unavailable && !permissions.accessibility ? "accessibility"
    : unavailable && !permissions.input_monitoring ? "input_monitoring" : null;
  if (permission) return <>
    <span>{t(permission === "microphone" ? "composer.microphone_off" : "composer.shortcut_off")}</span>
    <PermissionButton key={permission} permission={permission} denied={permissions.microphone_denied} check={check} />
  </>;
  if (!model.model_ready) {
    if (model.model_state === "loading" || model.model_state === "downloading") return t("composer.model_loading");
    return <>
      <span>{t("composer.model_missing")}</span>
      <Button size="sm" onClick={() => go("settings", "dictation")}>{t("composer.choose_model")}</Button>
    </>;
  }
  if (unavailable) return <>
    <span>{t("composer.shortcut_off")}</span>
    <Button size="sm" onClick={() => go("settings", "dictation")}>{t("composer.check_shortcuts")}</Button>
  </>;
  return dictateKeys.length > 0 ? (
    <span className="inline-flex flex-wrap items-center gap-1.5">
      {dictateKeys.map(key => <Kbd key={key}>{key}</Kbd>)}
      <span className="ml-0.5">{t(shortcut)}</span>
    </span>
  ) : !settings || binding ? null : (
    <Button size="sm" variant="ghost" onClick={() => go("settings", "dictation")}>{t("composer.set_shortcut")}</Button>
  );
}

/** Home's composer: one raised panel with the box to tell Sayzen something, Talk and Send beside it, and the dictation
 *  keys under it. Without a provider key it offers dictation and the way to set the Assistant up. */
export function Console({ home }: { home: AssistantHome | undefined }) {
  const { t } = useTranslation("home");
  const { go } = useNavigation();
  const { settings } = useSettings();
  const notify = useToast();
  const [text, setText] = useState("");
  const [sending, setSending] = useState(false);
  const talking = !!home?.voice && home.voice.phase !== "ended";
  const setup = useDictationSetup();
  const talkKeys = useBindingKeys(setup.usage?.persistent_command_ready === false ? undefined : settings?.hotkeys?.persistent_command);
  const dictation = <DictationStatus {...setup} />;

  const send = async () => {
    const value = text.trim();
    if (!value || sending) return;
    setSending(true);
    try { await invoke("assistant_chat_send", { text: value }); setText(current => current === text ? "" : current); }
    catch (failure) { notify({ tone: "danger", title: t("chat.failed"), description: errorMessage(failure) }); }
    finally { setSending(false); }
  };
  const keyDown = (event: KeyboardEvent<HTMLTextAreaElement>) => {
    if (event.key === "Enter" && !event.shiftKey && !event.nativeEvent.isComposing) { event.preventDefault(); send(); }
  };

  return (
    <Feature className="!p-4">
      {home && !home.hasKey ? (
        <div className="flex min-h-8 items-center justify-between gap-4 text-[13.5px] text-ink-2">
          <div className="flex min-w-0 flex-wrap items-center gap-3" aria-live="polite">
            {dictation}
          </div>
          <Button size="sm" onClick={() => go("settings", platform() === "macos" ? "assistant" : "ai")}>{t("composer.add_key")}</Button>
        </div>
      ) : (
        <div className="flex items-end gap-2">
          <label className="flex min-h-[44px] min-w-0 flex-1 cursor-text items-center">
            <span className="sr-only">{t("composer.placeholder")}</span>
            <textarea
              rows={1} value={text} disabled={!home} onChange={event => setText(event.target.value)} onKeyDown={keyDown}
              placeholder={t("composer.placeholder")}
              className="field-sizing-content max-h-[160px] min-h-[24px] w-full resize-none bg-transparent py-2.5 text-[14.5px] leading-[1.5] text-ink rounded-[5px] placeholder:text-faint"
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
      {/* The line is kept while the keys are still being asked for, so nothing under it jumps when they arrive. */}
      {(!home || home.hasKey) && (
        <div className="mt-1 flex min-h-7 items-center justify-between gap-3 text-[12px] text-faint">
          <span className="flex flex-wrap items-center gap-1.5" aria-live="polite">{dictation}</span>
          {platform() === "macos" && home?.hasKey && (
            <button type="button" onClick={() => go("settings", "assistant")}
              className="-mr-1 flex h-7 items-center gap-1 rounded-[8px] px-1 text-muted transition-colors hover:bg-tint hover:text-ink">
              {t("composer.computer")}<RiArrowRightSLine size={14} aria-hidden />
            </button>
          )}
        </div>
      )}
    </Feature>
  );
}
