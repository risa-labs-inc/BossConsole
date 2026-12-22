// Runs in the host's own hidden page, never in the recorded one. It asks for one display capture,
// which the host answers with the single browser it was told to record. It never asks for a
// microphone. The audio waits here, in memory only, until the host has read it.
(() => {
  const RATE = 16000;
  const QUIET = 8; // of 32767: below any voice, above the rounding of true silence

  let state = 'idle'; // idle, starting, on, ended, failed
  let reason = '';
  let stream = null;
  let context = null;
  let startedAt = 0;
  let second = 0;
  let pcm = new Int16Array(RATE);
  let filled = 0;
  let blocks = [];
  let limit = 0;

  const base64 = (samples) => {
    if (!samples.some((s) => s > QUIET || s < -QUIET)) return '';
    const bytes = new Uint8Array(samples.buffer);
    let text = '';
    for (let i = 0; i < bytes.length; i += 8192) text += String.fromCharCode(...bytes.subarray(i, i + 8192));
    return btoa(text);
  };

  const closeSecond = () => {
    blocks.push({ i: second++, d: base64(pcm) });
    if (blocks.length > limit) blocks.shift();
    pcm = new Int16Array(RATE);
    filled = 0;
  };

  const add = (samples) => {
    if (state !== 'on') return;
    if (!startedAt) startedAt = Date.now() - (samples.length * 1000) / RATE;
    pcm.set(samples, filled); // tenths of a second, so a second is always filled exactly
    filled += samples.length;
    if (filled === RATE) closeSecond();
  };

  const stop = (next, why) => {
    if (state === 'ended' || state === 'failed') return;
    state = next;
    reason = why || '';
    if (filled) closeSecond();
    if (stream) stream.getTracks().forEach((t) => t.stop());
    if (context) context.close().catch(() => {});
    stream = context = null;
  };

  const open = async () => {
    const captured = await navigator.mediaDevices.getDisplayMedia({
      video: true, // required by the browser; no frame of it is ever read
      audio: { echoCancellation: false, noiseSuppression: false, autoGainControl: false },
      systemAudio: 'exclude',
    });
    if (state !== 'starting') {
      captured.getTracks().forEach((t) => t.stop());
      return;
    }
    stream = captured;
    const audio = captured.getAudioTracks()[0];
    if (!audio) {
      stop('failed', 'no_audio_track');
      return;
    }
    audio.addEventListener('ended', () => stop('ended'));
    // Not played anywhere: 'none' needs no sound device and cannot be heard.
    const opened = new AudioContext({ sampleRate: RATE, sinkId: { type: 'none' } });
    context = opened;
    await opened.audioWorklet.addModule('/worklet.js');
    if (state !== 'starting') return;
    const node = new AudioWorkletNode(opened, 'tab-audio', { numberOfOutputs: 1 });
    node.port.onmessage = (e) => add(new Int16Array(e.data));
    opened.createMediaStreamSource(new MediaStream([audio])).connect(node).connect(opened.destination);
    await opened.resume();
    if (state === 'starting') state = 'on';
  };

  window.bossTabAudio = {
    start(keepSeconds) {
      if (state !== 'idle') return;
      state = 'starting';
      limit = keepSeconds;
      open().catch((e) => stop('failed', e.name));
    },
    state: () => (reason ? `${state}:${reason}` : state),
    take(after, finish, most) {
      if (finish) stop('ended');
      blocks = blocks.filter((b) => b.i > after);
      return JSON.stringify({ state, t0: Math.round(startedAt), tracks: state === 'on' ? 1 : 0, blocks: blocks.slice(0, most) });
    },
  };
})();
