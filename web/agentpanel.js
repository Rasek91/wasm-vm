// The "Guest" panel: one command run in the guest, with what it printed, and a file copied to the
// guest or from it, through the QEMU guest agent (agent.js), so without a shell on a terminal, a
// shared folder or a network. Only the visitor's clicks start any of it. What the guest answers is shown
// as text: the end of a long output, without control characters.
import { AgentError, READ, RUN, WRITE, blockedText, text } from './agent.js';

const SHOWN = 100_000; // characters of an output, its end

const size = (n) => (n < 1e3 ? `${n} B` : n < 1e6 ? `${(n / 1e3).toFixed(1)} kB` : `${(n / 1e6).toFixed(1)} MB`);

// Program output for a <pre>: lines and tabs stay, colours and other control characters go.
export function outputText(bytes, max = SHOWN) {
  const tail = bytes.subarray(Math.max(0, bytes.length - 4 * max));
  const all = new TextDecoder().decode(tail).replace(/\x1b\[[0-9;?]*[ -/]*[@-~]/g, '').replace(/\r\n/g, '\n').replace(/(?![\n\t])[\p{Cc}\p{Cf}\p{Co}\p{Cn}\p{Zl}\p{Zp}]/gu, '');
  const cut = tail.length < bytes.length || all.length > max;
  return { text: all.slice(-max), cut };
}

// How a command ended, in a line.
export function endText({ code, signal, out, err, truncated }, ms) {
  const how = signal !== null ? `ended by signal ${signal}` : code === null ? 'ended' : `exit code ${code}`;
  const nothing = out.length + err.length === 0 ? ', printed nothing' : '';
  return `${how} after ${(ms / 1000).toFixed(1)} s${nothing}${truncated ? '; the agent kept only the first 16 MiB of its output' : ''}`;
}

// Where a file named `name` goes for the path asked for: into a folder (`/` at its end), else that path.
export const targetOf = (path, name) => (path === '' ? `/root/${name}` : path.endsWith('/') ? path + name : path);

// The name to save the guest's file at `path` under.
export const nameOf = (path) => text(path.split('/').filter(Boolean).pop(), 200) || 'file';

export function agentPanel(panel, button, picker, agent) {
  const { run, copy } = Object.fromEntries([...panel.querySelectorAll('form')].map((f) => [f.getAttribute('name'), f.elements]));
  const forms = panel.querySelectorAll('form');
  const note = (name, line, bad = false) => {
    const element = panel.querySelector(`[data-note=${name}]`);
    element.textContent = line;
    element.classList.toggle('bad', bad);
  };
  const running = { run: null, copy: null }; // an AbortController each
  const blocked = (names) => agent.info?.blocked.find((name) => names.includes(name));
  const update = () => {
    button.hidden = agent.port === null;
    const { info } = agent;
    panel.querySelector('.head').textContent = !agent.open ? 'No agent runs in the guest. Install its package qemu-guest-agent, and this page can run commands there and copy files.' :
      info === null ? 'The guest\'s agent hasn\'t answered yet.' :
        `${[info.host, info.system].filter(Boolean).join(', ') || 'The guest'}: as root, through its QEMU guest agent`;
    run.start.disabled = !agent.open || running.run !== null || blocked(RUN) !== undefined;
    run.start.hidden = !(run.stop.hidden = running.run === null);
    copy.get.disabled = !agent.open || running.copy !== null || blocked(READ) !== undefined;
    copy.send.disabled = !agent.open || running.copy !== null || blocked(WRITE) !== undefined;
    copy.cancel.hidden = running.copy === null;
    for (const [name, needs] of [['run', RUN], ['copy', [...READ, ...WRITE]]]) {
      if (running[name] === null && blocked(needs)) note(name, blockedText(blocked(needs)), true);
    }
  };
  // Runs `work(signal)` as the panel's `name`; says how it failed.
  const start = async (name, work) => {
    if (running[name]) return;
    const control = new AbortController();
    running[name] = control;
    update();
    try {
      await work(control.signal);
    } catch (e) {
      note(name, e.name === 'AbortError' ? 'cancelled' : e instanceof AgentError ? e.message : `it failed: ${e.message}`, true);
    }
    running[name] = null;
    update();
  };
  const progress = (what) => (at, total) => note('copy', `${what}: ${size(at)}${total ? ` of ${size(total)} (${Math.floor((100 * at) / total)}%)` : ''}`);

  forms[0].onsubmit = (e) => {
    e.preventDefault();
    const command = run.command.value.trim();
    if (command === '') return;
    start('run', async (signal) => {
      const show = (name, bytes) => {
        const element = panel.querySelector(`[data-out=${name}]`);
        const shown = outputText(bytes);
        element.textContent = shown.text;
        element.hidden = bytes.length === 0;
        return shown.cut;
      };
      show('out', new Uint8Array(0));
      show('err', new Uint8Array(0));
      note('run', 'running');
      const t0 = performance.now();
      const result = await agent.run(command, { signal });
      const cut = [show('out', result.out), show('err', result.err)].includes(true);
      note('run', `${endText(result, performance.now() - t0)}${cut ? '; only the end is shown' : ''}`, result.code !== 0);
    });
  };
  run.stop.onclick = () => running.run?.abort();
  forms[1].onsubmit = (e) => {
    e.preventDefault();
    const path = copy.path.value.trim();
    if (path === '') {
      note('copy', 'type the file\'s path in the guest first', true);
      return;
    }
    start('copy', async (signal) => {
      const blob = await agent.readFile(path, { signal, progress: progress(`getting ${path}`) });
      const a = document.createElement('a');
      a.href = URL.createObjectURL(blob);
      a.download = nameOf(path);
      a.click();
      setTimeout(() => URL.revokeObjectURL(a.href), 60_000);
      note('copy', `saved ${path} on this device as ${a.download} (${size(blob.size)})`);
    });
  };
  copy.send.onclick = () => picker.click();
  copy.cancel.onclick = () => running.copy?.abort();
  picker.onchange = () => {
    const file = picker.files[0];
    picker.value = '';
    if (!file) return;
    const path = targetOf(copy.path.value.trim(), file.name);
    start('copy', async (signal) => {
      const there = await agent.hasFile(path);
      if (there && !confirm(`Replace ${path} in the guest?`)) {
        note('copy', 'not sent');
        return;
      }
      let begun = false;
      try {
        await agent.writeFile(path, file, { signal, progress: (at, total) => {
          begun = true;
          progress(`sending ${file.name}`)(at, total);
        } });
      } catch (e) {
        if (!begun) throw e;
        throw new AgentError(`${e.name === 'AbortError' ? 'cancelled' : e.message}. ${path} in the guest has a part of the file only`);
      }
      note('copy', `sent ${file.name} to ${path} in the guest (${size(file.size)})` +
        (!there && blocked(RUN) ? '. Every user of the guest may change it: use chmod' : ''));
    });
  };
  button.onclick = () => {
    panel.hidden = !panel.hidden;
    update();
    if (!panel.hidden) run.command.focus();
  };
  agent.onchange = update;
  update();
}
