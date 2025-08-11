import React, { useEffect, useMemo, useRef, useState } from "react";
import { motion, AnimatePresence } from "framer-motion";

// ------------------------------------------------------------
// 🎹 Piano Practice Game – lightweight prototype
// - Mic pitch detection (autocorrelation)
// - Simple built-in song (C major scale)
// - Falling notes lane with hit window
// - Scoring / combo / feedback
// - Metronome & tempo control
// ------------------------------------------------------------

// Utilities ---------------------------------------------------
const NOTE_NAMES = ["C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B"];

function freqToMidi(freq) {
  if (!freq || !isFinite(freq)) return null;
  const midi = 69 + 12 * Math.log2(freq / 440);
  return Math.round(midi);
}

function midiToName(midi) {
  if (midi == null) return "-";
  const name = NOTE_NAMES[midi % 12];
  const octave = Math.floor(midi / 12) - 1;
  return `${name}${octave}`;
}

function clamp(v, lo, hi) { return Math.max(lo, Math.min(hi, v)); }

// Very small autocorrelation-based pitch detector ----------------
function detectPitch(timeDomainData, sampleRate) {
  // Autocorrelation (ACF) with simple peak picking
  const buf = timeDomainData;
  const size = buf.length;
  let rms = 0;
  for (let i = 0; i < size; i++) rms += buf[i] * buf[i];
  rms = Math.sqrt(rms / size);
  if (rms < 0.01) return null; // too quiet

  let maxShift = Math.floor(sampleRate / 50);   // 50 Hz low bound
  let minShift = Math.floor(sampleRate / 1000); // 1000 Hz high bound

  let bestShift = -1;
  let bestCorr = 0;

  for (let shift = minShift; shift < maxShift; shift++) {
    let corr = 0;
    for (let i = 0; i < size - shift; i++) {
      corr += buf[i] * buf[i + shift];
    }
    corr = corr / (size - shift);
    if (corr > bestCorr) { bestCorr = corr; bestShift = shift; }
  }

  if (bestShift <= 0) return null;
  const freq = sampleRate / bestShift;
  if (!isFinite(freq) || freq < 50 || freq > 1200) return null;
  return freq;
}

// Built-in song: C major scale up & down (one octave)
function buildSong() {
  // MIDI for C4..C5 and back
  const up = [60,61,62,63,64,65,66,67,68,69,70,71,72];
  const down = [71,70,69,68,67,66,65,64,63,62,61,60];
  const notes = [...up, ...down];
  // each note: quarter note (1 beat)
  return notes.map((m) => ({ midi: m, beats: 1 }));
}

// Simple metronome click -------------------------------------------------
function makeClick(ctx) {
  const o = ctx.createOscillator();
  const g = ctx.createGain();
  o.type = "square";
  o.frequency.value = 1000;
  g.gain.value = 0.0001;
  o.connect(g).connect(ctx.destination);
  o.start();
  return (ms = 40) => {
    const now = ctx.currentTime;
    g.gain.cancelScheduledValues(now);
    g.gain.setValueAtTime(0.0001, now);
    g.gain.exponentialRampToValueAtTime(0.3, now + 0.001);
    g.gain.exponentialRampToValueAtTime(0.0001, now + ms / 1000);
  };
}

export default function PianoPracticeGame() {
  // Audio / mic refs
  const audioCtxRef = useRef(null as AudioContext | null);
  const analyserRef = useRef(null as AnalyserNode | null);
  const dataRef = useRef<Float32Array | null>(null);
  const mediaStreamRef = useRef<MediaStream | null>(null);

  // Game state
  const [listening, setListening] = useState(false);
  const [tempo, setTempo] = useState(80); // BPM
  const [metronome, setMetronome] = useState(true);
  const [score, setScore] = useState(0);
  const [combo, setCombo] = useState(0);
  const [maxCombo, setMaxCombo] = useState(0);
  const [judgement, setJudgement] = useState<string | null>(null);
  const [currentMidi, setCurrentMidi] = useState<number | null>(null);

  const song = useMemo(() => buildSong(), []);
  const [startAt, setStartAt] = useState<number | null>(null);

  // timing helpers
  const secPerBeat = 60 / tempo;
  const totalBeats = useMemo(() => song.reduce((acc, n) => acc + n.beats, 0), [song]);

  // derived: schedule for each note
  const schedule = useMemo(() => {
    let t = 0;
    return song.map((n, idx) => {
      const startBeat = t;
      t += n.beats;
      return { idx, startBeat, endBeat: t, midi: n.midi };
    });
  }, [song]);

  // Audio init ---------------------------------------------------------
  async function initAudio() {
    if (audioCtxRef.current) return;
    const ctx = new (window.AudioContext || (window as any).webkitAudioContext)();
    const stream = await navigator.mediaDevices.getUserMedia({ audio: { echoCancellation: false, noiseSuppression: false }, video: false });
    const source = ctx.createMediaStreamSource(stream);
    const analyser = ctx.createAnalyser();
    analyser.fftSize = 2048;
    analyser.smoothingTimeConstant = 0.2;
    source.connect(analyser);

    audioCtxRef.current = ctx;
    analyserRef.current = analyser;
    dataRef.current = new Float32Array(analyser.fftSize);
    mediaStreamRef.current = stream;
  }

  // Mic loop -----------------------------------------------------------
  useEffect(() => {
    let raf = 0;
    function loop() {
      raf = requestAnimationFrame(loop);
      if (!listening) return;
      const analyser = analyserRef.current;
      const data = dataRef.current;
      const ctx = audioCtxRef.current;
      if (!analyser || !data || !ctx) return;

      analyser.getFloatTimeDomainData(data);
      const freq = detectPitch(data, ctx.sampleRate);
      const midi = freqToMidi(freq || 0);
      setCurrentMidi(midi);

      // evaluate timing window
      if (startAt != null) {
        const elapsedSec = (performance.now() - startAt) / 1000;
        const elapsedBeats = elapsedSec / secPerBeat;
        const currentNote = schedule.find(n => elapsedBeats >= n.startBeat && elapsedBeats < n.endBeat);
        if (currentNote) {
          const centerBeat = (currentNote.startBeat + currentNote.endBeat) / 2;
          const diffBeats = Math.abs(elapsedBeats - centerBeat);
          const inWindow = diffBeats <= 0.25; // quarter-beat window
          const almostWindow = diffBeats <= 0.4;

          if (midi != null && Math.abs(midi - currentNote.midi) <= 0) { // exact note for prototype
            if (inWindow) registerHit("Perfect");
            else if (almostWindow) registerHit("Good");
          }
        }
      }
    }

    raf = requestAnimationFrame(loop);
    return () => cancelAnimationFrame(raf);
  }, [listening, startAt, secPerBeat, schedule]);

  // hit / miss handling -----------------------------------------------
  const lastHitIdxRef = useRef<number>(-1);
  function registerHit(kind: "Perfect" | "Good") {
    const nowBeats = ((performance.now() - (startAt ?? performance.now())) / 1000) / secPerBeat;
    const idx = schedule.findIndex(n => nowBeats >= n.startBeat && nowBeats < n.endBeat);
    if (idx <= lastHitIdxRef.current) return; // avoid multiple counts per note
    lastHitIdxRef.current = idx;

    setJudgement(kind);
    setTimeout(() => setJudgement(null), 250);

    const add = kind === "Perfect" ? 100 : 70;
    setScore(s => s + add + combo * 2);
    setCombo(c => {
      const next = c + 1;
      setMaxCombo(m => Math.max(m, next));
      return next;
    });
  }

  // schedule miss adjudication when leaving a note window
  useEffect(() => {
    if (!listening || startAt == null) return;
    const id = setInterval(() => {
      const nowBeats = ((performance.now() - startAt) / 1000) / secPerBeat;
      const idx = Math.floor(nowBeats);
      if (idx > lastHitIdxRef.current + 1) {
        // a note passed without hit
        lastHitIdxRef.current = idx - 1;
        setJudgement("Miss");
        setTimeout(() => setJudgement(null), 200);
        setCombo(0);
      }
    }, 80);
    return () => clearInterval(id);
  }, [listening, startAt, secPerBeat]);

  // Metronome ----------------------------------------------------------
  const clickRef = useRef<null | ((ms?: number) => void)>(null);
  useEffect(() => {
    if (!audioCtxRef.current) return;
    clickRef.current = makeClick(audioCtxRef.current);
  }, [audioCtxRef.current]);

  useEffect(() => {
    if (!metronome || !listening || !startAt || !audioCtxRef.current || !clickRef.current) return;
    let raf = 0;
    function loop() {
      const elapsedSec = (performance.now() - startAt) / 1000;
      const nextBeatAt = Math.ceil(elapsedSec / secPerBeat) * secPerBeat;
      const delta = nextBeatAt - elapsedSec;
      clearTimeout((loop as any)._t);
      (loop as any)._t = setTimeout(() => {
        clickRef.current && clickRef.current(30);
        raf = requestAnimationFrame(loop);
      }, Math.max(0, delta * 1000 - 5));
    }
    raf = requestAnimationFrame(loop);
    return () => { cancelAnimationFrame(raf); clearTimeout((loop as any)._t); };
  }, [metronome, listening, startAt, secPerBeat]);

  // Controls -----------------------------------------------------------
  async function handleStart() {
    await initAudio();
    audioCtxRef.current!.resume();
    setScore(0); setCombo(0); setMaxCombo(0); setJudgement(null);
    lastHitIdxRef.current = -1;
    setStartAt(performance.now());
    setListening(true);
  }

  function handleStop() {
    setListening(false);
    setStartAt(null);
    setJudgement(null);
  }

  // Cleanup on unmount -------------------------------------------------
  useEffect(() => {
    return () => {
      if (mediaStreamRef.current) mediaStreamRef.current.getTracks().forEach(t => t.stop());
      if (audioCtxRef.current) audioCtxRef.current.close();
    };
  }, []);

  // UI helpers ---------------------------------------------------------
  const progress = startAt ? clamp(((performance.now() - startAt) / 1000) / (secPerBeat * totalBeats), 0, 1) : 0;

  return (
    <div className="w-full min-h-screen bg-gradient-to-b from-slate-900 to-slate-800 text-slate-100 p-6 flex flex-col items-center">
      <div className="w-full max-w-4xl">
        <header className="flex items-center justify-between mb-4">
          <h1 className="text-2xl md:text-3xl font-bold">🎮 Piano Practice Game</h1>
          <div className="text-sm opacity-80">Mic-powered prototype</div>
        </header>

        {/* Top stats */}
        <div className="grid grid-cols-3 gap-3 mb-4">
          <Card label="Score" value={score} />
          <Card label="Combo" value={combo} />
          <Card label="Max Combo" value={maxCombo} />
        </div>

        {/* Controls */}
        <div className="flex flex-wrap items-center gap-3 mb-6">
          {!listening ? (
            <button onClick={handleStart} className="px-4 py-2 rounded-2xl bg-emerald-500 hover:bg-emerald-400 text-slate-900 font-semibold shadow">
              Start
            </button>
          ) : (
            <button onClick={handleStop} className="px-4 py-2 rounded-2xl bg-pink-500 hover:bg-pink-400 text-slate-900 font-semibold shadow">
              Stop
            </button>
          )}

          <div className="flex items-center gap-2 bg-slate-700/60 rounded-2xl px-3 py-2">
            <span className="text-sm">Tempo</span>
            <input
              type="range"
              min={50}
              max={140}
              step={1}
              value={tempo}
              onChange={(e) => setTempo(parseInt(e.target.value))}
            />
            <span className="w-10 text-right tabular-nums">{tempo} BPM</span>
          </div>

          <label className="flex items-center gap-2 cursor-pointer bg-slate-700/60 rounded-2xl px-3 py-2">
            <input type="checkbox" checked={metronome} onChange={(e) => setMetronome(e.target.checked)} />
            <span className="text-sm">Metronome</span>
          </label>

          <div className="ml-auto text-sm opacity-80">
            Current pitch: <span className="font-mono">{midiToName(currentMidi ?? undefined as any)}</span>
          </div>
        </div>

        {/* Lane */}
        <div className="relative h-72 rounded-3xl bg-slate-700/40 overflow-hidden shadow-inner">
          {/* Beat grid */}
          <div className="absolute inset-0">
            {Array.from({ length: totalBeats + 1 }).map((_, i) => (
              <div key={i} className="absolute left-0 right-0 border-t border-white/10" style={{ top: `${(i / totalBeats) * 100}%` }} />
            ))}
          </div>

          {/* Falling notes */}
          <div className="absolute inset-0">
            {schedule.map((n) => (
              <FallingNote key={n.idx}
                index={n.idx}
                startBeat={n.startBeat}
                endBeat={n.endBeat}
                totalBeats={totalBeats}
                active={listening}
                label={midiToName(n.midi)}
              />
            ))}
          </div>

          {/* Judgement flash */}
          <AnimatePresence>
            {judgement && (
              <motion.div
                initial={{ opacity: 0, scale: 0.8 }}
                animate={{ opacity: 1, scale: 1 }}
                exit={{ opacity: 0 }}
                className={`absolute inset-x-0 top-6 mx-auto w-fit px-5 py-2 rounded-2xl text-slate-900 font-bold shadow ${
                  judgement === "Perfect" ? "bg-emerald-400" : judgement === "Good" ? "bg-amber-300" : "bg-rose-400"
                }`}
              >
                {judgement}
              </motion.div>
            )}
          </AnimatePresence>

          {/* Progress bar */}
          <div className="absolute bottom-0 left-0 right-0 h-1 bg-slate-900/20">
            <div className="h-full bg-emerald-400" style={{ width: `${progress * 100}%` }} />
          </div>
        </div>

        {/* Keyboard helper */}
        <KeyboardOverlay targetMidi={schedule[Math.min(schedule.length - 1, Math.floor(progress * schedule.length))]?.midi} currentMidi={currentMidi} />

        <footer className="mt-6 text-xs opacity-70">
          Tip: 実機ピアノ/キーボードの音をマイクで拾って判定しています。静かな環境でどうぞ。
        </footer>
      </div>
    </div>
  );
}

function Card({ label, value }: { label: string; value: number }) {
  return (
    <div className="rounded-2xl bg-slate-700/50 p-4 shadow">
      <div className="text-sm opacity-80">{label}</div>
      <div className="text-2xl font-bold tabular-nums">{value}</div>
    </div>
  );
}

function FallingNote({ index, startBeat, endBeat, totalBeats, active, label }: {
  index: number,
  startBeat: number,
  endBeat: number,
  totalBeats: number,
  active: boolean,
  label: string,
}) {
  // The note lane scrolls upward; we animate vertical position from (start%) -> (end%)
  // We tie CSS animation duration to the song total length for a simple preview even when not started.
  const top = (startBeat / totalBeats) * 100;
  const height = ((endBeat - startBeat) / totalBeats) * 100;
  return (
    <motion.div
      initial={{ y: "100%", opacity: 0.6 }}
      animate={{ y: "0%", opacity: 1 }}
      transition={{ duration: 0.6, delay: index * 0.02 }}
      className="absolute left-4 right-4"
      style={{ top: `${top}%`, height: `${height}%` }}
    >
      <div className="h-full rounded-xl bg-emerald-400/80 backdrop-blur text-slate-900 font-semibold flex items-center justify-center shadow">
        {label}
      </div>
    </motion.div>
  );
}

function KeyboardOverlay({ targetMidi, currentMidi }: { targetMidi?: number; currentMidi: number | null }) {
  // Show 2 octaves centered around C4
  const keys = useMemo(() => {
    const start = 60; // C4
    return Array.from({ length: 24 }).map((_, i) => start + i);
  }, []);

  return (
    <div className="mt-6 bg-slate-700/40 rounded-2xl p-3 shadow">
      <div className="text-sm mb-2 opacity-80">Keyboard helper</div>
      <div className="flex gap-1 overflow-x-auto">
        {keys.map((m) => {
          const name = midiToName(m);
          const isSharp = name.includes("#");
          const isTarget = targetMidi === m;
          const isCurrent = currentMidi === m;
          return (
            <div key={m} className={`relative w-10 h-24 rounded-md flex items-end justify-center ${
              isSharp ? "bg-slate-900" : "bg-slate-100 text-slate-900"
            } ${isTarget ? "ring-4 ring-emerald-400" : ""} ${isCurrent ? "outline outline-2 outline-pink-400" : ""}`}>
              <span className={`text-[10px] mb-1 ${isSharp ? "text-slate-200" : "text-slate-900"}`}>{name}</span>
            </div>
          );
        })}
      </div>
    </div>
  );
}
