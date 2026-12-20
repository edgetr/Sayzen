import { useState, type FormEvent } from "react";
import { useTranslation } from "react-i18next";
import { RiExternalLinkLine } from "@remixicon/react";
import { invoke } from "@/lib/bridge";
import { useFnKeyUsage } from "@/lib/dictationShortcut";
import { useSettings } from "@/lib/settings";
import { Button, Callout, Card, FormField, Tabs, TextField } from "@/ui";
import { Done, Keys, StepFooter, StepFrame, useAction } from "./parts";
import { useBindingKeys } from "@/lib/useBindingKeys";
import { assistantProvider, hasKey, providerKeyPages, type Provider, type ProviderSettings } from "./engine";
import { useProviderSettings } from "./Model";
import type { StepProps } from "./index";

const providers: Provider[] = ["anthropic", "openai", "openrouter"];
const providerNames: Record<Provider, string> = { anthropic: "Anthropic", openai: "OpenAI", openrouter: "OpenRouter" };

export function AssistantStep({ next, back }: StepProps) {
  const { t } = useTranslation("onboarding");
  const { settings } = useSettings();
  const { usage } = useFnKeyUsage();
  const command = usage?.command_ready === false ? undefined : settings?.hotkeys?.command;
  const conversation = usage?.persistent_command_ready === false ? undefined : settings?.hotkeys?.persistent_command;
  const keys = useBindingKeys(command);
  const talkKeys = useBindingKeys(conversation);
  const { settings: provider, setSettings } = useProviderSettings();
  const [choice, setChoice] = useState<Provider>();
  const [key, setKey] = useState("");
  const [justSaved, setJustSaved] = useState(false);
  const { busy, error, run, clearError } = useAction();

  const selected = choice ?? (provider ? assistantProvider(provider) : "anthropic");
  const saved = hasKey(provider, selected);

  // Preserve a custom Assistant model when adding its key. On a switch, use the new provider's own model.
  const select = async (current: ProviderSettings) => {
    if (assistantProvider(current) === selected) return;
    const settings = current.assistant_orchestrator_provider
      ? { assistant_orchestrator_provider: selected, assistant_orchestrator_model: current[`${selected}_model`] }
      : { llm_provider: selected };
    setSettings(await invoke<ProviderSettings>("sayzen_save_provider_settings", { settings }));
  };

  const save = (event: FormEvent) => {
    event.preventDefault();
    const apiKey = key.trim();
    if (!apiKey || busy) return;
    setKey("");
    run(async () => {
      const result = await invoke<ProviderSettings>("sayzen_save_key", { provider: selected, apiKey });
      setSettings(result);
      setJustSaved(true);
      await select(result);
    });
  };

  const proceed = () => run(async () => { if (provider && saved) await select(provider); next(); });

  return (
    <StepFrame
      title={t("assistant.title")}
      footer={
        <StepFooter onBack={back}>
          {saved
            ? <Button variant="primary" disabled={busy} onClick={proceed}>{t("continue")}</Button>
            : <Button disabled={busy} onClick={next}>{t("assistant.later")}</Button>}
        </StepFooter>
      }
    >
      <div className="grid grid-cols-[1fr_1.25fr] gap-5">
        <Card className="flex flex-col justify-between gap-6 !p-7">
          <div className="sz-label">{t("assistant.how")}</div>
          {command && <div>
            <p className="flex flex-wrap items-center gap-2 text-[14px] font-medium text-ink">
              <Keys keys={keys} />{t(command.activation === "double_tap_hold" ? "assistant.double_hold" : "assistant.hold")}
            </p>
            <p className="mt-2 text-[13px] text-muted">{t("assistant.example")}</p>
          </div>}
          <div>
            <p className="flex flex-wrap items-center gap-2 text-[14px] font-medium text-ink">
              {conversation ? <><Keys keys={talkKeys} />{t(conversation.activation === "double_tap_toggle" ? "assistant.double" : "assistant.press")}</> : t("assistant.home")}
            </p>
            <p className="mt-2 text-[13px] text-muted">{t("assistant.follow_up")}</p>
          </div>
        </Card>
        <Card className="!p-7">
          <form onSubmit={save} className="flex flex-col gap-5">
            <Tabs<Provider>
              value={selected}
              onChange={value => { if (!busy) { setChoice(value); setKey(""); setJustSaved(false); clearError(); } }}
              options={providers.map(value => ({ value, label: providerNames[value] }))}
              className="self-start"
            />
            <div aria-live="polite"><FormField
              label={t("assistant.key_label", { provider: providerNames[selected] })}
              hint={saved && !key ? <Done>{justSaved ? t("assistant.saved_now") : t("assistant.saved")}</Done> : undefined}
            >
              <TextField
                type="password"
                disabled={busy || (!choice && !provider)}
                value={key}
                // A settings refresh must never move a draft key to a different provider.
                onChange={event => { setChoice(selected); setKey(event.target.value); setJustSaved(false); }}
                placeholder={saved ? t("assistant.replace_placeholder") : t("assistant.placeholder")}
                autoComplete="off"
              />
            </FormField></div>
            <div className="flex items-center justify-between gap-3">
              <Button
                variant="ghost"
                size="sm"
                icon={<RiExternalLinkLine size={14} />}
                onClick={() => { invoke("open_external", { url: providerKeyPages[selected] }).catch(() => {}); }}
              >
                {t("assistant.get_key", { provider: providerNames[selected] })}
              </Button>
              <Button type="submit" variant={saved ? "secondary" : "primary"} loading={busy} disabled={!key.trim()}>{t("assistant.save")}</Button>
            </div>
            {/* The key is optional: dictation works without one, cleaned up on this Mac where Apple Intelligence runs. */}
            <p className="text-[13px] text-muted">
              {t(provider?.on_device?.available && provider.cleanup_engine !== "provider" ? "assistant.key_note" : "assistant.key_note_without")}
            </p>
          </form>
        </Card>
      </div>
      {error && <Callout tone="danger">{error}</Callout>}
    </StepFrame>
  );
}
