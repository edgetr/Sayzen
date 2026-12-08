// Development only: simulated engine commands for the "home" area. Shapes must match the Swift engine
// (AppBackend.swift: get_analytics). get_history is library.js's and get_binding_display settings.js's.
(() => {
  window.__mock.register({
    // UsageStatistics: 15,800 dictated words spoken in 6,405 s (148 wpm); typing them at 40 wpm takes 23,700 s.
    get_analytics: () => ({ words_count: { totals_usage: 18240, dictation: 15800, commands: 2440 }, duration: { speech_total_ms: 7_390_000, non_empty_total_ms: 7_390_000, dictation_ms: 6_405_000 },
      productivity: { words_per_minute: 148, time_saved_ms: 17_295_000, typing_wpm: 40, dictations_counted: 330 }, engagement: { current_day_streak: 6, active_days_total: 21, best_day_streak: 9 },
      quality: { command_usage_rate: 0.18 }, sessions: { total: 412, command: 74, dictation: 338 } }),
  });
})();
