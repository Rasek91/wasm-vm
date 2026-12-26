// Which snapshot a machine's snapshots, and its present state, come from.
//
// A snapshot's meta.json has `parents`: the ids of the snapshot the machine came from when it was taken, of
// the one that one came from, and so on, the nearest first; a machine's record has the same of its present
// state, as `at` (vms.js). The parent is the first one that still exists. So deleting one rewrites nothing
// (a page that knows nothing of this deletes them too): those after it come from the one before it from then on.
//
// Older snapshots have none and come from nowhere, and a file's may say anything: a cycle is cut, and
// however deep the tree is, nothing here recurses on its depth.
const MAX_PARENTS = 100;
const MAX_LEVEL = 3; // of branches in branches

// The ids in `parents`, what isn't one left out.
export const pathOf = ({ parents } = {}) =>
  (Array.isArray(parents) ? parents : []).filter((id) => typeof id === 'string' && /^[\w-]{1,64}$/.test(id)).slice(0, MAX_PARENTS);

// The path of what comes from snapshot `m`.
export const pathFrom = (m) => [m.id, ...pathOf(m)].slice(0, MAX_PARENTS);

// `path` without those that aren't in `list` (meta.json's) any more, for a snapshot taken now.
export function known(path, list) {
  const ids = new Set(list.map((m) => m.id));
  return pathOf({ parents: path }).filter((id) => ids.has(id));
}

const time = (m) => (Number.isFinite(m.created) ? m.created : 0);

// `list` as a tree, for a machine whose present state has path `at`: { current (the snapshot it comes from, or
// null), lines }. `lines` are entries { m, parent (a meta.json or null), branches: [entry] }, each followed by
// its parent as long as they are one line: first the present state's, from it back, then the others, the
// newest first. A snapshot's `branches` are the lines that left there, likewise (an automatic one
// that nothing comes from, autosnap.js, is always a branch, after the others); those of the deepest level have
// theirs beside them (`parent` tells).
export function treeOf(list, at = []) {
  const nodes = new Map(list.map((m) => [m.id, { m, parent: null, children: [], newest: time(m), next: null, seen: 0 }]));
  for (const n of nodes.values()) n.parent = nodes.get(pathOf(n.m).find((id) => id !== n.m.id && nodes.has(id))) ?? null;
  // (A walk up from each that meets itself is a cycle.)
  let walk = 0;
  for (const start of nodes.values()) {
    walk++;
    for (let n = start; n && n.seen < walk; n = n.parent) {
      if (n.seen) break; // (Another walk's.)
      n.seen = walk;
      if (n.parent?.seen === walk) n.parent = null;
    }
  }
  const roots = [];
  for (const n of nodes.values()) (n.parent?.children ?? roots).push(n);
  // The parents before their children, and back.
  const order = [...roots];
  for (let i = 0; i < order.length; i++) for (const c of order[i].children) order.push(c);
  for (const n of order.reverse()) if (n.parent) n.parent.newest = Math.max(n.parent.newest, n.newest);
  const newestFirst = (a, b) => b.newest - a.newest || (a.m.id < b.m.id ? 1 : -1);
  const aside = (n) => !!n.m.periodic && n.children.length === 0;
  const current = nodes.get(pathOf({ parents: at }).find((id) => nodes.has(id))) ?? null;
  for (const n of order) {
    n.children.sort((a, b) => aside(a) - aside(b) || newestFirst(a, b));
    n.next = n.children.length > 0 && !aside(n.children[0]) ? n.children[0] : null;
  }
  // (The present state is what comes next there.)
  if (current) current.next = null;
  let top = current;
  for (; top?.parent; top = top.parent) top.parent.next = top;
  const lines = [];
  const work = roots.sort((a, b) => (b === top) - (a === top) || newestFirst(a, b)).map((start) => ({ start, out: lines, level: 0 }));
  for (const { start, out, level } of work) {
    const line = [];
    for (let n = start; n; n = n.next) line.push(n);
    for (const n of line.reverse()) {
      const entry = { m: n.m, parent: n.parent?.m ?? null, branches: [] };
      out.push(entry);
      for (const c of n.children) if (c !== n.next) work.push(level < MAX_LEVEL ? { start: c, out: entry.branches, level: level + 1 } : { start: c, out, level });
    }
  }
  return { current: current?.m ?? null, lines };
}
