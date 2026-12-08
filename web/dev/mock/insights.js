// Development only: simulated engine commands for the "insights" area. Shapes must match AppBackend.swift
// (get_analytics_daily → dailyAnalytics(), get_device_analytics). ?empty=1 has no activity at all.
(() => {
  const empty = new URLSearchParams(location.search).get("empty") === "1";
  // The day as the page counts it: this Mac's own date, not UTC's (just after midnight they differ, and today would have no column).
  const day = offset => { const date = new Date(); date.setDate(date.getDate() - offset); return `${date.getFullYear()}-${String(date.getMonth() + 1).padStart(2, "0")}-${String(date.getDate()).padStart(2, "0")}`; };
  // A quiet, plausible month: weekdays busier, a few days off, the last six days in a row.
  const daily = [];
  if (!empty) {
    for (let offset = 40; offset >= 0; offset--) {
      const date = new Date(); date.setDate(date.getDate() - offset);
      const weekend = [0, 6].includes(date.getDay());
      if (offset > 5 && (offset % 7 === 3 || (weekend && offset % 3 === 0))) continue;
      const sessions = Math.round((weekend ? 4 : 11) + Math.abs(Math.sin(offset * 1.7)) * (weekend ? 6 : 14));
      const words = Math.round(sessions * (14 + Math.abs(Math.cos(offset * 0.9)) * 12));
      daily.push({ date: day(offset), words, sessions, speech_ms: Math.round(words / 148 * 60000) });
    }
  }
  const apps = empty ? [] : [["Slack", 142], ["Mail", 88], ["Notes", 61], ["Safari", 47], ["Xcode", 33], ["Messages", 21], ["Linear", 12]].map(([app_name, sessions]) => ({ app_name, sessions }));
  const handlers = {
    get_analytics_daily: () => daily,
    get_device_analytics: () => ({ apps }),
  };
  if (empty) handlers.get_analytics = () => ({ words_count: { totals_usage: 0, dictation: 0, commands: 0 }, duration: { speech_total_ms: 0, non_empty_total_ms: 0, dictation_ms: 0 },
    productivity: { words_per_minute: 0, time_saved_ms: 0, typing_wpm: 40, dictations_counted: 0 }, engagement: { current_day_streak: 0, active_days_total: 0, best_day_streak: 0 }, quality: { command_usage_rate: 0 }, sessions: { total: 0, command: 0, dictation: 0 } });
  window.__mock.register(handlers);
})();
