// The visitor's microphone for the guest's sound card (the button in the header, main.js). It's off
// until the visitor turns it on, in every page again, and only that asks the browser for it: never
// that a guest records. Until then the guest records silence, on time, and the page says once what to
// do about it. An AudioContext with mic-worklet.js writes what it hears into the ring in the
// machine's memory.
//
// Turned off, its track is stopped, so the browser's own sign of it goes too, and the ring is
// cleared. That's what a pause, a suspend and a power off do as well, and what happens if the device
// goes. Over a reboot it stays on: the next machine is the same one.
//
// A machine that is another's (trust.js) gets it only after a question that says whose it is, once in
// a page. What is heard goes into the ring and nowhere else in the page: not into a log, nor a snapshot.
//
// window.vmMic (Mic) is for the tests: stats().
import { HEADER_BYTES, RATE, RING_FRAMES, RUNNING } from './sound-worklet.js';
import { M } from './mic-worklet.js';
import { shown } from './trust.js';

// Who a machine's `owners` (main.js machineOwners) are, for the question; '' for the site's own and the
// visitor's.
export const whose = (owners) => [...new Set(owners.filter((o) => o !== ''))]
  .map((o) => (o === 'file' ? 'a file opened in this browser' : shown(o.replace(/^oci /, 'the container image ')))).join(', ');

// What the browser's refusal `e` means to the visitor.
export function refusal(e) {
  switch (e?.name) {
    case 'NotAllowedError':
    case 'SecurityError':
      return 'The browser doesn\'t let this page use it. Allow the microphone in the site\'s settings (the icon beside the address), then turn it on again.';
    case 'NotFoundError':
    case 'OverconstrainedError':
      return 'This device has none, or the browser doesn\'t find it. Connect one, then turn it on again.';
    case 'NotReadableError':
    case 'AbortError':
      return 'It can\'t be opened: another program may be using it.';
    default:
      return `The browser says: ${e?.message ?? e}`;
  }
}

export class Mic {
  // elements: { button, dialog (console.html's #mic-ask) }; toast: ui.js's; log(level, text): the event
  // log; owners(): whose the machine is.
  constructor({ button, dialog }, { toast, log, owners }) {
    Object.assign(this, { button, dialog, toast, log, owners });
    this.machine = null; // { buffer, address }, if its card can record
    this.state = 0; // the guest's recording stream: closed (0), set up (1) or records (2)
    this.used = false; // the guest used its sound card
    this.heard = null; // { stream, context, source } while it's on
    this.node = null;
    this.asking = null; // the visitor's click that waits for an answer
    this.answered = null; // who the visitor said yes to
    this.paused = false; // the machine stands still
    this.wentOff = false; // for that
    this.said = false;
    this.dismiss = null; // what the page said last
    this.number = 0;
    button.onclick = () => this.toggle();
    this.show();
  }

  get on() {
    return this.heard !== null;
  }

  show() {
    const { button, on } = this;
    button.hidden = !this.machine || !(this.used || on);
    button.textContent = on ? 'Mic on' : 'Mic';
    button.dataset.icon = on ? 'mic' : 'mic-off';
    button.classList.toggle('on', on);
    button.setAttribute('aria-pressed', String(on));
    button.title = on ? 'The microphone is on: the guest can hear you. Click to turn it off' :
      'The microphone is off: what the guest records is silence. Click to let it hear you';
  }

  // The machine is up; the ring is at `address` of its memory, 0: its card can't record.
  attach({ buffer }, address) {
    this.detach();
    this.machine = address ? { buffer, address } : null;
    if (!address && (this.on || this.asking)) this.off('this machine can\'t record');
    if (this.on) this.connect();
    this.show();
  }

  // The machine stopped, and its memory is to go. (It may start again: until then the microphone is on,
  // and nobody hears it.)
  detach() {
    this.disconnect();
    this.machine = null;
    this.state = 0;
    this.paused = this.wentOff = false;
  }

  // The guest uses its sound card.
  usable() {
    if (this.used) return;
    this.used = true;
    this.show();
  }

  // The guest's recording stream.
  changed(state) {
    this.state = state;
    if (state > 0) this.usable();
    if (state !== RUNNING || this.on || this.asking || this.said || !this.machine) return;
    this.said = true;
    this.say('info', 'The guest records silence', 'The microphone is off. To let the guest hear you, click "Mic" at the top of the page.', [], 20_000);
  }

  // (Only the last one counts, and none once it's on.)
  say(...notice) {
    this.dismiss?.();
    this.dismiss = this.toast(...notice);
  }

  toggle() {
    if (this.on || this.asking) {
      this.off();
      return;
    }
    this.turnOn();
  }

  // (Only ever from the visitor's click.)
  async turnOn() {
    if (this.on || this.asking || !this.machine) return;
    if (this.paused) {
      this.say('info', 'The machine is paused', 'Turn the microphone on once it goes on.');
      return;
    }
    const asking = this.asking = {};
    const who = whose(this.owners());
    if (who && this.answered !== who) {
      const yes = await this.ask(who);
      if (this.asking !== asking) return;
      if (!yes) {
        this.asking = null;
        return;
      }
      this.answered = who;
    }
    // (Before the browser's question: it's the click that lets it run.)
    const context = new AudioContext({ latencyHint: 'interactive' });
    let stream = null;
    try {
      const loading = context.audioWorklet.addModule(new URL('./mic-worklet.js', import.meta.url));
      loading.catch(() => {});
      if (!navigator.mediaDevices?.getUserMedia) throw new Error('it has no microphone for pages');
      stream = await navigator.mediaDevices.getUserMedia({ audio: true });
      if (this.asking === asking) await loading;
    } catch (e) {
      stop(stream, context);
      if (this.asking !== asking) return;
      this.asking = null;
      this.log('warn', `the microphone stays off: ${e.name === 'Error' ? '' : `${e.name}: `}${e.message}`);
      this.say('warn', 'The microphone stays off', refusal(e), [], 15_000);
      return;
    }
    // (Turned off again meanwhile, or the machine was paused or stopped.)
    if (this.asking !== asking) {
      stop(stream, context);
      return;
    }
    this.asking = null;
    this.said = true;
    this.dismiss?.();
    this.heard = { stream, context, source: new MediaStreamAudioSourceNode(context, { mediaStream: stream }) };
    const [track] = stream.getAudioTracks();
    track.onended = () => {
      if (this.heard?.stream !== stream) return;
      this.off('its device is gone, or the browser stopped it');
      this.say('warn', 'The microphone is off', 'It was unplugged, or the browser stopped it.', [], 15_000);
    };
    context.resume().catch(() => {});
    this.connect();
    this.log('info', 'the microphone is on');
    this.show();
  }

  // Resolves to whether the visitor lets the machine of `who` hear them.
  ask(who) {
    const { dialog } = this;
    dialog.querySelector('[data-mic="who"]').textContent = who;
    const yes = dialog.querySelector('button[value="on"]');
    // (The second click of a double click isn't an answer.)
    yes.disabled = true;
    setTimeout(() => (yes.disabled = false), 700);
    dialog.returnValue = '';
    dialog.showModal();
    return new Promise((resolve) => dialog.addEventListener('close', () => resolve(dialog.returnValue === 'on'), { once: true }));
  }

  // What it hears goes to the machine there is.
  connect() {
    if (!this.machine || !this.heard || this.node) return;
    const { context, source } = this.heard;
    const { buffer, address } = this.machine;
    const on = (this.number = (this.number % 0x7fffffff) + 1);
    Atomics.store(new Int32Array(buffer, address, HEADER_BYTES / 4), M.on, on);
    this.node = new AudioWorkletNode(context, 'guest-microphone', { numberOfInputs: 1, numberOfOutputs: 1, processorOptions: { buffer, address, on } });
    source.connect(this.node);
    // (Nothing comes out of it, but what leads nowhere doesn't run in every browser.)
    this.node.connect(context.destination);
  }

  // The machine hears nothing any more, nor is anything left of it in the ring (mic-worklet.js clears what
  // it writes at this moment).
  disconnect() {
    if (this.node) {
      this.node.port.postMessage('end');
      this.heard.source.disconnect();
      this.node.disconnect();
      this.node = null;
    }
    if (!this.machine) return;
    const { buffer, address } = this.machine;
    Atomics.store(new Int32Array(buffer, address, HEADER_BYTES / 4), M.on, 0);
    new Uint8Array(buffer, address + HEADER_BYTES, 4 * RING_FRAMES).fill(0);
  }

  // `why`, if it isn't the visitor's click, for the log. Returns whether it was on, or about to be.
  off(why = null) {
    const was = this.on || this.asking !== null;
    this.asking = null;
    if (this.dialog.open) this.dialog.close('');
    if (!this.on) return was;
    this.disconnect();
    const { stream, context } = this.heard;
    this.heard = null;
    stop(stream, context);
    this.log('info', `the microphone is off${why ? `: ${why}` : ''}`);
    this.show();
    return was;
  }

  // The machine stands still: nobody is to hear what is said meanwhile.
  pausing() {
    this.paused = true;
    if (this.off('the machine is paused')) this.wentOff = true;
  }

  // It goes on: the visitor may turn it on again.
  goesOn() {
    this.paused = false;
    if (!this.wentOff) return;
    this.wentOff = false;
    this.say('info', 'The microphone is off', 'It was turned off when the machine was paused.', [['Turn on', () => this.turnOn()]], 20_000);
  }

  // The machine is off, and no reboot follows.
  ended() {
    this.detach();
    this.off('the machine is off');
    this.used = false;
    this.show();
  }

  stats() {
    if (!this.machine) return null;
    const { buffer, address } = this.machine;
    const h = new Int32Array(buffer, address, HEADER_BYTES / 4);
    const get = (name) => Atomics.load(h, M[name]);
    return { on: this.on, state: this.state, context: this.heard?.context.state ?? null, rate: this.heard?.context.sampleRate ?? null,
      track: this.heard?.stream.getAudioTracks()[0].readyState ?? null,
      // What is in the ring that isn't silence, what the guest hasn't heard yet, and how often it began to
      // hear, went without, and skipped some.
      loud: new Int16Array(buffer, address + HEADER_BYTES, 2 * RING_FRAMES).reduce((n, s) => n + (s !== 0), 0),
      aheadMs: Math.round(((get('write') - get('read')) | 0) * 10_000 / RATE) / 10, starts: get('starts'), gaps: get('gaps'), skips: get('skips') };
  }
}

function stop(stream, context) {
  for (const track of stream?.getTracks() ?? []) track.stop();
  context.close().catch(() => {});
}
