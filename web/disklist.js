// The disks in the start page's settings (landing.js): those of the machine there, each with Enlarge and,
// if it was added, Remove, and "Add disk"; for a new machine the blank ones to make with it. A change of a
// machine that is there happens at once, after a question that says what it does (vmdisks.js), so only
// while it's off.
import { MAX_DISKS, imageDisksOf } from './vms.js';
import { addDisk, enlargeDisk, removeDisk, snapshotsWith } from './vmdisks.js';
import { ask, vmName } from './vmlist.js';

const SIZES = [1, 2, 4, 8, 16, 32, 64].map((n) => n * 2 ** 30);
const byId = (id) => document.getElementById(id);
const el = (tag, props = {}, ...children) => {
  const e = Object.assign(document.createElement(tag), props);
  e.append(...children);
  return e;
};
// (A size in bytes, as RAM and disks have them.)
export const gib = (n) => (n >= 2 ** 30 ? `${Number((n / 2 ** 30).toFixed(1))} GiB` : `${Math.round(n / 2 ** 20)} MiB`);
// The sizes to offer for a disk of more than `min` bytes in chunks of `chunkSize`.
export const sizesAbove = (min, chunkSize = 1) => SIZES.filter((n) => n > min && n % chunkSize === 0);
const device = (k) => `/dev/vd${'abcd'[k]}`;

// `changed()`: a machine's disks changed; `update()`: a new one's.
export function diskList({ changed, update }) {
  const list = byId('disks');
  const add = byId('disk-add');
  const why = byId('disks-why');
  let blank = []; // the sizes of a new machine's blank disks
  let now = {};

  const sizeField = (sizes, pick) => {
    const select = el('select', { id: 'ask-size' }, ...sizes.map((n) => new Option(gib(n), n, false, n === pick)));
    return { more: [el('div', { className: 'field' }, el('label', { htmlFor: 'ask-size', textContent: 'Size' }), select)], size: () => Number(select.value) };
  };
  const goes = async (k) => {
    const n = (await snapshotsWith(now.vm, k)).length;
    return n > 0 ? [`Its ${n === 1 ? 'snapshot goes' : `${n} snapshots go`} with it: ${n === 1 ? 'it has' : 'they have'} this disk as it is now.`] : [];
  };

  add.onclick = async () => {
    const { vm, count } = now;
    const field = sizeField(SIZES, 8 * 2 ** 30);
    await ask({ title: 'Add a disk', more: field.more, ok: 'Add',
      lines: [`A blank disk, ${device(count)} in the machine. It takes storage in this browser only as it's written. The guest has to format it, e.g. with mkfs.ext4 ${device(count)}.`,
        ...(vm ? ['The machine\'s snapshots can\'t be resumed while it has the disk.'] : [])],
      act: async () => {
        if (vm) {
          await addDisk(vm.id, field.size());
          await changed();
        } else {
          blank.push(field.size());
          update();
        }
      } });
  };
  const enlarge = async (k, d) => {
    const { vm } = now;
    const field = sizeField(sizesAbove(d.size, d.chunkSize));
    await ask({ title: `Enlarge disk ${k + 1}`, more: field.more, ok: 'Enlarge',
      lines: [`It has ${gib(d.size)} now, and can't be made smaller again. The partition and the filesystem on it stay as they are: cloud images grow them at boot, in others growpart and resize2fs do.`,
        ...(await goes(k))],
      act: async () => {
        await enlargeDisk(vm.id, k, field.size());
        await changed();
      } });
  };
  const remove = async (k) => {
    const { vm } = now;
    if (!vm) {
      blank.splice(k - (now.count - blank.length), 1);
      update();
      return;
    }
    await ask({ title: `Remove disk ${k + 1} of "${vmName(vm)}"?`, danger: true, ok: 'Remove',
      lines: ['Everything on it is deleted. It can\'t be undone.', ...(await goes(k)), ...(k < vm.disks.length - 1 ? [`The disks after it move up: ${device(k + 1)} becomes ${device(k)}.`] : [])],
      act: async () => {
        await removeDisk(vm.id, k);
        await changed();
      } });
  };

  return {
    blank: () => [...blank],
    reset: (sizes = []) => (blank = [...sizes]),
    // Shows the disks of `vm`, whose state (vms.js vmState) is `state`, or of a new machine of an image with
    // `images` disks. `off`: they can't be changed at all, for that reason.
    show({ vm, state = 'off', images = 0, off = '' }) {
      const disks = vm ? vm.disks : [...new Array(images).fill(null), ...blank.map((size) => ({ size, base: { blank: true } }))];
      now = { vm, count: disks.length };
      const reason = off || (!vm || state === 'off' ? '' : state === 'suspended' ? 'It\'s suspended: resume it and shut it down to change its disks' : 'It\'s open in another tab: close that tab to change its disks');
      why.textContent = reason;
      why.hidden = !reason;
      add.hidden = disks.length >= MAX_DISKS;
      add.disabled = !!reason;
      const shared = vm ? imageDisksOf(vm).length : images;
      const button = (text, k, f, disabled = false) => {
        const b = el('button', { type: 'button', className: 'btn', textContent: text, onclick: f, disabled: disabled || !!reason });
        b.setAttribute('aria-label', `${text} disk ${k + 1}`);
        return b;
      };
      list.replaceChildren(...disks.flatMap((d, k) => (!d ? [] : [el('li', {},
        el('span', {}, el('b', { textContent: gib(d.size) }), el('small', { textContent: `${device(k)}, ${k >= shared ? 'added' : d.base.file ? 'the disk file' : 'the image\'s'}` })),
        ...(vm ? [button('Enlarge', k, () => enlarge(k, d), sizesAbove(d.size, d.chunkSize).length === 0)] : []),
        ...(k >= shared ? [button('Remove', k, () => remove(k))] : []))])));
      list.hidden = list.childElementCount === 0;
    },
  };
}
