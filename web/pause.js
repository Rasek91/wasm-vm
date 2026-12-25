// Why the machine is paused: the page sends every vCPU's worker 'pause' and 'resume' with a reason, and
// they go on once no reason is left (worker.js `pauses`). The page's reasons:
//   user      "Pause", until "Resume"
//   hidden    nobody sees the page
//   disk      the browser's storage is full (space.js)
//   suspend   its state is being saved, then it's powered off
// ('snapshot' is main.js takeSnapshot's own: too short for any of this.)
//
// `running()`: whether the vCPUs had started, so that there's a clock to hold; `send(type, reason)` tells
// the workers; `paused()` runs when the first reason comes, `goesOn(ms)` when the last one went, `ms`
// after that (0: the vCPUs hadn't started).
export class Pauses {
  #reasons = new Set();
  #at = null;

  constructor({ now = () => performance.now(), running, send, paused = () => {}, goesOn = () => {} }) {
    Object.assign(this, { now, running, send, paused, goesOn });
  }

  has(reason) {
    return this.#reasons.has(reason);
  }

  // The reasons there are, for a worker that starts now.
  get reasons() {
    return [...this.#reasons];
  }

  // Pauses for `reason`, or no longer (`on` false). Returns how long the machine was paused if it goes on
  // now, else 0.
  set(reason, on) {
    if (on === this.has(reason)) return 0;
    if (on) {
      const first = this.#reasons.size === 0;
      if (first) this.#at = this.running() ? this.now() : null;
      this.#reasons.add(reason);
      this.send('pause', reason);
      if (first) this.paused();
      return 0;
    }
    this.#reasons.delete(reason);
    const ms = this.#reasons.size > 0 || this.#at === null ? 0 : this.now() - this.#at;
    // (The clock first: a vCPU that goes on reads it.)
    if (this.#reasons.size === 0) this.goesOn(ms);
    this.send('resume', reason);
    return ms;
  }

  // The machine stopped: the next one isn't paused, but for a hidden page, and has a clock of its own.
  stopped() {
    for (const reason of this.reasons) if (reason !== 'hidden') this.#reasons.delete(reason);
    this.#at = null;
  }
}
