// Development only: simulated engine commands for Settings › Meetings. Shapes must match WebCoordinator+Meetings.swift
// (meetingsStatus) and Meetings.swift (the snapshot's `meeting`): meetings_status, meeting_stop, meeting_open_note,
// meeting_retry; event meetings-changed. The island's offer and cards are played by dev/displays.html?meeting=… instead.
// ?meeting=recording: a Zoom call is being recorded (Settings › Meetings shows it with Stop; Stop writes the note).
// ?meeting=writing: its notes are being written. ?meeting=unsupported: a Mac before macOS 14.2.
// ?meeting=unsaved: a finished meeting's note couldn't be saved; Try again saves it.
// ?meeting=audio: the meeting note (notes/n-review) has its audio kept, and Save audio… (meeting_audio_export) saves
// it; ?meeting=audiogone: kept, but the recording's file is gone; ?meeting=audiocancel: the save panel is cancelled.
(() => {
  const params = new URLSearchParams(location.search);
  const mode = params.get("meeting") ?? "";
  const mock = window.__mock;
  const state = mock.state;
  // MeetingCatalog.services: id, name, and whether it is only a site.
  state.meetingServices = [
    { id: "zoom", name: "Zoom", site: false }, { id: "teams", name: "Microsoft Teams", site: false }, { id: "meet", name: "Google Meet", site: true },
    { id: "slack", name: "Slack", site: false }, { id: "facetime", name: "FaceTime", site: false }, { id: "webex", name: "Webex", site: false },
    { id: "discord", name: "Discord", site: false }, { id: "whatsapp", name: "WhatsApp", site: false },
  ];
  const zoom = { service: "zoom", serviceName: "Zoom", appName: "zoom.us", site: false, title: "Design review", startedAtMs: Date.now() - 23 * 60_000 };
  let meeting = mode === "recording" ? { ...zoom, state: "recording", turns: 41, waiting: 1 }
    : mode === "writing" ? { ...zoom, state: "writing", endedBy: "stopped" } : null;
  let unsaved = mode === "unsaved" ? 1 : 0;

  const status = () => {
    const settings = state.settings;
    return {
      supported: mode !== "unsupported", enabled: settings.meetings_enabled !== false, keep_audio: settings.meetings_keep_audio === true,
      services: state.meetingServices.map(service => ({ ...service, policy: settings.meeting_apps?.[service.id] ?? "ask" })),
      meeting, unsaved,
    };
  };
  const changed = () => mock.emit("meetings-changed", status());
  state.meetingsChanged = changed;
  // The meeting note with its audio kept (MeetingRecord's `audio`).
  const keepsAudio = mode.startsWith("audio");
  const review = () => state.notes?.state.notes.find(note => note.id === "n-review");
  if (keepsAudio && review()?.meeting) review().meeting.audio = { kept: true, file: "5B0F6D0E-2E4C-4D8E-9C1B-7A3F1D2E4B6A.enc" };

  mock.register({
    meetings_status: () => status(),
    meeting_stop: () => {
      if (meeting?.state !== "recording") return null;
      meeting = { ...meeting, state: "writing", endedBy: "stopped" }; changed();
      setTimeout(() => { meeting = { ...meeting, state: "done", noteId: "n-review" }; changed(); }, 1500);
      setTimeout(() => { meeting = null; changed(); }, 6000);
      return null;
    },
    meeting_retry: () => { unsaved = 0; changed(); return null; },
    // MeetingAudioExport.save: true when a file was written, false when the save panel was cancelled; the notes' own
    // error for a note that isn't there, and kind "meetings", code "missing" for one with no recording to save.
    meeting_audio_export: async ({ id } = {}) => {
      const note = state.notes?.state.notes.find(item => item.id === id);
      if (!note) throw { message: "That note no longer exists.", kind: "notes", code: "not_found" };
      if (!note.meeting?.audio?.file || mode === "audiogone") throw { message: "This meeting's recording is no longer available.", kind: "meetings", code: "missing" };
      await new Promise(resolve => setTimeout(resolve, 600));
      return mode !== "audiocancel";
    },
    meeting_open_note: () => { if (meeting?.noteId) { state.openScreen = `notes/${meeting.noteId}`; mock.emit("open-screen-requested", null); meeting = null; changed(); } return null; },
  });
})();
