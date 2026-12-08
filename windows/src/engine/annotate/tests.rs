use super::*;
fn stroke(start: f64, end: f64) -> Stroke {
    Stroke {
        points: vec![
            Point {
                x: 0.2,
                y: 0.2,
                t: start,
            },
            Point {
                x: 0.8,
                y: 0.8,
                t: end,
            },
        ],
    }
}
#[test]
fn ink_fades_and_recording_keeps_it_longer() {
    let s = stroke(1., 2.);
    assert_eq!(s.opacity(3.), 1.);
    assert!((s.opacity(3.95) - 0.5).abs() < 0.001);
    assert_eq!(s.opacity(5.), 0.);
    assert_eq!(in_frame(&[s.clone()], 7.).len(), 1);
    assert!(in_frame(&[s.clone()], 9.).is_empty());
    assert_eq!(in_frame(&[s], 1.5)[0].points.len(), 1);
}
#[test]
fn marks_join_nearby_strokes() {
    assert_eq!(
        marks(&[stroke(5., 6.), stroke(1., 2.), stroke(3., 4.)]),
        vec![(1., 6.)]
    );
}
#[test]
fn keeper_start_change_ink_interval() {
    let mut k = Keeper::default();
    assert_eq!(k.decide(0., vec![0; 144]).unwrap().0, "start");
    assert!(k.decide(1., vec![0; 144]).is_none());
    assert_eq!(k.decide(2., vec![20; 144]).unwrap().0, "change");
    k.ink = true;
    assert_eq!(k.decide(3., vec![20; 144]).unwrap().0, "ink");
    assert_eq!(k.decide(11., vec![20; 144]).unwrap().0, "interval");
}
#[test]
fn signatures_measure_mean_difference() {
    assert_eq!(distance(&[0; 144], &[255; 144]), 1.);
    assert_eq!(distance(&[20; 144], &[20; 144]), 0.);
}
#[test]
fn ink_wins_nearby_change_and_pause() {
    let selected = select(&[(0., 1.), (3., 0.2)], &[(2., 3.)], &[(1., 3.)], 10., 8);
    assert_eq!(
        selected,
        vec![Keyframe {
            time: 3.3,
            reason: "ink"
        }]
    );
}
#[test]
fn selection_is_bounded_and_spread() {
    let m: Vec<_> = (0..30)
        .map(|i| (i as f64 * 3., i as f64 * 3. + 1.))
        .collect();
    let s = select(&[], &m, &[], 100., 8);
    assert_eq!(s.len(), 8);
    assert!(s.last().unwrap().time > 85.);
    assert!(select(&[], &m, &[], 100., 0).is_empty());
}
#[test]
fn selection_falls_back_to_end() {
    assert_eq!(
        select(&[(0., 1.)], &[], &[], 4., 8),
        vec![Keyframe {
            time: 3.5,
            reason: "end"
        }]
    );
}
fn result() -> super::Result {
    super::Result {
        id: "result".into(),
        duration: 5.,
        frames: vec![Frame {
            id: "frame".into(),
            time: 2.,
            reason: "ink".into(),
            jpeg: vec![1],
            thumbnail: vec![1],
        }],
        turns: vec![Turn {
            start: 1.,
            end: 3.,
            text: "Make this button blue.".into(),
        }],
        summary: "Make this button blue.".into(),
        engine: "words".into(),
        strokes: 1,
    }
}
#[test]
fn t3_gets_only_words() {
    let r = result();
    let t = r.task("t3", None);
    assert!(t.get("_images").is_none());
    assert_eq!(t["attach_image"], false);
    assert!(t["task"].as_str().unwrap().contains("work from the words"));
    assert_eq!(
        r.task("codex", None)["_images"].as_array().unwrap().len(),
        1
    );
}
#[test]
fn prepared_send_is_bound_to_result_revision_and_single_use() {
    let mut s = State {
        phase: "confirm",
        revision: 3,
        result: Some(result()),
        prepared: Some(("result".into(), 3, json!({"task":"exact"}))),
        ..Default::default()
    };
    assert!(s.take_prepared("other", 3).is_none());
    assert!(s.take_prepared("result", 2).is_none());
    assert_eq!(s.take_prepared("result", 3).unwrap()["task"], "exact");
    assert!(s.take_prepared("result", 3).is_none());
}
#[test]
fn edits_and_exit_clear_prepared_payload() {
    for exit in [false, true] {
        let mut s = State {
            prepared: Some(("result".into(), 3, json!({"private":"picture"}))),
            ..Default::default()
        };
        if exit {
            s.clear()
        } else {
            s.invalidate()
        }
        assert!(s.prepared.is_none());
    }
}
#[test]
fn composite_draws_into_picture() {
    let mut image = image::RgbaImage::from_pixel(100, 100, image::Rgba([255, 255, 255, 255]));
    pictures::composite(&mut image, &[stroke(0., 1.)], [139, 128, 249], 100.);
    assert_eq!(image.get_pixel(50, 50).0, [139, 128, 249, 255]);
    let jpeg = pictures::jpeg(&image, 50);
    assert_eq!(pictures::decode(&jpeg).unwrap().width(), 50);
}
#[test]
fn a_frame_keeps_its_shape_and_is_never_enlarged() {
    let wide = image::RgbaImage::from_pixel(1920, 1080, image::Rgba([255, 255, 255, 255]));
    assert_eq!(pictures::decode(&pictures::jpeg(&wide, 360)).unwrap().dimensions(), (360, 203));
    assert_eq!(pictures::decode(&pictures::jpeg(&wide, 4000)).unwrap().dimensions(), (1920, 1080));
    let tall = image::RgbaImage::from_pixel(600, 1200, image::Rgba([0, 0, 0, 255]));
    assert_eq!(pictures::decode(&pictures::jpeg(&tall, 300)).unwrap().dimensions(), (150, 300));
}
#[test]
fn sealed_filenames_reject_traversal() {
    assert!(!valid_file("../private.enc"));
    assert!(valid_file(&format!("{}.enc", uuid::Uuid::new_v4())));
}
#[tokio::test]
async fn result_actions_are_island_only() {
    let (_, e, dir) = crate::engine::tests::engine();
    for command in [
        "annotate_result",
        "annotate_prepare",
        "annotate_send",
        "annotate_save_note",
        "annotate_remove_frame",
        "annotate_pen",
        "annotate_back",
        "annotate_copy",
        "annotate_open_note",
    ] {
        for surface in [Surface::Main, Surface::Overlay, Surface::Toast] {
            assert_eq!(
                e.invoke(command, json!({}), surface)
                    .await
                    .unwrap_err()
                    .code,
                "forbidden"
            )
        }
    }
    assert_eq!(
        e.invoke("annotate_status", json!({}), Surface::Command)
            .await
            .unwrap_err()
            .code,
        "forbidden"
    );
    drop(e);
    let _ = std::fs::remove_dir_all(dir);
}
#[tokio::test]
async fn save_frames_uses_history_key_and_delete_removes_them() {
    let (_, e, dir) = crate::engine::tests::engine();
    {
        let mut s = e.annotate.state.lock().unwrap();
        s.phase = "ready";
        s.since = super::super::notes::now();
        s.result = Some(result());
    }
    e.invoke("annotate_save_note", json!({}), Surface::Command)
        .await
        .unwrap();
    let id = e.annotate.state.lock().unwrap().note.clone().unwrap();
    let note = e.notes.note(&id).unwrap();
    let file = note.extra["annotation"]["frames"].as_str().unwrap();
    let bytes = std::fs::read(dir.join("Annotations").join(file)).unwrap();
    assert!(!String::from_utf8_lossy(&bytes).contains("thumbnail"));
    assert_eq!(load_frames(&e, file).unwrap().len(), 1);
    e.notes.delete(&id).unwrap();
    assert!(!dir.join("Annotations").join(file).exists());
    e.annotate.state.lock().unwrap().clear();
    drop(e);
    let _ = std::fs::remove_dir_all(dir);
}
#[test]
fn project_match_requires_unique_name() {
    let projects = json!([{"name":"Sayzen","path":"D:/Sayzen"},{"name":"Other","path":"D:/Other"}]);
    assert_eq!(
        mentioned_project("In Sayzen change this", projects.as_array().unwrap()),
        Some("D:/Sayzen".into())
    );
    assert!(mentioned_project("Sayzen and Other", projects.as_array().unwrap()).is_none());
}
#[test]
fn pen_latch_survives_release() {
    let (_, e, dir) = crate::engine::tests::engine();
    {
        let mut s = e.annotate.state.lock().unwrap();
        s.phase = "recording";
    }
    assert!(key(
        &e,
        &super::super::shortcuts::Action::Start {
            slot: "push_to_talk".into(),
            persistent: false
        }
    ));
    assert!(e.annotate.state.lock().unwrap().pen);
    key(
        &e,
        &super::super::shortcuts::Action::Promote("push_to_talk".into()),
    );
    key(&e, &super::super::shortcuts::Action::Stop);
    assert!(e.annotate.state.lock().unwrap().pen);
    key(
        &e,
        &super::super::shortcuts::Action::Start {
            slot: "persistent".into(),
            persistent: true,
        },
    );
    assert!(!e.annotate.state.lock().unwrap().pen);
    e.annotate.state.lock().unwrap().clear();
    drop(e);
    let _ = std::fs::remove_dir_all(dir);
}

#[tokio::test]
async fn stopped_or_discarded_before_discovery_never_opens_capture() {
    for discard in [false, true] {
        let (platform, e, dir) = crate::engine::tests::engine();
        begin(&e).unwrap();
        e.invoke(
            if discard {
                "annotate_discard"
            } else {
                "annotate_stop"
            },
            json!({}),
            Surface::Command,
        )
        .await
        .unwrap();
        tokio::time::sleep(std::time::Duration::from_millis(50)).await;
        assert_eq!(
            platform
                .annotate_starts
                .load(std::sync::atomic::Ordering::SeqCst),
            0
        );
        assert_ne!(
            e.annotate.state.lock().unwrap().failure.as_deref(),
            Some("screen_failed")
        );
        assert!(e.annotate.state.lock().unwrap().phase.is_empty());
        e.annotate.state.lock().unwrap().clear();
        drop(e);
        let _ = std::fs::remove_dir_all(dir);
    }
}
#[test]
fn contact_sheet_is_png_with_all_frames() {
    let r = result();
    let mut frame = r.frames[0].clone();
    frame.jpeg = pictures::jpeg(
        &image::RgbaImage::from_pixel(40, 30, image::Rgba([255, 255, 255, 255])),
        40,
    );
    let sheet = pictures::contact_sheet(&vec![frame; 8]).unwrap().unwrap();
    let sheet = pictures::decode(&sheet).unwrap();
    assert_eq!(sheet.width(), 2224);
    assert!(sheet.height() > 1500);
}

#[tokio::test]
async fn back_is_only_valid_in_confirmation() {
    let (_, e, dir) = crate::engine::tests::engine();
    for phase in ["", "recording", "processing", "ready", "failed"] {
        e.annotate.state.lock().unwrap().phase = phase;
        assert!(e
            .invoke("annotate_back", json!({}), Surface::Command)
            .await
            .is_err());
        assert_eq!(e.annotate.state.lock().unwrap().phase, phase);
    }
    e.annotate.state.lock().unwrap().phase = "confirm";
    e.invoke("annotate_back", json!({}), Surface::Command)
        .await
        .unwrap();
    assert_eq!(e.annotate.state.lock().unwrap().phase, "ready");
    drop(e);
    let _ = std::fs::remove_dir_all(dir);
}
#[test]
fn real_hands_free_sequence_toggles_pen_and_releases_session() {
    use crate::engine::shortcuts::Matcher;
    let (platform, e, dir) = crate::engine::tests::engine();
    let mut matcher = Matcher::default();
    matcher.configure(&e.settings());
    e.annotate.state.lock().unwrap().phase = "recording";
    for (vk, down, t) in [
        (0xA3, true, 0),
        (0x20, true, 20),
        (0x20, false, 40),
        (0xA3, false, 60),
    ] {
        for action in matcher.event(vk, down, t, false).actions {
            key(&e, &action);
        }
    }
    assert!(e.annotate.state.lock().unwrap().latched);
    for (vk, down, t) in [
        (0xA3, true, 100),
        (0x20, true, 120),
        (0x20, false, 140),
        (0xA3, false, 160),
    ] {
        for action in matcher.event(vk, down, t, false).actions {
            key(&e, &action);
        }
    }
    assert!(!e.annotate.state.lock().unwrap().pen);
    key(&e, &crate::engine::shortcuts::Action::Escape);
    assert_eq!(platform.sessions.lock().unwrap().last(), Some(&false));
    matcher.set_session(false);
    matcher.set_escape(false);
    assert!(!matcher.event(0x0D, true, 200, false).swallow);
    assert!(!matcher.event(0x1B, true, 220, false).swallow);
    drop(e);
    let _ = std::fs::remove_dir_all(dir);
}

#[test]
fn completing_an_old_send_preserves_the_new_result() {
    let mut s = State {
        phase: "ready",
        result: Some(result()),
        ..Default::default()
    };
    s.sent("older");
    assert_eq!(s.result.as_ref().unwrap().id, "result");
    s.sent("result");
    assert!(s.result.is_none());
    assert!(s.phase.is_empty());
}
