import { useEffect, useState } from "react";
import { useTranslation } from "react-i18next";
import { invoke, platform } from "@/lib/bridge";
import { useSettings } from "@/lib/settings";
import { useAnswered, useNative } from "@/lib/useNative";
import { Button, Dialog, LoadError, Section, Select, SettingRow, Toggle, useToast } from "@/ui";
import { AccessHelp } from "./AccessHelp";
import type { ComputerStatus } from "./ComputerUse";
import { Path, PreferenceRow, SectionLoading, Status, useBusy, useRun, useT } from "./parts";

type Permissions = { microphone: boolean; accessibility: boolean; input_monitoring?: boolean; screen_recording?: boolean };
type Locations = { data: string; models: string };
/** Swift: AppBackend "get_storage_usage", in bytes. */
type Usage = { recordings: number; history: number; models: number; worktrees: number };

function size(bytes: number, language: string) {
  const units = ["byte", "kilobyte", "megabyte", "gigabyte"] as const;
  let value = bytes, unit = 0;
  while (value >= 1000 && unit < units.length - 1) { value /= 1000; unit++; }
  return new Intl.NumberFormat(language, { style: "unit", unit: units[unit], unitDisplay: "short", maximumFractionDigits: value < 10 && unit > 0 ? 1 : 0 }).format(value);
}

/** How long recordings are kept; their words stay in History either way. */
function Retention() {
  const { t } = useT();
  const run = useRun();
  const { settings, update } = useSettings();
  const days = settings?.recording_retention_days ?? 30;
  return (
    <SettingRow
      title={t("privacy.retention")}
      description={t("privacy.retention_note")}
      control={<Select aria-label={t("privacy.retention")} className="!w-[180px]" value={String(days)} disabled={!settings}
        onChange={event => run(() => update({ type: "set_recording_retention", days: Number(event.target.value) }))}
        options={[7, 30, 0, -1].map(value => ({ value: String(value), label: t(`privacy.retention_options.${value === 0 ? "forever" : value === -1 ? "never" : value}`) }))} />}
    />
  );
}

/** What Sayzen keeps on this Mac, by kind. */
function StorageUsage() {
  const { t } = useT();
  const { i18n } = useTranslation();
  const { data } = useNative<Usage>("get_storage_usage", {}, ["history-updated"]);
  const kinds = ["recordings", "history", "models", "worktrees"] as const;
  return (
    <SettingRow title={t("privacy.usage")}>
      <dl className="grid grid-cols-[1fr_auto] gap-x-6 gap-y-1.5 text-[13px]">
        {kinds.map(kind => (
          <div key={kind} className="contents">
            <dt className="text-muted">{t(`privacy.usage_kinds.${kind}`)}</dt>
            <dd className="text-right text-ink-2 tabular-nums">{data ? (data[kind] > 0 ? size(data[kind], i18n.language) : t("privacy.usage_none")) : "—"}</dd>
          </div>
        ))}
      </dl>
    </SettingRow>
  );
}

function DeleteHistory() {
  const { t } = useT();
  const run = useRun();
  const notify = useToast();
  const [open, setOpen] = useState(false);
  const [busy, during] = useBusy();
  const confirm = async () => {
    const done = await during("delete", () => run(async () => { await invoke("delete_all_history"); return true; }));
    setOpen(false);
    if (done) notify({ tone: "success", title: t("privacy.deleted") });
  };
  return (<>
    <SettingRow
      title={t("privacy.delete_all")}
      control={<Button size="sm" variant="danger" onClick={() => setOpen(true)}>{t("privacy.delete_all_button")}</Button>}
    />
    <Dialog
      open={open}
      onClose={() => setOpen(false)}
      title={t("privacy.delete_title")}
      description={t("privacy.delete_description")}
      actions={<>
        <Button variant="ghost" onClick={() => setOpen(false)}>{t("common.cancel")}</Button>
        <Button variant="destructive" loading={busy === "delete"} onClick={confirm}>{t("privacy.delete_confirm")}</Button>
      </>}
    />
  </>);
}

function PermissionRow({ name, granted, onRequest }: { name: Exclude<keyof Permissions, "accessibility">; granted?: boolean; onRequest: () => void }) {
  const { t } = useT();
  return (
    <SettingRow
      title={t(`privacy.${name}`)}
      description={platform() === "windows" && name === "microphone" ? t("privacy.microphone_note_windows") : name === "screen_recording" ? t("privacy.optional") : undefined}
      control={granted === undefined ? null : granted
        ? <Status tone="success">{t("privacy.allowed")}</Status>
        : <><Status tone="warning">{t("privacy.not_allowed")}</Status><Button size="sm" variant="primary" onClick={onRequest} aria-label={`${t("privacy.allow")} ${t(`privacy.${name}`)}`}>{t("privacy.allow")}</Button></>}
    />
  );
}

function CommandPictures() {
  const { t } = useT();
  const { data, error, reload } = useNative<ComputerStatus>("computer_status");
  if (!data) return error ? <LoadError error={error} onRetry={reload} /> : null;
  if (data.enabled) return <SettingRow title={t("privacy.see_screen")} description={t("privacy.see_screen_paused")}
    control={<Toggle checked={false} disabled label={t("privacy.see_screen")} onChange={() => {}} />} />;
  return <PreferenceRow name="commands_see_screen" title={t("privacy.see_screen")} description={t("privacy.see_screen_note")} />;
}

function PrivacySection() {
  const { t } = useT();
  const run = useRun();
  const { data: permissions, reload } = useNative<Permissions>("check_permissions", {}, ["mac-access-changed"]);
  // Back from System Settings or Windows' privacy page: the row shows what was changed there.
  useEffect(() => {
    window.addEventListener("focus", reload);
    return () => window.removeEventListener("focus", reload);
  }, [reload]);
  const { data: locations } = useNative<Locations>("get_data_locations");
  const request = (command: string) => run(async () => { await invoke(command); reload(); });
  const reveal = (kind: keyof Locations) => run(() => invoke("reveal_data_location", { kind }));
  return (
    <>
      <Section title={t("privacy.history")}>
        <PreferenceRow name="save_history" title={t("privacy.save_history")} />
        <Retention />
        <DeleteHistory />
      </Section>
      <Section title={t("privacy.commands")}>
        {platform() === "macos" ? <CommandPictures />
          : <PreferenceRow name="commands_see_screen" title={t("privacy.see_screen")} description={t("privacy.see_screen_note")} />}
      </Section>
      <Section title={t("privacy.permissions")}>
        <PermissionRow name="microphone" granted={permissions?.microphone} onRequest={() => request("request_microphone_permission")} />
        {platform() !== "windows" && (
          <SettingRow title={t("privacy.accessibility")}
            control={!permissions ? null : permissions.accessibility
              ? <Status tone="success">{t("privacy.allowed")}</Status>
              : <Button size="sm" variant="primary" onClick={() => request("request_accessibility_permission")}>{t("privacy.guide")}</Button>}>
            {permissions?.accessibility === false && <AccessHelp refresh={reload} />}
          </SettingRow>
        )}
        {platform() !== "windows" && <PermissionRow name="input_monitoring" granted={permissions?.input_monitoring} onRequest={() => request("request_input_monitoring_permission")} />}
        {platform() !== "windows" && <PermissionRow name="screen_recording" granted={permissions?.screen_recording} onRequest={() => request("request_screen_recording_permission")} />}
      </Section>
      <Section title={t("privacy.storage")}>
        {(["data", "models"] as const).map(kind => (
          <SettingRow
            key={kind}
            title={t(`privacy.location_${kind}`)}
            description={locations && <Path>{locations[kind]}</Path>}
            control={<Button size="sm" onClick={() => reveal(kind)} aria-label={t("privacy.show_named", { name: t(`privacy.location_${kind}`) })}>{t("privacy.show")}</Button>}
          />
        ))}
        <StorageUsage />
        <SettingRow title={t("privacy.keys")} control={<Status tone="plain">{t("privacy.keys_encrypted")}</Status>} />
      </Section>
    </>
  );
}

/** Drawn once the answers its layout depends on are in, so it opens whole instead of filling in. */
export default function Privacy() {
  const commands = ["get_storage_usage", "check_permissions", "get_data_locations"];
  if (platform() === "macos") commands.push("computer_status");
  return useAnswered(commands) ? <PrivacySection /> : <SectionLoading />;
}
