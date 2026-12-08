import { platform } from "@/lib/bridge";
import { Section } from "@/ui";
import { PreferenceRow, useT } from "./parts";

export default function General() {
  const { t } = useT();
  return (
    <>
      <Section title={t("general.startup")}>
        <PreferenceRow name="launch_at_login" title={t("general.launch_at_login")} />
        {/* Windows has a taskbar and a tray that Sayzen doesn't hide: these two mean nothing there. */}
        {platform() !== "windows" && <PreferenceRow name="show_in_dock" title={t("general.show_in_dock")} />}
        {platform() !== "windows" && <PreferenceRow name="show_in_topbar" title={t("general.show_in_menu_bar")} />}
      </Section>
      <Section title={t("general.while_dictating")}>
        <PreferenceRow name="interaction_sounds" title={t("general.sounds")} />
        <PreferenceRow name="copy_to_clipboard" title={t("general.clipboard")} />
        <PreferenceRow name="mute_background" title={t("general.mute")} />
      </Section>
      {/* On by default; the engine offers the agent tool only while it is on (WebCoordinator availableTools). */}
      <Section title={t("general.beta")}>
        <PreferenceRow name="beta_features_enabled" title={t("general.beta_features")} description={t("general.beta_features_note")} />
      </Section>
    </>
  );
}
