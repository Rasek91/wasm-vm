// Room in the browser's storage (OPFS), where the disks' writes and the snapshots go: a warning when
// it runs low, and what the page shows when it's full. The machine is paused then (worker.js holds
// the guest's disk requests) until the visitor made room, chose I/O errors, or turned it off.
//
// - lowSpace({ usage, quota }): how much is free if that's little, else null. As far as the browser
//   says (navigator.storage.estimate()): recent Chromes always name a quota of 10 GiB more than what's
//   used, so there no warning comes before the storage is full.
// - watchSpace(uses, warn): looks once a minute while uses() says the disks are kept there, and
//   calls warn(text) once each time the room gets low; the function it returns looks at once, and
//   warns also if it did before (before a snapshot).
// - fullCard(dialog, { retry, giveUp, powerOff, open }): the card (console.html's #full), next to the
//   panels that make room (open(name): 'storage' or 'snaps'), so not a modal dialog. It writes
//   nothing, nor loads anything. show(message) opens it, or says that there's still no room.
const LOW_BYTES = 500e6;
const LOW_PART = 0.05;
const CHECK_MS = 60_000;
const COUNT_MS = 2000; // the open card counts the storage again this often

const mb = (n) => Math.round(n / 1e6).toLocaleString();
const estimate = () => navigator.storage?.estimate?.().catch(() => null) ?? Promise.resolve(null);

export function lowSpace({ usage = 0, quota = 0 }) {
  const free = Math.max(quota - usage, 0);
  return quota > 0 && (free < LOW_BYTES || free < LOW_PART * quota) ? free : null;
}

export function watchSpace(uses, warn) {
  let warned = false;
  const look = async (again) => {
    const e = uses() ? await estimate() : null;
    if (!e) return;
    const free = lowSpace(e);
    if (free !== null && (again || !warned)) {
      warn(`${mb(free)} MB of the ${mb(e.quota)} MB the browser allows this page are left. The machine is paused when nothing is: ` +
        'delete snapshots or offline images you don\'t need (Snapshots, Storage).');
    }
    warned = free !== null;
  };
  setInterval(() => look(false), CHECK_MS);
  return () => look(true);
}

export function fullCard(dialog, { retry, giveUp, powerOff, open }) {
  const part = (name) => dialog.querySelector(`[data-full="${name}"]`);
  const buttons = [...dialog.querySelectorAll('button')];
  const button = (name) => buttons.find((b) => b.name === name);
  let timer = null;
  const count = async () => {
    const e = await estimate();
    if (!e) return;
    // (The quota only if it can be true: the storage is full.)
    part('used').textContent = `This page uses ${mb(e.usage)} MB${lowSpace(e) === null ? '' : ` of the ${mb(e.quota)} MB the browser allows it`}.`;
  };
  const wait = (on) => {
    for (const name of ['retry', 'errors']) button(name).disabled = on;
  };
  const answer = (run) => () => {
    wait(true);
    part('note').textContent = '';
    run();
  };
  button('retry').onclick = answer(retry);
  button('errors').onclick = answer(giveUp);
  button('off').onclick = powerOff;
  // (Not a click elsewhere, which would close the panel again.)
  for (const name of ['storage', 'snaps']) {
    button(name).onclick = (e) => {
      e.stopPropagation();
      open(name);
    };
  }
  return {
    get open() {
      return dialog.open;
    },
    show(message) {
      wait(false);
      part('error').textContent = message;
      count();
      if (dialog.open) {
        part('note').textContent = 'Still no room: free some more, then Retry.';
        button('retry').focus();
        return;
      }
      part('note').textContent = '';
      dialog.show();
      timer = setInterval(count, COUNT_MS);
    },
    close() {
      clearInterval(timer);
      if (dialog.open) dialog.close();
    },
  };
}
