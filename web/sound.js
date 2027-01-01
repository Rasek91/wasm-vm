// The guest's sound card (virtio-snd: engine/dev/virtio/sound.zig). SoundHost is vCPU 0's worker's
// part: it keeps what the guest plays and records (mic.js) going, at the pace of this computer's clock,
// whether the page plays it or not. Sound is the page's: an AudioContext with sound-worklet.js, which reads the ring
// in the machine's memory, once the guest plays something, and the volume and mute in the header.
//
// Browsers let a page make a sound only after a click or a key in it. Until then the guest plays to
// nobody, on time, and the page says what to do (only if a guest does play); the sound starts where
// the guest is by then.
//
// window.vmSound (Sound) is for the tests: stats(), and `node`, what the guest's sound comes out of
// (before the volume).
import { H, HEADER_BYTES, RATE, RING_FRAMES, RUNNING } from './sound-worklet.js';
import { M } from './mic-worklet.js';

const KEY = 'wasm-vm-sound'; // localStorage: { volume (0 to 100), muted }
const BLOCKED_MS = 500; // a context that doesn't start in this time waits for a click
const IDLE_MS = 10_000; // nothing plays for so long: the audio device is let go

export class SoundHost {
  // `post` tells the page when the guest opens, starts, stops or closes one of the card's streams.
  constructor(vm, memory, post) {
    this.vm = vm;
    this.post = post;
    this.address = vm.soundRing();
    this.header = new Int32Array(memory.buffer, this.address, HEADER_BYTES / 4);
    this.memory = memory;
    this.mic = null; // the header of the ring the guest records from (mic-worklet.js)
    this.state = this.recording = 0;
    this.wait = -1; // ms until the next poll is due, -1: nothing plays or records
  }

  // The machine is set up (or as its snapshot had it): returns where that ring is, 0 if there's none.
  begin() {
    const address = this.vm.soundMic();
    this.mic = address ? new Int32Array(this.memory.buffer, address, HEADER_BYTES / 4) : null;
    return address;
  }

  // After every slice.
  poll() {
    this.wait = this.vm.soundPoll(performance.now());
    const state = Atomics.load(this.header, H.state);
    const recording = this.mic ? Atomics.load(this.mic, M.state) : 0;
    if (state === this.state && recording === this.recording) return;
    this.state = state;
    this.recording = recording;
    this.post({ type: 'sound', state, recording });
  }

  // The guest waits for the card to be done with a buffer.
  get playing() {
    return this.wait >= 0;
  }

  // How long vCPU 0's worker may sleep, which wants to for `ms`.
  sleep(ms) {
    return !this.playing ? ms : Math.min(ms, this.wait);
  }
}

export function savedVolume(text) {
  try {
    const { volume, muted } = JSON.parse(text);
    if (Number.isInteger(volume) && volume >= 0 && volume <= 100) return { volume, muted: muted === true };
  } catch {}
  return { volume: 100, muted: false };
}

// The slider's position as a gain: loudness is heard on a scale more like this one.
export const gainOf = ({ volume, muted }) => (muted ? 0 : (volume / 100) ** 2);

export class Sound {
  // elements: { button, menu, slider, mute }; toast: ui.js's; log(level, text): the event log.
  constructor({ button, menu, slider, mute }, { toast, log }) {
    Object.assign(this, { button, menu, slider, mute, toast, log });
    let text = null;
    try {
      text = localStorage.getItem(KEY);
    } catch {}
    this.set = savedVolume(text);
    this.machine = null; // { buffer, address }
    this.state = 0;
    this.context = this.gain = this.node = null;
    this.loading = null; // the worklet's module
    this.said = false;
    this.dismiss = null;
    slider.oninput = () => this.change({ volume: Number(slider.value), muted: false });
    mute.onclick = () => this.change({ muted: !this.set.muted });
    button.onclick = () => this.open(menu.hidden);
    menu.addEventListener('keydown', (e) => {
      if (e.key !== 'Escape') return;
      this.open(false);
      button.focus();
    });
    // (Which of these counts as the visitor's differs by browser and device.)
    for (const type of ['pointerdown', 'pointerup', 'click', 'keydown']) document.addEventListener(type, () => this.resume(), true);
    this.show();
  }

  open(open) {
    const { button, menu } = this;
    menu.hidden = !open;
    button.setAttribute('aria-expanded', String(open));
    if (!open) return;
    const bar = menu.offsetParent;
    const left = button.getBoundingClientRect().right - bar.getBoundingClientRect().left - menu.offsetWidth;
    menu.style.left = `${Math.max(6, Math.min(left, bar.clientWidth - menu.offsetWidth - 6))}px`;
  }

  change(set) {
    this.set = { ...this.set, ...set };
    try {
      localStorage.setItem(KEY, JSON.stringify(this.set));
    } catch {}
    this.show();
    // (Not at once: a jump is a click in the speaker.)
    this.gain?.gain.setTargetAtTime(gainOf(this.set), this.context.currentTime, 0.015);
  }

  show() {
    const { volume, muted } = this.set;
    const silent = muted || volume === 0;
    this.slider.value = String(volume);
    this.mute.textContent = muted ? 'Unmute' : 'Mute';
    this.mute.dataset.icon = muted ? 'sound' : 'sound-off';
    this.button.dataset.icon = silent ? 'sound-off' : 'sound';
    this.button.title = `The guest's sound: ${muted ? 'muted' : `volume ${volume} %`}`;
  }

  // The machine has a sound card: its ring is at `address` of its memory.
  attach({ buffer }, address) {
    this.detach();
    this.machine = { buffer, address };
  }

  // The machine stopped, and its memory is to go.
  detach() {
    this.node?.port.postMessage('end');
    this.node?.disconnect();
    this.node = this.machine = null;
    this.changed(0);
  }

  // The guest's stream is closed (0), set up (1) or plays (2).
  changed(state) {
    this.state = state;
    if (state > 0) this.button.hidden = false;
    clearTimeout(this.idle);
    if (state === RUNNING) {
      this.play().catch((e) => {
        if (this.said) return;
        this.said = true;
        this.log('warn', `the guest's sound can't be played: ${e.message}`);
      });
    } else if (this.context) {
      this.idle = setTimeout(() => this.context.suspend(), IDLE_MS);
    }
  }

  async play() {
    if (!this.context) {
      this.context = new AudioContext({ sampleRate: RATE, latencyHint: 'interactive' });
      this.gain = new GainNode(this.context, { gain: gainOf(this.set) });
      this.gain.connect(this.context.destination);
      this.loading = this.context.audioWorklet.addModule(new URL('./sound-worklet.js', import.meta.url));
    }
    this.resume();
    clearTimeout(this.waiting);
    this.waiting = setTimeout(() => this.blocked(), BLOCKED_MS);
    await this.loading;
    if (this.node || !this.machine) return;
    this.node = new AudioWorkletNode(this.context, 'guest-sound', { numberOfInputs: 0, outputChannelCount: [2], processorOptions: this.machine });
    this.node.connect(this.gain);
  }

  // (The promise settles only once the browser lets it: nobody waits for it.)
  resume() {
    if (this.state !== RUNNING || !this.context || this.context.state === 'running') return;
    this.context.resume().then(() => this.dismiss?.(), () => {});
  }

  blocked() {
    if (this.state !== RUNNING || this.context.state === 'running' || this.said) return;
    this.said = true;
    this.dismiss = this.toast('info', 'The guest plays sound', 'Click the page or press a key to hear it: the browser allows sound only then.', [], 20_000);
  }

  stats() {
    if (!this.machine) return null;
    const { buffer, address } = this.machine;
    const h = new Int32Array(buffer, address, HEADER_BYTES / 4);
    const samples = new Int16Array(buffer, address + HEADER_BYTES, 2 * RING_FRAMES);
    const get = (name) => Atomics.load(h, H[name]);
    const ms = (frames) => Math.round((frames | 0) * 10_000 / RATE) / 10;
    // The loudest sample of the last 50 ms.
    let peak = 0;
    for (let i = 1; i <= RATE / 20; i++) {
      const s = 2 * ((get('pos') - i) & (RING_FRAMES - 1));
      peak = Math.max(peak, Math.abs(samples[s]), Math.abs(samples[s + 1]));
    }
    return { state: this.state, context: this.context?.state ?? null, playing: get('playing') === 1, peak,
      // Played by the guest's clock; how far the page is behind it, what the page has in hand, and
      // the browser's own delay.
      frames: get('pos') >>> 0, lagMs: ms(get('pos') - get('read')), aheadMs: ms(get('limit') - get('read')),
      outputMs: this.context ? Math.round(1000 * (this.context.outputLatency || this.context.baseLatency || 0)) : null,
      starts: get('starts'), underruns: get('underruns'), skips: get('skips'), dry: get('dry'), refused: get('refused') };
  }
}
