// The GPT of a disk that got bigger, put right while the machine is off (worker.js, before a boot).
//
// A GPT has a copy of its header and entries at the disk's end, and says where the disk ends. After the
// disk grew both are in the middle of it: Linux still finds the partitions but complains, and some tools
// refuse to go on or ask first. So, as `sgdisk -e` does: the copy is written at the new end, then
// the first header points to it, so a page that closes in between leaves the old, valid header. No
// partition changes: growing the last one and its filesystem is the guest's (growpart, resize2fs).

const SECTOR = 512;
const SIGNATURE = 'EFI PART';
const MAX_ENTRIES_BYTES = 1 << 20;

const CRC = Uint32Array.from({ length: 256 }, (_, n) => {
  for (let k = 0; k < 8; k++) n = n & 1 ? (n >>> 1) ^ 0xedb88320 : n >>> 1;
  return n;
});
export function crc32(bytes) {
  let c = 0xffffffff;
  for (const b of bytes) c = CRC[(c ^ b) & 0xff] ^ (c >>> 8);
  return (c ^ 0xffffffff) >>> 0;
}

const viewOf = (bytes) => new DataView(bytes.buffer, bytes.byteOffset, bytes.length);
const lba = (view, at) => Number(view.getBigUint64(at, true)); // (past 2^53: no valid place here)

// The header's sector with its checksum (which is taken with the field zero).
function sealed(header) {
  const view = viewOf(header);
  view.setUint32(16, 0, true);
  view.setUint32(16, crc32(header.subarray(0, view.getUint32(12, true))), true);
  return header;
}

// Moves the GPT's copy of `disk` (disk.js Disk) to its end if the disk ends after it now. Whether it did:
// not without a valid GPT, whose disk is the guest's business.
export async function growGpt(disk) {
  const last = disk.size / SECTOR - 1;
  const at = async (sector, bytes) => {
    const out = new Uint8Array(bytes);
    await disk.read(sector * SECTOR, [out]);
    return out;
  };
  if (last < 3) return false;
  const header = await at(1, SECTOR);
  const view = viewOf(header);
  if (new TextDecoder().decode(header.subarray(0, 8)) !== SIGNATURE) return false;
  const headerBytes = view.getUint32(12, true);
  if (headerBytes < 92 || headerBytes > SECTOR || view.getUint32(16, true) !== viewOf(sealed(header.slice())).getUint32(16, true)) return false;
  const [mine, copy, lastUsable, entriesAt] = [lba(view, 24), lba(view, 32), lba(view, 48), lba(view, 72)];
  const entriesBytes = view.getUint32(80, true) * view.getUint32(84, true);
  if (mine !== 1 || !(copy < last) || entriesBytes === 0 || entriesBytes > MAX_ENTRIES_BYTES) return false;
  const sectors = Math.ceil(entriesBytes / SECTOR);
  // (The disk is hardly bigger: the copy would be over what the partitions may use.)
  if (!(entriesAt >= 2 && entriesAt + sectors <= last - sectors && lastUsable < last - sectors)) return false;
  const entries = await at(entriesAt, sectors * SECTOR);
  if (crc32(entries.subarray(0, entriesBytes)) !== view.getUint32(88, true)) return false;

  view.setBigUint64(48, BigInt(last - sectors - 1), true);
  const second = header.slice();
  viewOf(second).setBigUint64(24, BigInt(last), true);
  viewOf(second).setBigUint64(32, 1n, true);
  viewOf(second).setBigUint64(72, BigInt(last - sectors), true);
  await disk.write((last - sectors) * SECTOR, [entries, sealed(second)]);
  disk.flush();
  view.setBigUint64(32, BigInt(last), true);
  await disk.write(SECTOR, [sealed(header)]);
  // The protective MBR's one partition covers the disk, as far as 32 bits go.
  const mbr = await at(0, SECTOR);
  if (mbr[510] === 0x55 && mbr[511] === 0xaa && mbr[446 + 4] === 0xee && viewOf(mbr).getUint32(446 + 8, true) === 1) {
    viewOf(mbr).setUint32(446 + 12, Math.min(last, 0xffffffff), true);
    await disk.write(0, [mbr]);
  }
  disk.flush();
  return true;
}
