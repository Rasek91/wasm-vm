// The display's own worker (display.js, #display=...&render=webgl|offscreen): puts the guest's
// frames on the page's canvas, handed over as an OffscreenCanvas, so the page's main thread does
// no copying or uploading. Every animation frame of this worker the Screen takes the damage from
// the shared memory and draws it (WebGL 2: texSubImage2D of the damaged rectangle straight from
// the memory; else a 2D context). It only reads the memory.
//
// With gpu=virgl the 3D renderer (virgl.js) runs here too, with the Screen's WebGL context: on
// every animation frame it puts the guest's next flipped frame on the canvas (vsync()), and a
// guest that flips faster than that waits for it, so it flips at the canvas's rate.
//
// Messages: { memory, address, canvas, render, counts, virgl } starts it (answered with { type:
// 'started', render }: 'webgl', or 'offscreen' if WebGL 2 failed; virgl: null, or { ring, wake,
// ram, ramBytes } for the renderer, which posts { type: 'virgl', stats } every second);
// { type: 'capture', id } reads the canvas back ({ type: 'captured', id, image: { width, height,
// data } or null }); { type: 'virgl-dump', id } answers { type: 'virgl-dump', id, dump } with the
// renderer's last programs (TGSI and GLSL) for debugging, or null without the renderer.

import { Screen } from './display.js';
import { Renderer } from './virgl.js';

let screen = null;
let renderer = null;

// Every animation frame (a timer where a worker has no requestAnimationFrame).
const nextFrame = typeof requestAnimationFrame === 'function' ? requestAnimationFrame : (f) => setTimeout(f, 16);

onmessage = ({ data }) => {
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
    renderer = new Renderer({ ...data.virgl, memory: data.memory, screen: render === 'webgl' ? screen : null,
      post: (message) => postMessage(message) });
    renderer.start();
  }
  const frame = () => {
    screen.frame();
    renderer?.vsync();
    nextFrame(frame);
  };
  nextFrame(frame);
};
