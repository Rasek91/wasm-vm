// The display's own worker (display.js, #display=...&render=webgl|offscreen): puts the guest's
// frames on the page's canvas, handed over as an OffscreenCanvas, so the page's main thread does
// no copying or uploading. On the animation frame after the guest changed the display the Screen
// takes the damage from the shared memory and draws it (WebGL 2: texSubImage2D of the damaged
// rectangle straight from the memory; else a 2D context); in between it waits on the display's
// serial, without animation frames. It only reads the memory.
//
// With gpu=virgl the 3D renderer (virgl.js) runs here too, with the Screen's WebGL context: on
// every animation frame it puts the guest's next flipped frame on the canvas (vsync()), and a
// guest that flips faster than that waits for it, so it flips at the canvas's rate (it runs on
// every animation frame then).
//
// With gpu=venus the Vulkan renderer (venus.js, imported only then) runs here too, with WebGPU:
// virgl.js's Renderer takes the ring and hands it what is venus's.
//
// Messages: { memory, address, canvas, render, counts, virgl } starts it (answered with { type:
// 'started', render }: 'webgl', or 'offscreen' if WebGL 2 failed; virgl: null, or { ring, wake,
// ram, ramBytes, gl, venus, window, windowBytes } for the renderer, which posts { type: 'virgl',
// stats } every second, and venus.js { type: 'venus', stats });
// { type: 'capture', id } reads the canvas back ({ type: 'captured', id, image: { width, height,
// data } or null }); { type: 'virgl-dump', id } answers { type: 'virgl-dump', id, dump } with the
// renderer's last programs (TGSI and GLSL), where its ring is and (gpu=venus) venus.js's rings,
// replies and waits, for debugging, or null without the renderer.

import { Screen, serialChanged } from './display.js';
import { Renderer } from './virgl.js';

let screen = null;
let renderer = null;

// Every animation frame (a timer where a worker has no requestAnimationFrame).
const nextFrame = typeof requestAnimationFrame === 'function' ? requestAnimationFrame : (f) => setTimeout(f, 16);

onmessage = async ({ data }) => {
  if (data.type === 'capture') {
    const send = (image) => postMessage({ type: 'captured', id: data.id, image }, image ? [image.data.buffer] : []);
    if (screen) screen.captureNext(send);
    else send(null);
    return;
  }
  if (data.type === 'virgl-dump') {
    postMessage({ type: 'virgl-dump', id: data.id, dump: renderer?.dump() ?? null });
    return;
  }
  let render = data.render;
  try {
    screen = new Screen({ ...data, render });
  } catch (e) {
    // A canvas that has given out a WebGL context can't give a 2D one: only when there was none.
    console.warn(`display: no WebGL 2 (${e.message}), drawing with a 2D context`);
    render = '2d';
    screen = new Screen({ ...data, render });
  }
  if (screen.render !== 'webgl') render = 'offscreen';
  else render = 'webgl';
  postMessage({ type: 'started', render });
  if (data.virgl) {
    // Without WebGL 2 it still takes the guest's work (and draws nothing).
    const post = (message) => postMessage(message);
    renderer = new Renderer({ ...data.virgl, memory: data.memory, screen: render === 'webgl' && data.virgl.gl !== false ? screen : null,
      post });
    if (data.virgl.venus) {
      try {
        const { Venus } = await import('./venus.js');
        renderer.venus = await Venus.create({ memory: data.memory, window: data.virgl.window, windowBytes: data.virgl.windowBytes,
          renderer, post });
      } catch (e) {
        console.warn(`venus: the renderer didn't start (${e.message}): the guest's Vulkan draws nothing`);
        console.warn(e);
      }
    }
    renderer.start();
  }
  const frame = () => {
    screen.frame();
    renderer?.vsync();
    const changed = renderer ? null : serialChanged(screen.i32, screen.serial);
    if (changed) changed.then(() => nextFrame(frame));
    else nextFrame(frame);
  };
  nextFrame(frame);
};
