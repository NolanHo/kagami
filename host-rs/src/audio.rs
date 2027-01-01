// Copyright 2026 NolanHo
// SPDX-License-Identifier: Apache-2.0

//! Isolated per-session PipeWire virtual null-sink and 48 kHz Opus audio capture.

use anyhow::{anyhow, Context, Result};
use bytes::Bytes;
use gstreamer as gst;
use gstreamer::prelude::*;
use gstreamer_app as gst_app;
use std::process::Command;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use std::time::Instant;
use tokio::sync::broadcast;
use tracing::{debug, info, warn};

use crate::protocol::AudioPacket;

/// Creates an isolated PipeWire/PulseAudio virtual null-sink so the launched game's
/// audio is captured cleanly and silently (without playing on the host's speakers)
/// and encoded into 48 kHz stereo 20 ms Opus packets.
pub struct AudioSession {
    pub sink_name: String,
    module_id: Option<String>,
    pipeline: gst::Pipeline,
    running: Arc<AtomicBool>,
}

impl AudioSession {
    pub fn start(session_tag: &str, audio_tx: broadcast::Sender<AudioPacket>) -> Result<Self> {
        gst::init().context("initialize GStreamer for audio")?;

        let sink_name = format!("kagami_sink_{session_tag}");
        let out = Command::new("pactl")
            .args([
                "load-module",
                "module-null-sink",
                &format!("sink_name={sink_name}"),
                "channels=2",
                "channel_map=front-left,front-right",
                "sink_properties=device.description=KagamiStreamAudio",
            ])
            .output()
            .context("run pactl load-module module-null-sink")?;

        if !out.status.success() {
            let err = String::from_utf8_lossy(&out.stderr);
            return Err(anyhow!("pactl load-module failed: {err}"));
        }
        let module_id = String::from_utf8_lossy(&out.stdout).trim().to_string();
        info!(sink = %sink_name, module_id = %module_id, "Created isolated PipeWire virtual audio sink");

        let monitor_dev = format!("{sink_name}.monitor");
        Self::start_from_monitor(sink_name, Some(module_id), &monitor_dev, audio_tx)
    }

    /// Captures audio from the host's default PipeWire/PulseAudio output monitor
    /// (used for live physical desktop streaming without creating a separate null-sink).
    pub fn start_system_monitor(audio_tx: broadcast::Sender<AudioPacket>) -> Result<Self> {
        gst::init().context("initialize GStreamer for system audio")?;

        let out = Command::new("pactl")
            .args(["get-default-sink"])
            .output()
            .context("run pactl get-default-sink")?;
        if !out.status.success() {
            return Err(anyhow!("pactl get-default-sink failed"));
        }
        let default_sink = String::from_utf8_lossy(&out.stdout).trim().to_string();
        if default_sink.is_empty() {
            return Err(anyhow!("no default PipeWire audio sink found"));
        }
        let monitor_dev = format!("{default_sink}.monitor");
        info!(monitor = %monitor_dev, "Attaching Opus audio capture to system desktop monitor");
        Self::start_from_monitor(default_sink, None, &monitor_dev, audio_tx)
    }

    fn start_from_monitor(
        sink_name: String,
        module_id: Option<String>,
        monitor_dev: &str,
        audio_tx: broadcast::Sender<AudioPacket>,
    ) -> Result<Self> {
        let pipeline_str = format!(
            "pulsesrc device={monitor_dev} buffer-time=20000 latency-time=10000 \
             ! audioconvert ! audioresample \
             ! audio/x-raw,rate=48000,channels=2,format=S16LE \
             ! opusenc bitrate=128000 frame-size=20 audio-type=generic inband-fec=true \
             ! appsink name=audio_sink sync=false drop=true max-buffers=8"
        );
        debug!(pipeline = %pipeline_str, "Constructing GStreamer Opus audio pipeline");

        let element = gst::parse::launch(&pipeline_str)
            .with_context(|| format!("parse audio pipeline: {pipeline_str}"))?;
        let pipeline = element
            .downcast::<gst::Pipeline>()
            .map_err(|_| anyhow!("audio element is not a Pipeline"))?;

        let sink = pipeline
            .by_name("audio_sink")
            .ok_or_else(|| anyhow!("missing audio_sink"))?
            .downcast::<gst_app::AppSink>()
            .map_err(|_| anyhow!("audio_sink is not an AppSink"))?;

        let epoch = Instant::now();
        sink.set_callbacks(
            gst_app::AppSinkCallbacks::builder()
                .new_sample(move |s| {
                    let sample = s.pull_sample().map_err(|_| gst::FlowError::Eos)?;
                    let buffer = sample.buffer().ok_or(gst::FlowError::Error)?;
                    let map = buffer.map_readable().map_err(|_| gst::FlowError::Error)?;
                    if !map.is_empty() {
                        let pkt = AudioPacket {
                            pts_us: epoch.elapsed().as_micros() as u64,
                            opus: Bytes::copy_from_slice(map.as_slice()),
                        };
                        let _ = audio_tx.send(pkt);
                    }
                    Ok(gst::FlowSuccess::Ok)
                })
                .build(),
        );

        let running = Arc::new(AtomicBool::new(true));
        if let Some(bus) = pipeline.bus() {
            let run_flag = running.clone();
            std::thread::Builder::new()
                .name("kagami-audio-bus".into())
                .spawn(move || {
                    while run_flag.load(Ordering::Relaxed) {
                        if let Some(msg) = bus.timed_pop(gst::ClockTime::from_mseconds(250)) {
                            if let gst::MessageView::Error(err) = msg.view() {
                                warn!(error = %err.error(), "GStreamer audio pipeline error");
                            }
                        }
                    }
                })?;
        }

        pipeline
            .set_state(gst::State::Playing)
            .context("start GStreamer Opus audio pipeline")?;

        Ok(Self {
            sink_name,
            module_id,
            pipeline,
            running,
        })
    }
}

impl Drop for AudioSession {
    fn drop(&mut self) {
        self.running.store(false, Ordering::Relaxed);
        let _ = self.pipeline.set_state(gst::State::Null);
        if let Some(mid) = self.module_id.take() {
            let _ = Command::new("pactl").args(["unload-module", &mid]).output();
            debug!(sink = %self.sink_name, module_id = %mid, "Unloaded virtual PipeWire audio sink");
        }
    }
}
