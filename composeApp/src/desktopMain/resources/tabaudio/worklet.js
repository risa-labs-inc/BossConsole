// Turns the tab's sound into signed 16-bit mono PCM, a tenth of a second at a time.
class TabAudio extends AudioWorkletProcessor {
  constructor() {
    super();
    this.pcm = new Int16Array(sampleRate / 10);
    this.filled = 0;
  }

  process(inputs) {
    // No channels means nothing is playing. That time still counts, or everything after it is early.
    const channels = inputs[0];
    for (let i = 0; i < 128; i++) {
      let sample = 0;
      for (const channel of channels) sample += channel[i];
      if (channels.length) sample /= channels.length;
      this.pcm[this.filled++] = Math.max(-1, Math.min(1, sample)) * 32767;
      if (this.filled === this.pcm.length) {
        this.port.postMessage(this.pcm.buffer, [this.pcm.buffer]);
        this.pcm = new Int16Array(sampleRate / 10);
        this.filled = 0;
      }
    }
    return true;
  }
}
registerProcessor('tab-audio', TabAudio);
