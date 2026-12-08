import { useEffect, useState, type FormEvent } from "react";
import { useTranslation } from "react-i18next";
import { RiExternalLinkLine } from "@remixicon/react";
import { invoke } from "@/lib/bridge";
import { useSettings } from "@/lib/settings";
import { Button, Callout, Card, FormField, Tabs, TextField } from "@/ui";
import { Done, Keys, StepFooter, StepFrame, useAction } from "./parts";
import { useBindingKeys } from "@/lib/useBindingKeys";
import { hasKey, providerKeyPages, type Provider, type ProviderSettings } from "./engine";
import { useProviderSettings } from "./Model";
import type { StepProps } from "./index";

const providers: Provider[] = ["anthropic", "openai", "openrouter"];
const providerNames: Record<Provider, string> = { anthropic: "Anthropic", openai: "OpenAI", openrouter: "OpenRouter" };

export function AssistantStep({ next, back }: StepProps) {
  const { t } = useTranslation("onboarding");
  const { settings } = useSettings();
  const keys = useBindingKeys(settings?.hotkeys?.command);
  const { settings: provider, setSettings } = useProviderSettings();
  const [choice, setChoice] = useState<Provider>();
  const [key, setKey] = useState("");
  const [justSaved, setJustSaved] = useState(false);
  const { busy, error, run, clearError } = useAction();

  useEffect(() => { if (provider && !choice) setChoice(provider.llm_provider); }, [provider, choice]);

  const selected = choice ?? "anthropic";
  const saved = hasKey(provider, selected);

  // The assistant uses the chosen provider; make it the selected one when it changes.
  const select = async (value: Provider) => {
    if (provider?.llm_provider === value) return;
    setSettings(await invoke<ProviderSettings>("sayzen_save_provider_settings", { settings: { llm_provider: value } }));
  };

  const save = (event: FormEvent) => {
    event.preventDefault();
    if (!key.trim()) return;
    run(async () => {
      await select(selected);
      const result = await invoke<ProviderSettings>("sayzen_save_key", { provider: selected, apiKey: key.trim() });
      setSettings(result);
      setJustSaved(true);
    }).finally(() => setKey("")); // The key never stays on the page, saved or not.
  };

  const proceed = () => run(async () => { if (saved) await select(selected); next(); });

  return (
    <StepFrame
      title={t("assistant.title")}
      footer={
        <StepFooter onBack={back}>
          {saved
            ? <Button variant="primary" onClick={proceed}>{t("continue")}</Button>
            : <Button onClick={next}>{t("assistant.later")}</Button>}
        </StepFooter>
      }
    >
      <div className="grid grid-cols-[1fr_1.25fr] gap-5">
        <Card className="flex flex-col justify-between gap-8 !p-7">
          <div className="sz-label">{t("assistant.how")}</div>
          <div>
            <Keys keys={keys} large />
            <p className="mt-4 text-[24px] leading-[1.25] font-semibold tracking-[-0.02em] text-ink">{t("assistant.hold")}</p>
            <p className="mt-3 text-[13px] text-muted">{t("assistant.example")}</p>
          </div>
        </Card>
        <Card className="!p-7">
          <form onSubmit={save} className="flex flex-col gap-5">
            <Tabs<Provider>
              value={selected}
              onChange={value => { setChoice(value); setJustSaved(false); clearError(); }}
              options={providers.map(value => ({ value, label: providerNames[value] }))}
              className="self-start"
            />
            <div aria-live="polite"><FormField
              label={t("assistant.key_label", { provider: providerNames[selected] })}
              hint={saved && !key ? <Done>{justSaved ? t("assistant.saved_now") : t("assistant.saved")}</Done> : undefined}
            >
              <TextField
                type="password"
                value={key}
                onChange={event => { setKey(event.target.value); setJustSaved(false); }}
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
