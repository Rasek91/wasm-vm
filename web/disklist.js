// The disks in the start page's settings (landing.js): those of the machine there, each with Enlarge and,
// if it was added, Remove, and "Add disk"; its CD and DVD images, each with Eject, and "Insert CD/DVD
// image"; for a new machine the blank ones and the CDs to make with it. A change of a
// machine that is there happens at once, after a question that says what it does (vmdisks.js), so only
// while it's off.
import { keepCd } from './diskfile.js';
import { shown } from './trust.js';
import { MAX_DISKS, cdId, drivesOf, imageDisksOf } from './vms.js';
import { addDisk, ejectCd, enlargeDisk, insertCd, removeDisk, snapshotsWith } from './vmdisks.js';
import { ask, sizeText, vmName } from './vmlist.js';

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
const cdDevice = (drive) => `/dev/sr${drive}`;

// `changed()`: a machine's disks changed; `update()`: a new one's; `choose()`: the visitor picks a CD image, for
// `insert`.
export function diskList({ changed, update, choose }) {
  const list = byId('disks');
  const add = byId('disk-add');
  const addCd = byId('cd-add');
  const why = byId('disks-why');
  let blank = []; // the sizes of a new machine's blank disks
  let cds = []; // its CD images (vms.js cdDisk's `base`), each in a CD drive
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
      blank.splice(k - now.images, 1);
      update();
      return;
    }
    await ask({ title: `Remove disk ${k + 1} of "${vmName(vm)}"?`, danger: true, ok: 'Remove',
      lines: ['Everything on it is deleted. It can\'t be undone.', ...(await goes(k)), ...(k < now.count - 1 ? [`The disks after it move up: ${device(k + 1)} becomes ${device(k)}.`] : [])],
      act: async () => {
        await removeDisk(vm.id, k);
        await changed();
      } });
  };

  addCd.onclick = () => choose();
  // The CD or DVD image `file` (a File; `size`: DiskFile's, `handle`: its FileSystemFileHandle, if the browser gave one)
  // into the machine, if the visitor wants that.
  // `fresh`: into a new machine, whose form `fresh()` shows before it's in there; into the one in the settings if
  // the visitor chooses that.
  const insert = async (file, handle, size, fresh = null) => {
    const { vm, count, inside, free, reason } = now;
    const name = shown(file.name);
    const id = await cdId(file);
    const full = reason || (count + inside.length >= MAX_DISKS ? `A machine has at most ${MAX_DISKS} disks: remove one or eject a CD/DVD image first` :
      inside.includes(id) ? 'It\'s in the machine already' : '');
    const to = vm ? `"${vmName(vm)}"` : 'the new machine';
    if (full && !fresh) {
      await ask({ title: `${name} can't go into ${to}`, lines: [`${full}.`] });
      return;
    }
    const copies = `Copy into the browser (${sizeText(file.size)} at most)`;
    const how = el('select', { id: 'ask-how' }, new Option('Use the file: it can\'t be moved or changed, and the browser may ask for it again', 'use'), new Option(copies, 'copy'));
    const into = el('select', { id: 'ask-into' }, new Option('A new one', ''), ...(vm && !full ? [new Option(vmName(vm), 'this')] : []));
    const isNew = () => !!fresh && into.value === '';
    const field = (label, select) => el('div', { className: 'field' }, el('label', { htmlFor: select.id, textContent: label }), select);
    const dev = cdDevice(free);
    await ask({ title: fresh ? `Start a machine from ${name}` : `Insert ${name} into ${to}`, ok: fresh ? 'Continue' : 'Insert', stoppable: true,
      lines: [fresh ? 'It needs the installer or the live system of an arm64 (aarch64) Linux on it. A new machine gets a blank disk to install the system on.' :
        `It's in the machine's CD drive, ${dev}: "mount ${dev} /mnt" shows its files. If it has an installer or a live system for arm64, the machine starts from it.`,
        ...(handle ? [] : [`It's copied into the browser's storage: ${sizeText(file.size)} at most.`]),
        ...(!vm || full ? [] : fresh ? [`In ${to} it's in the CD drive; the machine's snapshots of before can't be resumed while it's in there.`] :
          ['The machine\'s snapshots of before can\'t be resumed while it\'s in there.'])],
      more: [...(into.length > 1 && fresh ? [field('The machine', into)] : []), ...(handle ? [field('The file', how)] : [])],
      act: async (_, { say, signal }) => {
        const copy = !handle || how.value === 'copy';
        await keepCd(file, id, copy ? null : handle, { signal, say: (share) => say(`Copying: ${Math.floor(100 * share)}%`) });
        const base = { file: { name: file.name, size: file.size, lastModified: file.lastModified, ...(copy ? { copy } : {}) }, id, size };
        if (vm && !isNew()) {
          await insertCd(vm.id, base);
          await changed();
        } else {
          if (isNew()) await fresh();
          cds.push(base);
          update();
        }
      } });
  };
  const eject = async (k, d) => {
    const { vm, count } = now;
    if (!vm) {
      cds.splice(k - count, 1);
      update();
      return;
    }
    const n = (await snapshotsWith(vm, k)).length;
    await ask({ title: `Eject ${shown(d.base.file.name)}?`, ok: 'Eject',
      lines: [d.base.file.copy ? 'The copy in this browser goes too, unless another machine has it. The file on this device stays.' : 'The file on this device stays.',
        ...(n > 0 ? [`${n === 1 ? 'A snapshot was' : `${n} snapshots were`} taken with it in the machine: to resume ${n === 1 ? 'it' : 'one'}, insert it again.`] : [])],
      act: async () => {
        await ejectCd(vm.id, k);
        await changed();
      } });
  };

  return {
    blank: () => [...blank],
    cds: () => [...cds],
    reset: (sizes = [], images = []) => {
      blank = [...sizes];
      cds = [...images];
    },
    insert,
    // Shows the disks of `vm`, whose state (vms.js vmState) is `state`, or of a new machine of an image with
    // `images` disks. `off`: they can't be changed at all, for that reason.
    show({ vm, state = 'off', images = 0, off = '' }) {
      const disks = vm ? vm.disks : [...new Array(images).fill(null), ...blank.map((size) => ({ size, base: { blank: true } })), ...cds.map((base) => ({ base, readOnly: true }))];
      const reason = off || (!vm || state === 'off' ? '' : state === 'suspended' ? 'It\'s suspended: resume it and shut it down to change its disks' : 'It\'s open in another tab: close that tab to change its disks ("CD/DVD" there changes its CDs)');
      const isCd = (d) => !!d?.readOnly;
      const drives = drivesOf({ disks: disks.map((d) => d ?? {}) });
      now = { vm, images, reason, count: disks.filter((d) => !isCd(d)).length, inside: disks.filter(isCd).map((d) => d.base.id), free: drives.free };
      why.textContent = reason;
      why.hidden = !reason;
      add.hidden = addCd.hidden = disks.length >= MAX_DISKS;
      add.disabled = addCd.disabled = !!reason;
      const shared = vm ? imageDisksOf(vm).length : images;
      const button = (text, k, f, disabled = false) => {
        const b = el('button', { type: 'button', className: 'btn', textContent: text, onclick: f, disabled: disabled || !!reason });
        b.setAttribute('aria-label', `${text} disk ${k + 1}`);
        return b;
      };
      const cdItem = (d, k) => {
        const eject1 = button('Eject', k, () => eject(k, d));
        eject1.setAttribute('aria-label', `Eject ${shown(d.base.file.name)}`);
        return el('li', {}, el('span', {}, el('b', { textContent: shown(d.base.file.name), dir: 'auto' }),
          el('small', { textContent: `${cdDevice(drives.of[k])}, CD/DVD image, ${sizeText(d.base.file.size)}${d.base.file.copy ? ', copied into this browser' : ''}` })), eject1);
      };
      list.replaceChildren(...disks.flatMap((d, k) => (!d ? [] : isCd(d) ? [cdItem(d, k)] : [el('li', {},
        el('span', {}, el('b', { textContent: gib(d.size) }), el('small', { textContent: `${device(k)}, ${k >= shared ? 'added' : d.base.file ? 'the disk file' : 'the image\'s'}` })),
        ...(vm ? [button('Enlarge', k, () => enlarge(k, d), sizesAbove(d.size, d.chunkSize).length === 0)] : []),
        ...(k >= shared ? [button('Remove', k, () => remove(k))] : []))])));
      list.hidden = list.childElementCount === 0;
    },
  };
}
