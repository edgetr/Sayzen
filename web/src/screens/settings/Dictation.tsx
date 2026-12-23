import { RiMicLine, RiStopFill } from "@remixicon/react";
import { voiceLevel } from "@/lib/voiceLevel";
import { useEffect, useState } from "react";
import { invoke, listen } from "@/lib/bridge";
import { useSettings } from "@/lib/settings";
import { isEnglishOnly, type SpeechModel } from "@/lib/speechModels";
import { useAnswered, useNative } from "@/lib/useNative";
import { Button, LevelBars, Section, Select, SettingRow, Toggle, useToast } from "@/ui";
import { FnKeyNotice } from "./FnKeyNotice";
import { Hotkeys } from "./Hotkeys";
import { Choice, PreferenceRow, SectionLoading, useRun, useT } from "./parts";
import { SpeechModels } from "./SpeechModels";

type Microphone = { id: string; name: string; is_default?: boolean; is_bluetooth?: boolean; is_virtual?: boolean };

/** Sayzen hears English, or any language a Whisper model knows, which it detects as you speak. Parakeet hears English. */
type Spoken = "en" | "any";

function Languages() {
  const { t } = useT();
  const { settings, update } = useSettings();
  const run = useRun();
  const { data: models } = useNative<SpeechModel[]>("sayzen_get_whisper_models", {}, ["sayzen-provider-settings-changed"]);
  const value: Spoken = settings?.selected_languages?.[0] === "any" ? "any" : "en";
  const set = (next: Spoken) => run(() => update({ type: "set_selected_languages", languages: [next] }));
  const selected = models?.find(model => model.selected);
  return (
    <SettingRow
      title={t("dictation.languages")}
      description={value === "any" && selected && isEnglishOnly(selected) ? t("dictation.english_only") : undefined}
      control={
        <Choice<Spoken>
          label={t("dictation.languages")}
          value={value}
          onChange={set}
          options={(["en", "any"] as const).map(option => ({ value: option, label: t(`dictation.language_${option}`) }))}
        />
      }
    />
  );
}

/** Live input level from the engine's microphone monitor, while the person is testing. */
function MicrophoneTest({ device }: { device: string }) {
  const { t } = useT();
  const notify = useToast();
  const [testing, setTesting] = useState(false);
  const [levels, setLevels] = useState<number[]>([]);
  useEffect(() => {
    if (!testing) return;
    const fail = (message: string) => { notify({ tone: "danger", title: t("dictation.test_failed"), description: message }); setTesting(false); };
    const stopLevels = listen<number>("amplitude-update", value => {
      const level = voiceLevel((Number(value) || 0) / 100);
      setLevels(current => [...current.slice(-9), level]);
    });
    const stopErrors = listen<{ message?: string }>("mic-monitor-error", error => fail(error?.message ?? ""));
    const start = () => { invoke("start_mic_monitor").catch(error => fail(error?.message ?? String(error))); };
    start();
    // Changing any setting stops the engine's monitor; listen again a moment later, as onboarding's test does.
    let restart = 0;
    const stopSettings = listen("settings-changed", () => { window.clearTimeout(restart); restart = window.setTimeout(start, 150); });
    return () => { stopLevels(); stopErrors(); stopSettings(); window.clearTimeout(restart); invoke("stop_mic_monitor").catch(() => {}); setLevels([]); };
  }, [testing, device, notify, t]);
  return (
    <div className="flex items-center gap-4">
      <Button size="sm" aria-pressed={testing} onClick={() => setTesting(value => !value)}
        icon={testing ? <RiStopFill size={14} aria-hidden /> : <RiMicLine size={15} aria-hidden />}>
        {testing ? t("dictation.stop_test") : t("dictation.test")}
      </Button>
      {testing && (
        <div role="meter" aria-label={t("dictation.level")} aria-valuemin={0} aria-valuemax={100} aria-valuenow={Math.round((levels.at(-1) ?? 0) * 100)}>
          <LevelBars levels={[...Array(Math.max(0, 10 - levels.length)).fill(0), ...levels]} />
        </div>
      )}
      <span className="text-[13px] text-muted" aria-live="polite">{testing ? t("dictation.testing") : ""}</span>
    </div>
  );
}

function MicrophoneSection() {
  const { t } = useT();
  const { settings, update } = useSettings();
  const run = useRun();
  // The list comes again when the Mac's input changes or a microphone comes or goes.
  const { data: microphones } = useNative<Microphone[]>("get_microphone_list", {}, ["settings-changed", "microphones-changed"]);
  const value = settings?.microphone_mode === "static" && settings.preferred_microphone_reference ? settings.preferred_microphone_reference : "system";
  const list = microphones ?? [];
  const system = list.find(item => item.is_default);
  const missing = value !== "system" && !list.some(item => item.id === value);
  const active = value === "system" ? system : list.find(item => item.id === value);
  const kind = (item: Microphone) => item.is_bluetooth ? ` (${t("dictation.bluetooth_short")})` : item.is_virtual ? ` (${t("dictation.virtual_short")})` : "";
  return (
    <Section title={t("dictation.microphone")}>
      <SettingRow
        title={t("dictation.input")}
        hint={active?.is_bluetooth ? t("dictation.bluetooth_hint") : undefined}
        control={
          <Select
            aria-label={t("dictation.input")}
            className="w-[280px]"
            value={value}
            onChange={event => run(() => event.target.value === "system" ? update({ type: "select_system_microphone" }) : update({ type: "select_static_microphone", reference: event.target.value }))}
            options={[
              { value: "system", label: system ? t("dictation.system_named", { name: system.name }) : t("dictation.system") },
              ...list.map(item => ({ value: item.id, label: item.name + kind(item) })),
              ...(missing ? [{ value, label: t("dictation.disconnected", { name: settings?.preferred_microphone_name ?? value }) }] : []),
            ]}
          />
        }
      >
        {/* A new system input restarts a running test on it. */}
        <MicrophoneTest device={value === "system" ? `system:${system?.id ?? ""}` : value} />
      </SettingRow>
      <SettingRow
        title={t("dictation.virtual")}
        control={<Toggle label={t("dictation.virtual")} checked={settings?.show_virtual_microphones ?? false} onChange={enabled => run(() => update({ type: "set_show_virtual_microphones", enabled }))} />}
      />
    </Section>
  );
}

/** Where the dictation pill sits above the bottom of the screen, in points. */
const pillPositions = [{ key: "bottom", offset: 0 }, { key: "raised", offset: 40 }, { key: "high", offset: 80 }] as const;

function DictationSection() {
  const { t } = useT();
  const { settings, update } = useSettings();
  const run = useRun();
  const offset = settings?.floating_controls_vertical_offset ?? 0;
  const position = pillPositions.reduce((best, item) => Math.abs(item.offset - offset) < Math.abs(best.offset - offset) ? item : best).key;
  return (
    <>
      <Section title={t("dictation.speech")}>
        <Languages />
        <SettingRow
          title={t("hotkeys.enter_to_paste")}
          control={<Toggle label={t("hotkeys.enter_to_paste")} checked={settings?.hotkeys?.enter_to_paste ?? true} onChange={enabled => run(() => update({ type: "set_enter_to_paste", enabled }))} />}
        />
        <PreferenceRow name="learn_corrections" title={t("dictation.learn")} />
      </Section>
      {/* What hears the words: the speech models on this computer, right under the language they are chosen for. */}
      <SpeechModels />
      <MicrophoneSection />
      <FnKeyNotice showListener className="mb-4" />
      <Hotkeys />
      <Section title={t("dictation.pill")}>
        <SettingRow
          title={t("dictation.pill_position")}
          control={
            <Choice
              label={t("dictation.pill_position")}
              value={position}
              onChange={key => run(() => update({ type: "set_floating_controls_vertical_offset", offset: pillPositions.find(item => item.key === key)!.offset }))}
              options={pillPositions.map(item => ({ value: item.key, label: t(`dictation.pill_${item.key}`) }))}
            />
          }
        />
        <PreferenceRow name="live_words" title={t("dictation.live_words")} />
      </Section>
    </>
  );
}

/** Drawn once the answers its layout depends on are in, so it opens whole instead of filling in. */
export default function Dictation() {
  return useAnswered(["sayzen_get_whisper_models", "get_microphone_list"]) ? <DictationSection /> : <SectionLoading />;
}
