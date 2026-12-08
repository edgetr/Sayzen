//! Speech-to-text's models on this PC, for the engine (`Platform::prepare_whisper`, `whisper_state`, `transcribe`):
//! the Windows stand-in for the Mac's `WhisperService`. A model is downloaded on first use (`speech::download`), then
//! loaded once and kept. One worker thread owns the loaded model and runs every transcription in turn, so the model
//! never crosses threads and the live words and the final pass never run at once.

use super::speech;
use crate::engine::{Cancellation, recording::jobs};
use crate::engine::error::CommandError;
use crate::engine::library::Transcript;
use crate::engine::providers::{WhisperStage, WhisperState};
use std::path::PathBuf;
use std::sync::{mpsc, Arc, Mutex};

type Changed = Arc<dyn Fn() + Send + Sync>;

enum Job {
    Load { model: String, path: PathBuf, generation: u64, changed: Changed },
    Unload { model: String, done: mpsc::Sender<()> },
    Transcribe { samples: Vec<f32>, language: String, cancel: Cancellation, reply: mpsc::Sender<Result<speech::Transcript, String>> },
}

#[derive(Default)]
struct Status {
    cpu_only: bool,
    loaded: Option<String>,
    preparing: Option<String>,
    stage: WhisperStage,
    progress: Option<f64>,
    message: String,
    /// Each preparation's number; a cancelled or replaced one finishes nothing.
    generation: u64,
    cancel: Option<Arc<tokio::sync::Notify>>,
}

pub struct Whisper {
    directory: Option<PathBuf>,
    status: Arc<Mutex<Status>>,
    jobs: Mutex<mpsc::SyncSender<Job>>,
}

impl Whisper {
    pub fn cpu_only(&self) -> bool { self.status.lock().unwrap().cpu_only }
    pub fn new() -> Self {
        let status = Arc::new(Mutex::new(Status { message: "Local Whisper is not loaded".into(), ..Status::default() }));
        let (jobs, queue) = jobs::queue::<Job>();
        let worker = status.clone();
        let _ = std::thread::Builder::new().name("sayzen-whisper".into()).spawn(move || work(queue, worker));
        Self { directory: speech::models_directory(), status, jobs: Mutex::new(jobs) }
    }

    fn send(&self, job: Job) -> bool { self.jobs.lock().unwrap().try_send(job).is_ok() }

    pub fn state(&self) -> WhisperState {
        let status = self.status.lock().unwrap();
        let (mut downloaded, mut incomplete) = (vec![], vec![]);
        if let Some(directory) = &self.directory {
            for model in speech::MODELS {
                if model.is_downloaded(directory) { downloaded.push(model.name.to_owned()); }
                else if model.path(directory).exists() || directory.join(format!("{}.part", model.file)).exists() { incomplete.push(model.name.to_owned()); }
            }
        }
        WhisperState {
            loaded: status.loaded.clone(), loaded_ready: status.loaded.is_some(), preparing: status.preparing.clone(), stage: status.stage,
            progress: status.progress, downloaded, incomplete, status: status.message.clone(), ..WhisperState::none()
        }
    }

    /// Downloads `name` if needed, then loads it, in the background. `changed` hears every step.
    pub fn prepare(&self, name: &str, changed: Changed) -> Result<(), CommandError> {
        let model = speech::model(name).ok_or_else(|| CommandError::invalid("Invalid Whisper model name"))?;
        let directory = self.directory.clone().ok_or_else(|| CommandError::invalid("Sayzen's models folder is unavailable."))?;
        let runtime = tokio::runtime::Handle::try_current().map_err(|_| CommandError::invalid("Whisper can't be prepared now."))?;
        let cancel = Arc::new(tokio::sync::Notify::new());
        let generation = {
            let mut status = self.status.lock().unwrap();
            // Already loaded: say so. The recorder set itself to "preparing" before asking and waits to hear of a
            // change; told nothing, it refused every recording until Sayzen was restarted.
            if status.loaded.as_deref() == Some(name) && status.preparing.is_none() { drop(status); changed(); return Ok(()); }
            if let Some(previous) = status.cancel.take() { previous.notify_one(); }
            status.generation += 1;
            status.preparing = Some(name.to_owned());
            status.cancel = Some(cancel.clone());
            status.message = "Preparing local Whisper…".into();
            if model.is_downloaded(&directory) { status.stage = WhisperStage::Loading; status.progress = None; }
            else { status.stage = WhisperStage::Downloading; status.progress = Some(0.0); status.message = format!("Downloading Whisper {name}…"); }
            status.generation
        };
        changed();
        let path = model.path(&directory);
        if model.is_downloaded(&directory) {
            if !self.send(Job::Load { model: name.to_owned(), path, generation, changed: changed.clone() }) {
                queue_failed(&self.status, generation);
                changed();
                return Err(CommandError::coded("Whisper is busy. Try again.", "model_busy"));
            }
            return Ok(());
        }
        let (status, jobs, name) = (self.status.clone(), self.jobs.lock().unwrap().clone(), name.to_owned());
        runtime.spawn(async move {
            let mut reported = 0.0;
            let progress = |fraction: f64| {
                // A percent at a time: the pages reload their settings on each report.
                if fraction - reported < 0.01 && fraction < 1.0 { return; }
                reported = fraction;
                let current = { let mut s = status.lock().unwrap(); if s.generation == generation { s.progress = Some(fraction); true } else { false } };
                if current { changed(); }
            };
            let result = tokio::select! {
                result = speech::download(model, &directory, progress) => Some(result),
                _ = cancel.notified() => None,
            };
            match result {
                Some(Ok(path)) => {
                    let current = { let mut s = status.lock().unwrap(); if s.generation == generation { s.stage = WhisperStage::Loading; s.progress = None; true } else { false } };
                    if current {
                        if jobs.try_send(Job::Load { model: name, path, generation, changed: changed.clone() }).is_err() { queue_failed(&status, generation); }
                        changed();
                    }
                }
                Some(Err(error)) => {
                    let current = {
                        let mut s = status.lock().unwrap();
                        let current = s.generation == generation;
                        if current { s.preparing = None; s.stage = WhisperStage::Failed; s.progress = None; s.cancel = None; s.message = error.to_string(); }
                        current
                    };
                    if current { changed(); }
                }
                // Stopped: a download's partial file never stays behind.
                None => { let _ = tokio::fs::remove_file(directory.join(format!("{}.part", model.file))).await; changed(); }
            }
        });
        Ok(())
    }

    /// Stops a download or load under way.
    pub fn cancel(&self) {
        let mut status = self.status.lock().unwrap();
        if status.preparing.is_none() { return; }
        status.generation += 1;
        if let Some(cancel) = status.cancel.take() { cancel.notify_one(); }
        status.preparing = None;
        status.progress = None;
        status.stage = if status.loaded.is_some() { WhisperStage::Ready } else { WhisperStage::Idle };
        status.message = "Whisper preparation cancelled".into();
    }

    /// Deletes a downloaded model, unloading it first.
    pub fn delete(&self, name: &str) -> Result<(), CommandError> {
        let model = speech::model(name).ok_or_else(|| CommandError::invalid("Invalid Whisper model name"))?;
        let directory = self.directory.clone().ok_or_else(|| CommandError::invalid("Sayzen's models folder is unavailable."))?;
        if self.status.lock().unwrap().preparing.as_deref() == Some(name) { return Err(CommandError::coded("Wait for the model to finish loading.", "model_busy")); }
        let (done, unloaded) = mpsc::channel();
        if !self.send(Job::Unload { model: name.to_owned(), done }) { return Err(CommandError::coded("Whisper is busy. Try again.", "model_busy")); }
        unloaded.recv().map_err(|_| CommandError::invalid("Whisper isn't ready."))?;
        for file in [model.path(&directory), directory.join(format!("{}.part", model.file))] {
            if file.exists() { (if file.is_dir() { std::fs::remove_dir_all(&file) } else { std::fs::remove_file(&file) }).map_err(|_| CommandError::invalid("The model could not be deleted."))?; }
        }
        let mut status = self.status.lock().unwrap();
        if status.loaded.as_deref() == Some(name) { status.loaded = None; status.stage = WhisperStage::Idle; status.message = "Local Whisper is not loaded".into(); }
        Ok(())
    }

    /// Speech-to-text of 16 kHz mono samples in "en" or "auto". It blocks until the worker is done.
    pub fn transcribe(&self, samples: Vec<f32>, language: &str) -> Result<Transcript, CommandError> {
        self.transcribe_cancellable(samples, language, Cancellation::default())
    }

    pub fn transcribe_cancellable(&self, samples: Vec<f32>, language: &str, cancel: Cancellation) -> Result<Transcript, CommandError> {
        if cancel.is_cancelled() { return Err(CommandError::invalid("Transcription cancelled.")); }
        let (reply, answer) = mpsc::channel();
        #[cfg(feature = "test-hooks")]
        speech::test_trace("queue-submit", 0);
        if !self.send(Job::Transcribe { samples, language: language.to_owned(), cancel, reply }) { return Err(CommandError::invalid("Whisper isn't ready.")); }
        let heard = answer.recv().map_err(|_| CommandError::invalid("Whisper isn't ready."))?.map_err(CommandError::invalid)?;
        Ok(Transcript { text: heard.text, language: Some(heard.language) })
    }
}

fn queue_failed(status: &Mutex<Status>, generation: u64) {
    let mut s = status.lock().unwrap();
    if s.generation == generation {
        s.preparing = None; s.cancel = None; s.progress = None;
        s.stage = WhisperStage::Failed; s.message = "Whisper is busy. Try preparing again.".into();
    }
}

/// The worker: the only thread that holds the loaded model.
fn work(queue: mpsc::Receiver<Job>, status: Arc<Mutex<Status>>) {
    let mut loaded: Option<(String, WorkerModel)> = None;
    for job in queue {
        match job {
            Job::Load { model, path, generation, changed } => {
                if status.lock().unwrap().generation != generation { continue; }
                // The previous model goes first, so two never sit in memory together.
                loaded = None;
                let result = WorkerModel::load(&path);
                let current = {
                    let mut s = status.lock().unwrap();
                    let current = s.generation == generation;
                    if current {
                        s.preparing = None; s.cancel = None; s.progress = None;
                        match &result {
                            Ok(transcriber) => { s.cpu_only = transcriber.backend() == "cpu"; s.loaded = Some(model.clone()); s.stage = WhisperStage::Ready; s.message = format!("Whisper {model} ({})", transcriber.backend()); }
                            Err(_) => { s.loaded = None; s.stage = WhisperStage::Failed; s.message = "Whisper could not load. Try preparing the model again.".into(); }
                        }
                    }
                    current
                };
                if current { if let Ok(transcriber) = result { loaded = Some((model, transcriber)); } }
                if current { changed(); }
            }
            Job::Unload { model, done } => {
                if loaded.as_ref().is_some_and(|(name, _)| *name == model) { loaded = None; }
                let _ = done.send(());
            }
            Job::Transcribe { samples, language, cancel, reply } => {
                #[cfg(feature = "test-hooks")]
                speech::test_trace("queue-start", 0);
                let result = jobs::current(&cancel, || match &loaded {
                    Some((_, transcriber)) => transcriber.transcribe(&samples, &language, cancel.clone()),
                    None => Err("Whisper isn't ready.".into()),
                }).unwrap_or_else(|| Err("Transcription cancelled.".into()));
                let _ = reply.send(result);
            }
        }
    }
}


/// Uses the shared backend selection/state lifetime while retaining per-job cancellation.
struct WorkerModel(speech::Transcriber);
impl WorkerModel {
    fn load(path: &std::path::Path) -> Result<Self, String> {
        let mut model = speech::Transcriber::load(path, true).map_err(|e| e.to_string())?;
        if let Err(error) = model.warm_up() {
            if !model.backend().starts_with("gpu:") { return Err(error.to_string()); }
            drop(model);
            model = speech::Transcriber::load(path, false).map_err(|e| e.to_string())?;
            model.warm_up().map_err(|e| e.to_string())?;
        }
        Ok(Self(model))
    }
    fn backend(&self) -> &str { self.0.backend() }
    fn transcribe(&self, samples: &[f32], language: &str, cancel: Cancellation) -> Result<speech::Transcript, String> {
        if cancel.is_cancelled() { return Err("Transcription cancelled.".into()); }
        let abort = cancel.clone();
        let result = self.0.transcribe_cancellable(samples, Some(language), None, move || { let cancelled = abort.is_cancelled(); #[cfg(feature = "test-hooks")] if cancelled { speech::test_trace("abort-fired", 1); } cancelled })
            .map_err(|e| e.to_string());
        if cancel.is_cancelled() { return Err("Transcription cancelled.".into()); }
        result
    }
}
