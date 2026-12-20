import { useCallback, useEffect, useState } from "react";
import { invoke, listen, platform } from "@/lib/bridge";
import { useSettings, type HotkeyBinding, type HotkeySlot } from "@/lib/settings";
import { useBindingKeys } from "@/lib/useBindingKeys";
import { Button, Callout, Dialog, Kbd, Section, SettingRow, Toggle, useConfirm } from "@/ui";
import { Choice, useRun, useT } from "./parts";

const slots: HotkeySlot[] = ["push_to_talk", "persistent", "command", "persistent_command", "paste_last", "annotate"];
/** Slots held down while speaking; the others start and stop with a press. */
const holdSlots = new Set<HotkeySlot>(["push_to_talk", "command"]);
/** Slots that do something at once with one press, never a double tap. */
const actionSlots = new Set<HotkeySlot>(["paste_last", "annotate"]);
/** Slots an engine may not have yet (Annotate, on Windows): shown only where the engine lists them. */
const optionalSlots = new Set<HotkeySlot>(["annotate"]);
type Captured = { binding: HotkeyBinding; display_primary: string; display_modifiers: string[] };
type Advisory = { kind: string; shortcut?: string } | null;

const isDoubleTap = (binding?: HotkeyBinding | null) => binding?.activation === "double_tap_hold" || binding?.activation === "double_tap_toggle";
const activation = (slot: HotkeySlot, double: boolean): HotkeyBinding["activation"] =>
  holdSlots.has(slot) ? (double ? "double_tap_hold" : "hold") : (double ? "double_tap_toggle" : "press");
/** The same keys, as the engine compares them; how they are pressed does not matter. */
const sameKeys = (a?: HotkeyBinding | null, b?: HotkeyBinding | null) => Boolean(a && b) && a!.primary_keycode === b!.primary_keycode
  && a!.primary_is_modifier === b!.primary_is_modifier && a!.required_flags === b!.required_flags && (a!.required_device_flags ?? 0) === (b!.required_device_flags ?? 0);
/** Double tap works with one key alone, not a combination. */
const singleKey = (binding: HotkeyBinding) => binding.required_flags === 0;

function Keys({ keys, label }: { keys: string[]; label: string }) {
  if (keys.length === 0) return <span className="sz-label">{label}</span>;
  return <span className="flex items-center gap-1" aria-label={keys.join(" ")}>{keys.map((key, index) => <Kbd key={index}>{key}</Kbd>)}</span>;
}

/** Records a new shortcut for one slot. Also opened from onboarding's Try it, for the dictation key. */
export function CaptureDialog({ slot, onClose }: { slot: HotkeySlot; onClose: () => void }) {
  const { t } = useT();
  const { settings, update } = useSettings();
  const run = useRun();
  const current = settings?.hotkeys?.[slot] ?? null;
  const [captured, setCaptured] = useState<Captured | null>(null);
  const [chosenDouble, setDouble] = useState<boolean>();
  const [advisory, setAdvisory] = useState<Advisory>(null);
  const [saving, setSaving] = useState(false);
  const [listening, setListening] = useState(true);
  const currentKeys = useBindingKeys(current);

  // While listening, every key goes to the engine; after one is caught, listening stops so the keyboard can reach the buttons.
  useEffect(() => {
    if (!listening) return;
    const stopCaptured = listen<Captured>("hotkey-captured", value => { if (value?.binding) { setCaptured(value); setListening(false); } });
    const stopCancelled = listen("hotkey-capture-cancelled", () => setListening(false));
    invoke("start_hotkey_capture").catch(() => setListening(false));
    return () => { stopCaptured(); stopCancelled(); invoke("stop_hotkey_capture").catch(() => {}); };
  }, [listening]);

  // Restoring a double tap on the Mac's held Command key must leave the regular Command intact.
  const paired = platform() === "macos" && !current && slot === "persistent_command" && captured?.binding.required_flags === 0
    && sameKeys(captured?.binding, settings?.hotkeys?.command) && !isDoubleTap(settings?.hotkeys?.command);
  const double = chosenDouble ?? (isDoubleTap(current) || paired);
  const binding = captured ? { ...captured.binding, activation: activation(slot, double && !actionSlots.has(slot) && singleKey(captured.binding)) } : null;
  useEffect(() => {
    setAdvisory(null);
    if (!binding) return;
    let alive = true;
    invoke<Advisory>("get_binding_advisory", { binding }).then(value => { if (alive) setAdvisory(value ?? null); }, () => {});
    return () => { alive = false; };
  }, [JSON.stringify(binding)]); // eslint-disable-line react-hooks/exhaustive-deps

  const conflict = binding ? slots.find(other => {
    const existing = settings?.hotkeys?.[other];
    if (other === slot || !sameKeys(existing, binding)) return false;
    // NativeHotkeys.canShare permits a hold paired with a hands-free double tap.
    if (platform() === "macos" && !actionSlots.has(slot) && !actionSlots.has(other)) {
      if (holdSlots.has(slot) && !isDoubleTap(binding) && existing?.activation === "double_tap_toggle") return false;
      if (holdSlots.has(other) && !isDoubleTap(existing) && binding.activation === "double_tap_toggle") return false;
    }
    return true;
  }) : undefined;
  const keys = captured ? [...captured.display_modifiers, captured.display_primary].filter(Boolean) : currentKeys;
  const doubleBlocked = Boolean(double && captured && !singleKey(captured.binding));

  const save = async () => {
    if (!binding) return;
    setSaving(true);
    const result = await run(() => conflict
      ? update({ type: "reassign_hotkey", from: conflict, to: slot, binding, from_binding: settings!.hotkeys[conflict]! })
      : update({ type: "set_hotkey", slot, binding }));
    setSaving(false);
    if (result) onClose();
  };
  const confirm = useConfirm();
  const turnOff = () => confirm({
    title: t("hotkeys.turn_off_title"),
    confirm: t("hotkeys.turn_off"),
    onConfirm: async () => { if (await run(() => update({ type: "set_hotkey", slot, binding: null }))) onClose(); },
  });
  const advisoryText = advisory?.kind === "bare_modifier" ? t("hotkeys.advisory_modifier")
    : advisory?.kind === "os_shortcut" ? (captured && !captured.binding.primary_is_modifier && captured.binding.required_flags === 0 ? t("hotkeys.advisory_single_key") : t("hotkeys.advisory_system", { shortcut: advisory.shortcut ?? "" }))
    : null;

  return (
    <Dialog
      open
      onClose={onClose}
      title={t(`hotkeys.${slot}.title`)}
      actions={<>
        {current && <Button variant="danger" className="mr-auto" onClick={turnOff}>{t("hotkeys.turn_off")}</Button>}
        <Button variant="secondary" onClick={onClose}>{t("common.cancel")}</Button>
        <Button variant="primary" disabled={!binding || doubleBlocked} loading={saving} onClick={save}>{conflict ? t("hotkeys.move_here") : t("common.save")}</Button>
      </>}
    >
      <div className="flex flex-col gap-4">
        <div className="flex min-h-[92px] flex-col items-center justify-center gap-2 rounded-[10px] border border-line bg-surface px-4 py-5" aria-live="polite">
          {keys.length > 0
            ? <span className="flex items-center gap-1.5">{keys.map((key, index) => <Kbd key={index} className="!h-9 !min-w-10 !rounded-[6px] !px-3 !text-[15px]">{key}</Kbd>)}</span>
            : <span className="text-[14px] text-muted">{t("hotkeys.press_now")}</span>}
          {listening
            ? <span className="sz-label">{t("hotkeys.listening")}</span>
            : <Button size="sm" variant="ghost" onClick={() => setListening(true)}>{captured ? t("hotkeys.record_again") : t("hotkeys.record")}</Button>}
        </div>
        {!actionSlots.has(slot) && <div className="flex items-center justify-between gap-4">
          <span className="text-[14px] text-ink">{t("hotkeys.how")}</span>
          <Choice
            label={t("hotkeys.how")}
            value={double ? "double" : "single"}
            onChange={value => setDouble(value === "double")}
            options={[
              { value: "single", label: holdSlots.has(slot) ? t("hotkeys.hold") : t("hotkeys.press") },
              { value: "double", label: t("hotkeys.double_tap") },
            ]}
          />
        </div>}
        {doubleBlocked && <Callout tone="warning">{t("hotkeys.double_tap_single")}</Callout>}
        {conflict && <Callout tone="warning" title={t("hotkeys.conflict_title")}>{t("hotkeys.conflict", { other: t(`hotkeys.${conflict}.title`) })}</Callout>}
        {advisoryText && <Callout tone="info">{advisoryText}</Callout>}
      </div>
    </Dialog>
  );
}

function HotkeyRow({ slot, onChange }: { slot: HotkeySlot; onChange: () => void }) {
  const { t } = useT();
  const { settings } = useSettings();
  const binding = settings?.hotkeys?.[slot];
  const keys = useBindingKeys(binding);
  // How the keys are used (hold, press or double tap) sits beside them as a small label.
  const how = isDoubleTap(binding) ? t("hotkeys.double_tap") : holdSlots.has(slot) ? t("hotkeys.hold") : t("hotkeys.press");
  return (
    <SettingRow
      title={t(`hotkeys.${slot}.title`)}
      control={<>
        {binding && keys.length > 0 && <span className="sz-label mr-1">{how}</span>}
        <Keys keys={binding ? keys : []} label={t("hotkeys.not_set")} />
        <Button size="sm" onClick={onChange} aria-label={t("hotkeys.change_named", { name: t(`hotkeys.${slot}.title`) })}>{t("hotkeys.change")}</Button>
      </>}
    />
  );
}

export function Hotkeys() {
  const { t } = useT();
  const { settings, update } = useSettings();
  const run = useRun();
  const [editing, setEditing] = useState<HotkeySlot | null>(null);
  const close = useCallback(() => setEditing(null), []);
  return (
    <Section title={t("hotkeys.title")}>
      {slots.filter(slot => !optionalSlots.has(slot) || (settings?.hotkeys && slot in settings.hotkeys))
        .map(slot => <HotkeyRow key={slot} slot={slot} onChange={() => setEditing(slot)} />)}
      <SettingRow
        title={t("hotkeys.enter_to_paste")}
        control={<Toggle label={t("hotkeys.enter_to_paste")} checked={settings?.hotkeys?.enter_to_paste ?? true} onChange={enabled => run(() => update({ type: "set_enter_to_paste", enabled }))} />}
      />
      {editing && <CaptureDialog slot={editing} onClose={close} />}
    </Section>
  );
}
