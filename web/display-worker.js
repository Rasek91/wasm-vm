// The display's own worker (display.js, #display=...&render=webgl|offscreen): puts the guest's
// frames on the page's canvas, handed over as an OffscreenCanvas, so the page's main thread does
// no copying or uploading. Every animation frame of this worker the Screen takes the damage from
// the shared memory and draws it (WebGL 2: texSubImage2D of the damaged rectangle straight from
// the memory; else a 2D context). It only reads the memory.
//
// Messages: { memory, address, canvas, render, counts } starts it (answered with { type:
// 'started', render }: 'webgl', or 'offscreen' if WebGL 2 failed); { type: 'capture', id } reads
// the canvas back ({ type: 'captured', id, image: { width, height, data } or null }).

import { Screen } from './display.js';

let screen = null;

// Every animation frame (a timer where a worker has no requestAnimationFrame).
const nextFrame = typeof requestAnimationFrame === 'function' ? requestAnimationFrame : (f) => setTimeout(f, 16);

onmessage = ({ data }) => {
  if (data.type === 'capture') {
    const image = screen?.capture() ?? null;
    postMessage({ type: 'captured', id: data.id, image }, image ? [image.data.buffer] : []);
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
  const frame = () => {
    screen.frame();
    nextFrame(frame);
  };
  nextFrame(frame);
};
