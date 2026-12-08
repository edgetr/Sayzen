use super::*;
fn call() -> Sighting {
    Sighting {
        service: "zoom".into(),
        app: "zoom.exe".into(),
        pid: 99,
        page: None,
    }
}
#[test]
fn detector_uses_four_seconds_and_fifteen_seconds() {
    let mut d = Detector::default();
    assert_eq!(d.observe(Some(call()), 0), None);
    assert_eq!(d.observe(Some(call()), 3999), None);
    assert!(matches!(
        d.observe(Some(call()), 4000),
        Some(Detection::Began(_))
    ));
    assert_eq!(d.observe(None, 5000), None);
    assert_eq!(d.observe(None, 19999), None);
    assert!(matches!(d.observe(None, 20000), Some(Detection::Ended(_))));
}
#[test]
fn brief_loss_and_same_call_do_not_reoffer() {
    let mut d = Detector::default();
    d.observe(Some(call()), 0);
    d.observe(Some(call()), 5000);
    d.observe(None, 6000);
    assert_eq!(d.observe(Some(call()), 21000), None);
    assert_eq!(d.observe(Some(call()), 50000), None);
}
#[test]
fn browser_matching_requires_call_path() {
    assert_eq!(site("https://meet.google.com/", "").map(|s| s.id), None);
    assert_eq!(
        site("https://meet.google.com/abc-defg-hij", "").map(|s| s.id),
        Some("meet")
    );
    assert!(site("https://meet.google.com.evil.test/abc", "").is_none());
    assert!(site("https://app.slack.com/client/a", "").is_none());
    assert!(site("https://discord.com/channels/a", "").is_some());
    assert!(site("https://zoom.us/", "Meet - title").is_none());
    assert_eq!(site("", "Meet - title").map(|s| s.id), Some("meet"));
    assert_eq!(
        site("", "Title | Microsoft Teams").map(|s| s.id),
        Some("teams")
    );
}
fn turn(who: &str, start: f64, end: f64, text: &str) -> Turn {
    Turn {
        speaker: who.into(),
        start,
        end,
        text: text.into(),
    }
}
#[test]
fn merge_removes_echo_noise_and_joins_close_turns() {
    let out = merge(vec![
        turn("them", 0., 2., "We ship on Friday."),
        turn("you", 0.2, 2.2, "We ship on Friday"),
        turn("them", 3., 4., "Please review."),
        turn("you", 6., 7., "I will tell Sarah."),
        turn("them", 8., 9., "[BLANK_AUDIO]"),
    ]);
    assert_eq!(out.len(), 2);
    assert_eq!(out[0].text, "We ship on Friday. Please review.");
    assert_eq!(out[1].speaker, "you");
}
#[test]
fn no_key_note_explains_windows_fallback() {
    let body = fallback(false, false);
    assert!(
        body.contains("API key")
            && body.contains("Windows")
            && body.contains("transcript")
            && body.contains("microphone")
    );
    assert!(fallback(true, true).contains("couldn't"));
}
#[test]
fn segmentation_cuts_pauses_and_caps_monologue() {
    let mut s = segmenter();
    let mut input = vec![0.; 8000];
    input.extend((0..32000).map(|i| if i % 160 < 80 { 0.2 } else { -0.2 }));
    input.extend(vec![0.; 16000]);
    let pieces = s
        .append(&input)
        .into_iter()
        .filter(|e| matches!(e, Event::Utterance(_)))
        .count();
    assert_eq!(pieces, 1);
}
#[tokio::test]
async fn surface_rules_and_no_offer() {
    let (_, e, _) = crate::engine::tests::engine();
    for surface in [Surface::Main, Surface::Overlay, Surface::Toast] {
        assert_eq!(
            invoke(&e, "meeting_respond", &json!({"choice":"record"}), surface)
                .await
                .unwrap()
                .unwrap_err()
                .code,
            "forbidden"
        );
    }
    assert_eq!(
        invoke(
            &e,
            "meeting_respond",
            &json!({"choice":"record"}),
            Surface::Command
        )
        .await
        .unwrap()
        .unwrap_err()
        .code,
        "no_offer"
    );
}

#[tokio::test]
async fn always_never_not_now_and_policies() {
    let (_, e, dir) = crate::engine::tests::engine();
    for (choice, phase) in [
        ("not_now", ""),
        ("never", ""),
        ("always", "recording"),
        ("record", "recording"),
    ] {
        *e.meetings.state.lock().unwrap() = State {
            phase: "offer",
            call: Some(call()),
            ..Default::default()
        };
        invoke(
            &e,
            "meeting_respond",
            &json!({"choice":choice}),
            Surface::Command,
        )
        .await
        .unwrap()
        .unwrap();
        assert_eq!(e.meetings.state.lock().unwrap().phase, phase);
    }
    assert_eq!(e.settings()["meeting_apps"]["zoom"], "always");
    assert!(e
        .invoke(
            "update_settings_intent",
            json!({"intent":{"type":"set_meeting_policy","service":"unknown","policy":"always"}}),
            Surface::Main
        )
        .await
        .is_err());
    let _ = std::fs::remove_dir_all(dir);
}
struct FileInput(Vec<f32>);
impl Listening for FileInput {
    fn take(&mut self) -> Vec<f32> {
        std::mem::take(&mut self.0)
    }
    fn lost(&self) -> bool {
        false
    }
}
#[tokio::test]
async fn empty_meeting_creates_no_note() {
    let (_, e, dir) = crate::engine::tests::engine();
    *e.meetings.state.lock().unwrap() = State {
        phase: "writing",
        call: Some(call()),
        ..Default::default()
    };
    finish(&e, Session::new(Box::new(FileInput(vec![])), None, false)).await;
    assert_eq!(e.meetings.snapshot()["message"], "nothing_heard");
    assert!(e.meetings.snapshot()["noteId"].is_null());
    let _ = std::fs::remove_dir_all(dir);
}
#[tokio::test]
async fn fallback_note_keeps_searchable_transcript_and_sealed_audio() {
    let (_, e, dir) = crate::engine::tests::engine();
    *e.meetings.state.lock().unwrap() = State {
        phase: "writing",
        call: Some(call()),
        started: 1000,
        ended: 2000,
        reason: "stopped".into(),
        ..Default::default()
    };
    e.settings
        .lock()
        .unwrap()
        .apply_intent(
            &json!({"type":"set_boolean_preference","key":"meetings_keep_audio","enabled":true}),
            &[],
        )
        .unwrap();
    let mut session = Session::new(Box::new(FileInput(vec![])), None, true);
    session.audio.append(&vec![0.2; 16000], &[]).unwrap();
    session.turns = vec![turn("you", 0., 1., "Please send the report Friday.")];
    finish(&e, session).await;
    let id = e.meetings.snapshot()["noteId"].as_str().unwrap().to_owned();
    let note = e.notes.note(&id).unwrap();
    assert_eq!(note.kind, "meeting");
    assert_eq!(note.meeting["summary"]["problem"], "no_engine");
    assert!(note.body.contains("Windows"));
    assert_eq!(e.notes.search("Friday", 10).unwrap().len(), 1);
    let file = note.meeting["audio"]["file"].as_str().unwrap();
    let audio = dir.join("Meetings").join(file);
    let key = e.credentials.history_key(false).unwrap().unwrap();
    let wav = super::super::credentials::open_bytes(
        &std::fs::read(&audio).unwrap(),
        &key,
        b"sayzen-meeting-audio-v1",
    )
    .unwrap();
    assert!(wav.starts_with(b"RIFF"));
    e.notes.delete(&id).unwrap();
    assert!(!audio.exists());
    let _ = std::fs::remove_dir_all(dir);
}
#[cfg(all(windows, feature = "speech"))]
#[tokio::test]
#[ignore = "Explicit silent WAV acceptance: SAYZEN_MEETING_FIXTURE and SAYZEN_MEETING_MODEL"]
async fn silent_real_pipeline() {
    assert_eq!(std::env::var("SAYZEN_SILENT").as_deref(), Ok("1"));
    let fixture = std::env::var("SAYZEN_MEETING_FIXTURE").unwrap();
    let model = std::env::var("SAYZEN_MEETING_MODEL").unwrap();
    let failing = std::env::var("SAYZEN_MEETING_FAIL").as_deref() == Ok("1");
    let transcriber = crate::win::speech::Transcriber::load(std::path::Path::new(&model), true);
    assert_eq!(transcriber.is_err(), failing);
    let (_, e, dir) = crate::engine::tests::engine();
    let started = notes::now();
    *e.meetings.state.lock().unwrap() = State {
        phase: "writing",
        call: Some(call()),
        started,
        ended: started + 15000,
        reason: "stopped".into(),
        ..Default::default()
    };
    let mut inputs = vec![];
    for name in ["you", "them"] {
        let data = std::fs::read(format!("{fixture}/{name}.wav")).unwrap();
        let mut samples = super::super::library::history::decode_wav(&data).unwrap();
        samples.extend(vec![0.; 16000]);
        inputs.push(samples);
    }
    let mut session = Session::new(
        Box::new(FileInput(inputs.remove(0))),
        Some(Box::new(FileInput(inputs.remove(0)))),
        false,
    );
    session.pump(false, true);
    assert!(
        session.queue.len() >= 2,
        "both WAV tracks must yield speech"
    );
    let hear = |u: &Utterance| match &transcriber {
        Ok(t) => t
            .transcribe(&u.samples, Some("en"), None)
            .map(|t| t.text)
            .map_err(|err| error("model", &err.to_string())),
        Err(err) => Err(error("model", &err.to_string())),
    };
    while let Some((speaker, u)) = session.queue.pop_front() {
        let result = hear(&u);
        println!("{speaker}: {result:?}");
        session.accept(speaker, u, result, false);
    }
    for (speaker, u) in std::mem::take(&mut session.retries) {
        let result = hear(&u);
        session.accept(speaker, u, result, true);
    }
    finish(&e, session).await;
    let id = e.meetings.snapshot()["noteId"].as_str().unwrap().to_owned();
    let note = e.notes.note(&id).unwrap();
    if failing {
        assert_eq!(note.meeting["summary"]["problem"], "transcription_failed");
        assert!(note.body.contains("couldn't transcribe"));
        assert_eq!(e.meetings.snapshot()["message"], "transcription_failed");
        assert_eq!(note.meeting["audio"]["kept"], false);
    } else {
        assert_eq!(note.meeting["summary"]["problem"], "no_engine");
        assert!(note.meeting["transcript"].as_array().unwrap().len() >= 2);
    }
    std::fs::write(
        format!("{fixture}/result.json"),
        serde_json::to_vec_pretty(&note.payload()).unwrap(),
    )
    .unwrap();
    println!("NOTE {}\n{}\n{}", note.title, note.body, note.meeting);
    let _ = std::fs::remove_dir_all(dir);
}

#[cfg(windows)]
#[test]
#[ignore = "Explicit silent native capture acceptance; targets this non-rendering test process only"]
fn silent_native_loopback() {
    assert_eq!(std::env::var("SAYZEN_SILENT").as_deref(), Ok("1"));
    assert!(crate::win::meetings::supported());
    let clients = crate::win::meetings::clients();
    println!("active matching capture sessions: {}", clients.len());
    let mut input = crate::win::meetings::Loopback::open(std::process::id())
        .expect("process loopback activation");
    std::thread::sleep(Duration::from_millis(350));
    assert!(!input.lost());
    assert!(input.take().iter().all(|v| v.abs() < 0.000001));
    println!("Process loopback activated, started and stopped on a process rendering nothing.");
}

#[test]
fn echo_keeps_negations_numbers_later_replies_and_short_agreements() {
    for (a, b) in [
        ("We should ship on Friday", "We should not ship on Friday"),
        ("We need 30 seats", "We need 40 seats"),
        ("Okay", "Okay"),
        ("Can everyone hear me", "Can everyone hear me now Sarah"),
    ] {
        assert_eq!(
            merge(vec![turn("them", 0., 3., a), turn("you", 0.2, 3.2, b)]).len(),
            2
        );
    }
    assert_eq!(
        merge(vec![
            turn("them", 0., 2., "Ship it on Friday"),
            turn("you", 2.5, 4., "Ship it on Friday")
        ])
        .len(),
        2
    );
    assert_eq!(
        numbers("one hundred and five thousand seats, four oh one code, 3:30"),
        vec![3., 30., 401., 105000.]
    );
    assert_eq!(numbers("1,234,567"), vec![1234567.]);
    assert_eq!(negations("cannot don't won\u{2019}t without nothing"), 5);
}
#[test]
fn sound_distinguishes_echo_from_identical_words_in_another_voice() {
    fn voice(seed: f64) -> Vec<f32> {
        (0..48000)
            .map(|i| {
                let t = i as f64 / 16000.;
                let syllables = ((2. * std::f64::consts::PI * (3.1 + seed) * t + seed).sin()
                    * (2. * std::f64::consts::PI * (0.7 + seed / 3.) * t + 2. * seed).sin())
                .max(0.);
                (syllables * (2. * std::f64::consts::PI * 180. * t).sin()) as f32
            })
            .collect()
    }
    let call = voice(0.);
    let echo: Vec<_> = vec![0.; 2400]
        .into_iter()
        .chain(call.iter().take(45600).map(|v| v * 0.25))
        .collect();
    let a = envelope(&call);
    let b = envelope(&echo);
    let c = envelope(&voice(1.3));
    assert!(correlation(&b, 0., &a, 0.).unwrap() > 0.8);
    assert!(correlation(&c, 0., &a, 0.).unwrap() < 0.6);
    let turns = vec![
        turn("them", 0., 3., "Can everyone hear me"),
        turn("you", 0.1, 3., "Can everyone hear me"),
    ];
    assert_eq!(
        merge_with_envelopes(turns.clone(), &[a.clone(), b]).len(),
        1
    );
    assert_eq!(merge_with_envelopes(turns, &[a, c]).len(), 2);
}
#[test]
fn dictation_cuts_only_its_stretch_from_a_long_piece() {
    let u = Utterance {
        samples: (0..400000).map(|i| i as f32).collect(),
        start: 100.,
        end: 125.,
    };
    let parts = mask(&u, &[(110., 112.)], None);
    assert_eq!(parts.len(), 2);
    assert_eq!((parts[0].start, parts[0].end), (100., 109.5));
    assert_eq!((parts[1].start, parts[1].end), (112.3, 125.));
    assert_eq!(parts[0].samples.len(), 152000);
    assert_eq!(parts[1].samples.len(), 203200);
    assert_eq!(parts[1].samples[0], 196800.);
    assert_eq!(mask(&u, &[], Some(120.))[0].end, 119.5);
    assert!(mask(&u, &[(100.2, 124.8)], None).is_empty());
    assert_eq!(mask(&u, &[(140., 142.)], None)[0].samples.len(), 400000);
}
#[test]
fn failed_pieces_retry_once_and_silence_is_success() {
    let mut s = Session::new(Box::new(FileInput(vec![])), None, false);
    let u = Utterance {
        samples: vec![0.1; 16000],
        start: 0.,
        end: 1.,
    };
    s.accept("you".into(), u.clone(), Ok("".into()), false);
    assert!(s.retries.is_empty());
    assert_eq!(s.failures, 0);
    for _ in 0..25 {
        s.accept(
            "you".into(),
            u.clone(),
            Err(error("test", "model failed")),
            false,
        );
    }
    assert_eq!(s.retries.len(), 20);
    assert_eq!(s.failures, 5);
    for (speaker, u) in std::mem::take(&mut s.retries) {
        s.accept(speaker, u, Ok("Recovered words".into()), true);
    }
    assert_eq!(s.turns.len(), 20);
    assert_eq!(s.failures, 5);
    s.accept("you".into(), u, Err(error("test", "retry failed")), true);
    assert_eq!(s.failures, 6);
    assert!(s.retries.is_empty());
}
#[tokio::test]
async fn all_failures_save_a_failure_note_and_keep_audio_only_when_requested() {
    for keep in [false, true] {
        let (_, e, dir) = crate::engine::tests::engine();
        *e.meetings.state.lock().unwrap() = State {
            phase: "writing",
            call: Some(call()),
            started: 1000,
            ended: 2000,
            ..Default::default()
        };
        e.settings.lock().unwrap().apply_intent(&json!({"type":"set_boolean_preference","key":"meetings_keep_audio","enabled":keep}), &[]).unwrap();
        let mut s = Session::new(Box::new(FileInput(vec![])), None, keep);
        s.audio.append(&vec![0.1; 16000], &[]).unwrap();
        s.failures = 2;
        s.last_failure = Some("Model unavailable".into());
        finish(&e, s).await;
        assert_eq!(e.meetings.snapshot()["message"], "transcription_failed");
        let id = e.meetings.snapshot()["noteId"].as_str().unwrap().to_owned();
        let n = e.notes.note(&id).unwrap();
        assert!(n.body.contains("couldn't transcribe") && n.body.contains("Model unavailable"));
        assert_eq!(n.meeting["failed_pieces"], 2);
        assert_eq!(n.meeting["audio"]["kept"], keep);
        assert_eq!(dir.join("Meetings").exists(), keep);
        let _ = std::fs::remove_dir_all(dir);
    }
}
#[tokio::test]
async fn kept_sound_survives_an_empty_transcript() {
    let (_, e, dir) = crate::engine::tests::engine();
    *e.meetings.state.lock().unwrap() = State {
        phase: "writing",
        call: Some(call()),
        ..Default::default()
    };
    e.settings
        .lock()
        .unwrap()
        .apply_intent(
            &json!({"type":"set_boolean_preference","key":"meetings_keep_audio","enabled":true}),
            &[],
        )
        .unwrap();
    let mut s = Session::new(Box::new(FileInput(vec![])), None, true);
    s.audio.append(&vec![0.1; 16000], &[]).unwrap();
    finish(&e, s).await;
    let n = e
        .notes
        .note(e.meetings.snapshot()["noteId"].as_str().unwrap())
        .unwrap();
    assert_eq!(n.meeting["audio"]["kept"], true);
    assert_eq!(n.meeting["summary"]["problem"], "empty");
    let _ = std::fs::remove_dir_all(dir);
}
#[tokio::test]
async fn transcript_is_saved_before_summary_and_persons_edits_survive_completion() {
    let (_, e, dir) = crate::engine::tests::engine();
    let record = json!({"transcript":[turn("you",0.,1.,"Original words")]});
    let n = e
        .notes
        .create_meeting("Call", "Writing", record.clone())
        .unwrap();
    assert_eq!(e.notes.note(&n.id).unwrap().meeting, record);
    e.notes
        .change(
            &n.id,
            |n| {
                n.body = "My own words".into();
                Ok(())
            },
            true,
        )
        .unwrap();
    let n = e
        .notes
        .complete_meeting(&n.id, "Writing", "Summary", record)
        .unwrap();
    assert_eq!(n.body, "My own words\n\nSummary");
    let _ = std::fs::remove_dir_all(dir);
}
#[tokio::test]
async fn failed_save_stays_in_memory_and_retry_obeys_surfaces() {
    let (_, e, dir) = crate::engine::tests::engine();
    *e.meetings.state.lock().unwrap() = State {
        phase: "writing",
        call: Some(call()),
        ..Default::default()
    };
    // A file where the store needs a directory forces a real atomic-write failure.
    e.notes.search("", 10).unwrap();
    let file = dir.join("notes.sealed");
    std::fs::create_dir_all(&file).unwrap();
    let mut s = Session::new(Box::new(FileInput(vec![])), None, false);
    s.turns = vec![turn("you", 0., 1., "Remember this transcript")];
    finish(&e, s).await;
    assert_eq!(status(&e)["unsaved"], 1);
    assert_eq!(e.meetings.snapshot()["unsaved"], 1);
    for surface in [Surface::Overlay, Surface::Toast] {
        assert!(invoke(&e, "meeting_retry", &json!({}), surface)
            .await
            .unwrap()
            .is_err());
    }
    std::fs::remove_dir(&file).unwrap();
    invoke(&e, "meeting_retry", &json!({}), Surface::Main)
        .await
        .unwrap()
        .unwrap();
    assert_eq!(status(&e)["unsaved"], 0);
    let n = e
        .notes
        .note(e.meetings.snapshot()["noteId"].as_str().unwrap())
        .unwrap();
    assert!(n.meeting.to_string().contains("Remember this transcript"));
    let _ = std::fs::remove_dir_all(dir);
}

#[test]
fn transcript_pages_have_timestamps_without_duplicate_turns() {
    let record = json!({"service":"zoom", "transcript":[
        turn("you",65.,66., &"é".repeat(30_000)),
        turn("them",70.,71., &"a".repeat(30_000)),
        turn("you",80.,81., "last")
    ]});
    let (details, text, next) = notes::meeting_page(&record, 0);
    assert!(details.get("transcript").is_none());
    assert!(text.starts_with("[1:05] You: "));
    assert!(!text.contains("Them:"));
    assert_eq!(next, Some(1));
    let (_, text, next) = notes::meeting_page(&record, 1);
    assert!(text.starts_with("[1:10] Them: "));
    assert!(text.ends_with("[1:20] You: last"));
    assert_eq!(next, None);
    assert_eq!(notes::meeting_page(&record, usize::MAX).1, "");
}

#[tokio::test]
async fn open_note_only_dismisses_finished_card_and_snapshot_is_phase_scoped() {
    let (_, e, dir) = crate::engine::tests::engine();
    for phase in ["offer", "recording", "writing", "done"] {
        *e.meetings.state.lock().unwrap() = State {
            phase,
            call: Some(call()),
            note: Some("note".into()),
            turns: 3,
            waiting: 7,
            ..Default::default()
        };
        let snapshot = e.meetings.snapshot();
        assert_eq!(snapshot["appName"], "Zoom");
        assert_eq!(
            snapshot.get("waiting").is_some(),
            matches!(phase, "recording" | "writing")
        );
        if phase == "recording" {
            assert_eq!(snapshot["waiting"], 7);
        }
        invoke(&e, "meeting_open_note", &json!({}), Surface::Main)
            .await
            .unwrap()
            .unwrap();
        assert_eq!(
            e.meetings.state.lock().unwrap().phase,
            if phase == "done" { "" } else { phase }
        );
    }
    assert_eq!(app_name("chrome.exe"), "Google Chrome");
    let _ = std::fs::remove_dir_all(dir);
}

#[tokio::test]
async fn missing_offer_call_is_rejected_without_poisoning_state() {
    let (_, e, dir) = crate::engine::tests::engine();
    e.meetings.state.lock().unwrap().phase = "offer";
    assert!(invoke(
        &e,
        "meeting_respond",
        &json!({"choice":"record"}),
        Surface::Command
    )
    .await
    .unwrap()
    .is_err());
    assert_eq!(e.meetings.state.lock().unwrap().phase, "offer");
    let _ = std::fs::remove_dir_all(dir);
}

#[tokio::test]
async fn keep_audio_revoked_before_finish_deletes_temporary_audio() {
    let (_, e, dir) = crate::engine::tests::engine();
    *e.meetings.state.lock().unwrap() = State {
        phase: "writing",
        call: Some(call()),
        ..Default::default()
    };
    let mut session = Session::new_optional(None, None, true);
    session.audio.append(&vec![0.2; 16000], &[]).unwrap();
    session.turns.push(turn("them", 0., 1., "Words survive"));
    finish(&e, session).await;
    let note = e
        .notes
        .note(e.meetings.snapshot()["noteId"].as_str().unwrap())
        .unwrap();
    assert_eq!(note.meeting["audio"]["kept"], false);
    assert!(!dir.join("Meetings").exists());
    let _ = std::fs::remove_dir_all(dir);
}

#[tokio::test]
async fn capture_drains_while_consumer_waits_and_counts_queue_losses() {
    let (_, e, dir) = crate::engine::tests::engine();
    *e.meetings.state.lock().unwrap() = State {
        phase: "recording",
        call: Some(call()),
        ..Default::default()
    };
    let speech: Vec<f32> = (0..32000)
        .map(|i| if i % 160 < 80 { 0.2 } else { -0.2 })
        .chain(vec![0.; 16000])
        .collect();
    // Missing microphone at start: the real capture task must still drain loopback.
    let session = Arc::new(Mutex::new(Session::new_optional(
        None,
        Some(Box::new(FileInput(speech))),
        false,
    )));
    session.lock().unwrap().pid = call().pid;
    session.lock().unwrap().clock = std::time::Instant::now() - Duration::from_secs(3);
    let (tx, mut rx) = tokio::sync::mpsc::channel(1);
    let task = tokio::spawn(capture_inputs(e.clone(), session.clone(), call(), tx));
    tokio::time::sleep(Duration::from_millis(180)).await;
    assert_eq!(e.meetings.snapshot()["waiting"], 1);
    assert!(session.lock().unwrap().heard_them);
    assert!(session.lock().unwrap().position >= 1600);
    // Withhold the consumer and force two further pieces into its full channel.
    {
        let mut s = session.lock().unwrap();
        for _ in 0..2 {
            s.queue.push_back((
                "them".into(),
                Utterance {
                    samples: vec![0.; 8000],
                    start: 0.,
                    end: 0.5,
                },
            ));
        }
    }
    tokio::time::sleep(Duration::from_millis(120)).await;
    e.meetings.state.lock().unwrap().stop = true;
    task.await.unwrap();
    assert!(rx.try_recv().is_ok());
    assert_eq!(session.lock().unwrap().failures, 2);
    let _ = std::fs::remove_dir_all(dir);
}

#[test]
fn loopback_silence_and_missing_mic_share_the_session_clock() {
    let mut s = Session::new_optional(None, None, true);
    s.clock = std::time::Instant::now() - Duration::from_secs(4);
    s.pump(false, false);
    assert!(s.position >= 64000);
    s.them = Some(Box::new(FileInput(vec![0.2; 16000])));
    s.clock = std::time::Instant::now() - Duration::from_secs(5);
    s.pump(false, true);
    let (a, b) = s.audio.read().unwrap();
    assert_eq!(a.len(), b.len());
    assert!(b[..64000].iter().all(|v| *v == 0.));
    assert!(s.queue.iter().all(|(_, u)| u.start >= 3.));
}

#[test]
fn native_input_losses_are_counted() {
    struct LostInput;
    impl Listening for LostInput {
        fn take(&mut self) -> Vec<f32> {
            vec![]
        }
        fn lost(&self) -> bool {
            true
        }
        fn dropped(&mut self) -> usize {
            480001
        }
    }
    let mut s = Session::new_optional(Some(Box::new(LostInput)), None, false);
    s.pump(false, true);
    assert_eq!(s.failures, 2);
    assert_eq!(
        s.last_failure.as_deref(),
        Some("Audio input buffer overflow")
    );
}

#[test]
fn notes_read_tool_pages_without_nested_transcript_and_schema_has_offset() {
    let (_, e, dir) = crate::engine::tests::engine();
    let n = e
        .notes
        .create_meeting(
            "Call",
            "Notes",
            json!({"service":"zoom","transcript":[turn("you",3.,4.,"hello")]}),
        )
        .unwrap();
    let read: Value =
        serde_json::from_str(&notes::tool(&e, "notes_read", &json!({"id":n.id})).unwrap()).unwrap();
    assert_eq!(read["transcript"], "[0:03] You: hello");
    assert!(read["meeting"].get("transcript").is_none());
    assert_eq!(read["transcript_offset"], 0);
    assert!(read.get("transcript_next_offset").is_none());
    let _ = std::fs::remove_dir_all(dir);
}

#[test]
fn alternating_device_packet_sizes_do_not_advance_the_clock_twice() {
    let mut s = Session::new(
        Box::new(FileInput(vec![0.; 800])),
        Some(Box::new(FileInput(vec![0.2; 1600]))),
        false,
    );
    s.pump(false, false);
    assert_eq!(s.position, 800);
    assert_eq!(s.loopback_pending.len(), 800);
    s.you = Some(Box::new(FileInput(vec![0.; 800])));
    s.pump(false, false);
    assert_eq!(s.position, 1600);
    assert!(s.loopback_pending.is_empty());
}
