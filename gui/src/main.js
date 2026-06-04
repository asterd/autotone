// autotone — direct-manipulation photo editor (Photoshop-like).
//
// Interaction model: a single ACTIVE TOOL drives the canvas. There are no Apply
// buttons — actions finalise on their own (a brush stroke commits on mouseup; a
// crop commits when you press Enter or switch tools; text commits on blur). The
// options bar at the top shows only the active tool's controls. Right panels are
// adjustments (live) + history (removable steps).
//
// Render: the Rust bridge applies steps[] in order, then the live adjust stage,
// on a proxy (preview) or full-res (export). Nothing here duplicates the bridge.

import { invoke, convertFileSrc } from "@tauri-apps/api/core";
import { open, save } from "@tauri-apps/plugin-dialog";

const IMAGE_EXTS = ["jpg","jpeg","png","tif","tiff","heic","heif","webp","bmp","dng","cr2","cr3","nef","arw","raf","orf","rw2"];
const LOOKS = ["warm","cold","film","vivid","soft","matte","punch","sepia","cinema"];
const BW_FILTERS = ["neutral","portrait","landscape","red","infrared"];
const ADJ_KEYS = ["exposure","contrast","saturation","temperature","shadows","highlights","sharpen"];
const TEXT_FONTS = [
  { label: "Bricolage", value: "Bricolage Grotesque" },
  { label: "DM Sans", value: "DM Sans" },
  { label: "IBM Plex", value: "IBM Plex Sans" },
  { label: "Mono", value: "IBM Plex Mono" },
  { label: "System", value: "system-ui" },
  { label: "Serif", value: "Georgia" },
];

let idSeq = 1;
const state = {
  src: null, fullDims: null,
  steps: [],
  objects: [],
  selectedObject: null,
  adjust: Object.fromEntries(ADJ_KEYS.map(k => [k, 0])),
  tool: "move",
  brush: { color: "#e0a14a", size: 14, opacity: 1.0 },
  eraser:{ size: 24, opacity: 1.0, stroke: "round", mode: "transparent", color: "#ffffff" },
  shape: { kind: "rect", color: "#e0a14a", size: 4, fill: false, opacity: 1.0 },
  bucket:{ color: "#e0a14a", fuzz: 18 },
  text:  { color: "#ffffff", size: 6, font: "Bricolage Grotesque" },   // size = % of image height
  recolor: { to: "#2b8cff", fuzz: 15 },
};

const $ = (id) => document.getElementById(id);
const status = (m, cls="") => { const e = $("status-msg"); e.textContent = m; e.className = cls; };

// ---------------------------------------------------------------------------
//  Engine + open
// ---------------------------------------------------------------------------
async function checkEngine() {
  const el = $("engine");
  try {
    const s = await invoke("engine_status");
    if (!s.magick) { el.textContent = "no ImageMagick"; el.className = "engine err"; return; }
    el.textContent = (s.magick_version || s.magick).replace(/^Version:\s*/, "").split(" ").slice(0,2).join(" ");
    el.className = "engine ok";
  } catch { el.textContent = "engine error"; el.className = "engine err"; }
}

async function openImage() {
  const sel = await open({ multiple: false, filters: [{ name: "Images", extensions: IMAGE_EXTS }] });
  if (!sel) return;
  const path = Array.isArray(sel) ? sel[0] : sel;
  if (!IMAGE_EXTS.includes(path.split(".").pop().toLowerCase())) return;
  state.src = path; state.steps = []; state.objects = []; state.selectedObject = null;
  for (const k of ADJ_KEYS) state.adjust[k] = 0;
  syncAdjust();
  $("empty").classList.add("hidden");
  $("frame").classList.remove("hidden");
  $("export").disabled = false;
  state.fullDims = null;
  try { const [w,h] = await invoke("full_dims", { src: path }); state.fullDims = { w, h }; $("status-dims").textContent = `${w}×${h}`; } catch {}
  setTool("move");
  await render(); renderHistory();
}

// ---------------------------------------------------------------------------
//  Steps + history
// ---------------------------------------------------------------------------
function addStep(step) { step.id = idSeq++; state.steps.push(step); render(); renderHistory(); }
function removeStep(id) { state.steps = state.steps.filter(s => s.id !== id); render(); renderHistory(); }
function selectedObject() { return state.objects.find(o => o.id === state.selectedObject) || null; }
function selectObject(id) {
  state.selectedObject = id;
  if (id && state.tool !== "move") state.tool = "move";
  document.querySelectorAll(".tool").forEach(b => b.classList.toggle("active", b.dataset.tool === state.tool));
  syncOverlayMode(true);
  clearOverlay(); showLayerOnOverlay(); renderOptions(); renderHistory();
}
function removeObject(id) {
  state.objects = state.objects.filter(o => o.id !== id);
  if (state.selectedObject === id) state.selectedObject = null;
  clearOverlay(); showLayerOnOverlay(); renderOptions(); renderHistory();
}
function updateSelectedObject(patch) {
  const obj = selectedObject(); if (!obj) return;
  Object.assign(obj, patch);
  clearOverlay(); showLayerOnOverlay(); renderHistory();
}
function deselectObject() {
  state.selectedObject = null;
  syncOverlayMode();
  clearOverlay(); showLayerOnOverlay(); renderOptions(); renderHistory();
}
function moveObjectLayer(id, dir) {
  const i = state.objects.findIndex(o => o.id === id);
  const j = i + dir;
  if (i < 0 || j < 0 || j >= state.objects.length) return;
  [state.objects[i], state.objects[j]] = [state.objects[j], state.objects[i]];
  clearOverlay(); showLayerOnOverlay(); renderHistory();
}
async function flattenLayers() {
  if (!paintDirty && !state.objects.length) return;
  state.selectedObject = null;
  if (paintDirty) await commitDrawing();
  if (state.objects.length) await commitObjects();
  clearOverlay(); showLayerOnOverlay(); renderOptions(); renderHistory();
  status("layers flattened", "ok");
}
function undo() {
  if (state.selectedObject) { removeObject(state.selectedObject); return; }
  if (paintDirty) { paintDirty = false; initPaintLayer(); clearOverlay(); showLayerOnOverlay(); renderHistory(); return; }
  if (state.objects.length) { state.objects.pop(); renderHistory(); clearOverlay(); showLayerOnOverlay(); return; }
  if (state.steps.length) { state.steps.pop(); render(); renderHistory(); }
}
function resetAll() {
  state.steps = []; state.objects = []; state.selectedObject = null;
  paintDirty = false; initPaintLayer(); clearOverlay();
  for (const k of ADJ_KEYS) state.adjust[k] = 0;
  syncAdjust(); render(); renderHistory();
}

const STEP_ICON = { crop:"Crop", rotate:"Rot", flip:"Flip", look:"Look", bw:"B&W", recolor:"Hue", layer:"Layer", erase:"Erase", fill:"Fill" };
function stepLabel(s) {
  switch (s.op) {
    case "crop": return `Crop ${Math.round(s.w)}×${Math.round(s.h)}`;
    case "rotate": return `Rotate ${s.degrees}°`;
    case "flip": return `Flip ${s.axis==="h"?"H":"V"}`;
    case "look": return s.mode;
    case "bw": return `B&W ${s.filter}`;
    case "recolor": return s.hue ? `Hue ${s.hue>0?"+":""}${s.hue}°` : "Replace colour";
    case "layer": return s.kind === "text" ? "Text" : s.kind === "objects" ? "Text / shape layer" : "Drawing";
    case "erase": return "Erase";
    case "fill": return "Fill";
    default: return s.op;
  }
}
function objectLabel(o) {
  if (o.kind === "text") return o.text.length > 22 ? `${o.text.slice(0, 22)}...` : o.text;
  return o.kind === "rect" ? "Rectangle" : o.kind === "ellipse" ? "Ellipse" : "Line";
}
function renderLayers() {
  const list = $("layers-list"); if (!list) return;
  list.innerHTML = "";
  if (!state.objects.length && !paintDirty) {
    const li = document.createElement("li"); li.className = "hist-empty"; li.textContent = "No live layers.";
    list.appendChild(li);
  }
  if (state.objects.length || paintDirty) {
    const actions = document.createElement("li"); actions.className = "hist-actions";
    const flatten = document.createElement("button"); flatten.className = "mini-btn"; flatten.textContent = "Flatten layers";
    flatten.onclick = flattenLayers;
    actions.appendChild(flatten); list.appendChild(actions);
  }
  if (paintDirty) {
    const li = document.createElement("li"); li.className = "hist-item live";
    const lab = document.createElement("span"); lab.className = "lab";
    lab.innerHTML = `<span class="ic">Draw</span>Drawing layer`;
    const x = document.createElement("button"); x.className = "hist-x"; x.textContent = "x"; x.title = "Clear drawing layer";
    x.onclick = () => { paintDirty = false; initPaintLayer(); clearOverlay(); showLayerOnOverlay(); renderHistory(); };
    li.append(lab, x); list.appendChild(li);
  }
  for (const o of state.objects) {
    const li = document.createElement("li"); li.className = "hist-item live" + (o.id === state.selectedObject ? " active" : "");
    li.onclick = () => selectObject(o.id);
    const lab = document.createElement("span"); lab.className = "lab";
    lab.innerHTML = `<span class="ic">${o.kind === "text" ? "Text" : "Shape"}</span>${objectLabel(o)}`;
    const controls = document.createElement("span"); controls.className = "hist-controls";
    const up = document.createElement("button"); up.className = "hist-x"; up.textContent = "up"; up.title = "Move layer up";
    up.onclick = (e) => { e.stopPropagation(); moveObjectLayer(o.id, 1); };
    const down = document.createElement("button"); down.className = "hist-x"; down.textContent = "down"; down.title = "Move layer down";
    down.onclick = (e) => { e.stopPropagation(); moveObjectLayer(o.id, -1); };
    const x = document.createElement("button"); x.className = "hist-x"; x.textContent = "x"; x.title = "Remove layer";
    x.onclick = (e) => { e.stopPropagation(); removeObject(o.id); };
    controls.append(up, down, x);
    li.append(lab, controls); list.appendChild(li);
  }
}
function renderHistory() {
  renderLayers();
  const list = $("history-list"); list.innerHTML = "";
  if (!state.steps.length) {
    const li = document.createElement("li"); li.className = "hist-empty"; li.textContent = "No applied edits yet.";
    list.appendChild(li);
  }
  if (state.steps.length) {
    const group = document.createElement("li"); group.className = "hist-group"; group.textContent = "Applied edits";
    list.appendChild(group);
  }
  for (const s of state.steps) {
    const li = document.createElement("li"); li.className = "hist-item";
    const lab = document.createElement("span"); lab.className = "lab";
    lab.innerHTML = `<span class="ic">${STEP_ICON[s.op] || "Step"}</span>${stepLabel(s)}`;
    const x = document.createElement("button"); x.className = "hist-x"; x.textContent = "x"; x.title = "Remove";
    x.onclick = () => removeStep(s.id);
    li.append(lab, x); list.appendChild(li);
  }
  $("undo").disabled = !state.steps.length && !state.objects.length && !paintDirty;
  $("reset").disabled = !state.steps.length && !state.objects.length && !paintDirty && !ADJ_KEYS.some(k => state.adjust[k] !== 0);
}

// ---------------------------------------------------------------------------
//  Render (debounced)
// ---------------------------------------------------------------------------
let token = 0, timer = null;
function render() { clearTimeout(timer); timer = setTimeout(doRender, 110); }
async function doRender() {
  if (!state.src) return;
  const t = ++token; status("rendering…");
  try {
    const out = await invoke("render_preview", {
      src: state.src, steps: JSON.stringify(state.steps), adjust: JSON.stringify(state.adjust),
    });
    if (t !== token) return;
    $("preview").src = convertFileSrc(out) + `?t=${Date.now()}`;
    status("");
  } catch (e) { if (t === token) status(`${e}`, "err"); }
}

// ---------------------------------------------------------------------------
//  Adjust (live, persistent)
// ---------------------------------------------------------------------------
function syncAdjust() { for (const k of ADJ_KEYS) { $(k).value = state.adjust[k]; $(`v-${k}`).textContent = state.adjust[k]; } }
function wireAdjust() {
  for (const k of ADJ_KEYS) $(k).oninput = (e) => { state.adjust[k] = parseFloat(e.target.value); $(`v-${k}`).textContent = e.target.value; render(); renderHistory(); };
  $("adjust-reset").onclick = () => { for (const k of ADJ_KEYS) state.adjust[k] = 0; syncAdjust(); render(); renderHistory(); };
}

// ---------------------------------------------------------------------------
//  Panel chips + geometry
// ---------------------------------------------------------------------------
function renderChips() {
  const lc = $("look-chips"); lc.innerHTML = "";
  for (const m of LOOKS) { const b = document.createElement("button"); b.className="chip"; b.textContent=m; b.onclick=()=>addStep({op:"look",mode:m,strength:1.0}); lc.appendChild(b); }
  const bc = $("bw-chips"); bc.innerHTML = "";
  for (const f of BW_FILTERS) { const b = document.createElement("button"); b.className="chip"; b.textContent=f; b.onclick=()=>addStep({op:"bw",filter:f}); bc.appendChild(b); }
}
function wireGeometry() {
  $("rot-cw").onclick = () => addStep({op:"rotate",degrees:90});
  $("rot-ccw").onclick = () => addStep({op:"rotate",degrees:270});
  $("flip-h").onclick = () => addStep({op:"flip",axis:"h"});
  $("flip-v").onclick = () => addStep({op:"flip",axis:"v"});
  $("hue").oninput = (e) => { $("v-hue").textContent = e.target.value; };
  // Hue commits on release (change), so dragging doesn't spawn many steps.
  $("hue").onchange = (e) => { const h = parseFloat(e.target.value); if (h) addStep({op:"recolor",hue:h}); e.target.value=0; $("v-hue").textContent="0"; };
}

// ---------------------------------------------------------------------------
//  Geometry helpers: map overlay coords <-> full-res
// ---------------------------------------------------------------------------
function imgBox() {
  const img = $("preview");
  const vw = img.clientWidth, vh = img.clientHeight;
  const d = state.fullDims || { w: vw, h: vh };
  // image fills the frame (frame is sized to the img), so box == client size.
  return { vw, vh, dw: d.w, dh: d.h, sx: d.w / vw, sy: d.h / vh };
}
function sizeOverlay() {
  const ov = $("overlay"), img = $("preview");
  ov.width = img.clientWidth; ov.height = img.clientHeight;
  ov.style.width = img.clientWidth + "px"; ov.style.height = img.clientHeight + "px";
}

// ---------------------------------------------------------------------------
//  Tools (direct manipulation)
// ---------------------------------------------------------------------------
let cropRect = null;            // live crop rect in overlay px
let paintCanvas = null, paintCtx = null;

const DRAW_TOOLS = ["brush", "eraser"];
function setTool(name) {
  // Finalise whatever the previous tool had pending.
  if (state.tool === "crop") commitCrop();
  if (state.selectedObject && name !== state.tool) state.selectedObject = null;
  state.tool = name;
  document.querySelectorAll(".tool").forEach(b => b.classList.toggle("active", b.dataset.tool === name));
  syncOverlayMode();
  sizeOverlay();
  clearOverlay(); renderObjectOverlay();
  // Start a shared drawing layer the first time we enter the draw tools.
  if (DRAW_TOOLS.includes(name) && !paintCanvas) initPaintLayer();
  renderOptions();
}
function clearOverlay() { const ov = $("overlay"); ov.getContext("2d").clearRect(0,0,ov.width,ov.height); }

function syncOverlayMode(forceMove = false) {
  const ov = $("overlay");
  const name = forceMove ? "move" : state.tool;
  const cursor = name === "move" ? " move"
               : (name === "crop" || name === "brush" || name === "eraser" || name === "shape") ? " brush"
               : name === "text" ? " text" : name === "bucket" ? " bucket" : "";
  const hasLiveLayer = state.objects.length || paintDirty;
  ov.className = "overlay" + cursor;
  ov.classList.toggle("hidden", name === "move" && !hasLiveLayer);
  ov.style.pointerEvents = name === "move" && !hasLiveLayer ? "none" : "auto";
}

// --- options bar: contextual per tool ---
function renderOptions() {
  const o = $("options"); o.innerHTML = "";
  const selected = selectedObject();
  if (selected) {
    syncOverlayMode(true);
    renderObjectOptions(o, selected);
    return;
  }
  const name = { move:"Move", crop:"Crop", brush:"Brush", eraser:"Eraser", shape:"Shape", bucket:"Fill bucket", text:"Text", recolor:"Replace colour" }[state.tool];
  o.insertAdjacentHTML("beforeend", `<span class="tool-name">${name}</span>`);
  if (state.tool === "crop") {
    o.insertAdjacentHTML("beforeend", `<span class="opt-group"><span class="opt-label">ratio</span><span class="chip-row" id="ratio-chips"></span></span><span class="hint">Drag on the image · Enter to apply · Esc to cancel</span>`);
    const ratios = ["free","1:1","4:5","3:2","16:9"];
    const rc = $("ratio-chips");
    ratios.forEach(r => { const b=document.createElement("button"); b.className="chip"; b.textContent=r; b.onclick=()=>{cropRatio=r==="free"?null:r.split(":").map(Number);}; rc.appendChild(b); });
  } else if (state.tool === "brush") {
    o.insertAdjacentHTML("beforeend", `
      <span class="opt-group"><span class="opt-label">colour</span><input type="color" id="o-bcolor" value="${state.brush.color}"></span>
      <span class="opt-group"><span class="opt-label">size</span><input type="range" id="o-bsize" min="1" max="80" value="${state.brush.size}"><em id="o-bsize-v">${state.brush.size}</em></span>
      <span class="opt-group"><span class="opt-label">opacity</span><input type="range" id="o-bop" min="5" max="100" value="${state.brush.opacity*100}"><em id="o-bop-v">${Math.round(state.brush.opacity*100)}%</em></span>
      <span class="hint">Draw on the image. Switch tools or export to commit the drawing layer.</span>`);
    $("o-bcolor").oninput = e => state.brush.color = e.target.value;
    $("o-bsize").oninput = e => { state.brush.size = +e.target.value; $("o-bsize-v").textContent = e.target.value; };
    $("o-bop").oninput = e => { state.brush.opacity = e.target.value/100; $("o-bop-v").textContent = e.target.value + "%"; };
  } else if (state.tool === "eraser") {
    const colorMode = state.eraser.mode === "color";
    o.insertAdjacentHTML("beforeend", `
      <span class="opt-group"><span class="opt-label">mode</span><span class="chip-row" id="eraser-modes"></span></span>
      ${colorMode ? `<span class="opt-group"><span class="opt-label">colour</span><input type="color" id="o-ecolor" value="${state.eraser.color}"></span>` : ""}
      <span class="opt-group"><span class="opt-label">size</span><input type="range" id="o-esize" min="4" max="120" value="${state.eraser.size}"><em id="o-esize-v">${state.eraser.size}</em></span>
      <span class="opt-group"><span class="opt-label">intensity</span><input type="range" id="o-eop" min="5" max="100" value="${state.eraser.opacity*100}"><em id="o-eop-v">${Math.round(state.eraser.opacity*100)}%</em></span>
      <span class="opt-group"><span class="opt-label">stroke</span><span class="chip-row" id="eraser-strokes"></span></span>
      <span class="hint">${colorMode ? "Paint over the image with the chosen colour." : "Erase to transparent. Non-alpha exports (JPEG) will prompt for PNG/WebP."}</span>`);
    const mc = $("eraser-modes");
    [["transparent","Transparent"],["color","Colour"]].forEach(([k,label]) => {
      const b = document.createElement("button");
      b.className = "chip" + (state.eraser.mode === k ? " active" : "");
      b.textContent = label;
      b.onclick = () => { state.eraser.mode = k; renderOptions(); };
      mc.appendChild(b);
    });
    if (colorMode) $("o-ecolor").oninput = e => state.eraser.color = e.target.value;
    $("o-esize").oninput = e => { state.eraser.size = +e.target.value; $("o-esize-v").textContent = e.target.value; };
    $("o-eop").oninput = e => { state.eraser.opacity = e.target.value/100; $("o-eop-v").textContent = e.target.value + "%"; };
    const ec = $("eraser-strokes");
    [["round","Round"],["square","Square"]].forEach(([k,label]) => {
      const b = document.createElement("button");
      b.className = "chip" + (state.eraser.stroke === k ? " active" : "");
      b.textContent = label;
      b.onclick = () => { state.eraser.stroke = k; renderOptions(); };
      ec.appendChild(b);
    });
  } else if (state.tool === "shape") {
    o.insertAdjacentHTML("beforeend", `
      <span class="opt-group"><span class="opt-label">shape</span><span class="chip-row" id="shape-kinds"></span></span>
      <span class="opt-group"><span class="opt-label">colour</span><input type="color" id="o-scolor" value="${state.shape.color}"></span>
      <span class="opt-group"><span class="opt-label">stroke</span><input type="range" id="o-ssize" min="1" max="40" value="${state.shape.size}"><em id="o-ssize-v">${state.shape.size}</em></span>
      <span class="opt-group"><label class="swatch"><input type="checkbox" id="o-sfill" ${state.shape.fill?"checked":""}> filled</label></span>
      <span class="opt-group"><span class="opt-label">opacity</span><input type="range" id="o-sop" min="5" max="100" value="${state.shape.opacity*100}"><em id="o-sop-v">${Math.round(state.shape.opacity*100)}%</em></span>
      <span class="hint">Drag to create a shape, then use Move to reposition it.</span>`);
    const kinds = [["rect","▭"],["ellipse","◯"],["line","╱"]];
    const kc = $("shape-kinds");
    kinds.forEach(([k,ic]) => { const b=document.createElement("button"); b.className="chip"+(state.shape.kind===k?" active":""); b.textContent=ic; b.title=k; b.onclick=()=>{state.shape.kind=k; renderOptions();}; kc.appendChild(b); });
    $("o-scolor").oninput = e => state.shape.color = e.target.value;
    $("o-ssize").oninput = e => { state.shape.size = +e.target.value; $("o-ssize-v").textContent = e.target.value; };
    $("o-sfill").onchange = e => state.shape.fill = e.target.checked;
    $("o-sop").oninput = e => { state.shape.opacity = e.target.value/100; $("o-sop-v").textContent = e.target.value + "%"; };
  } else if (state.tool === "bucket") {
    o.insertAdjacentHTML("beforeend", `
      <span class="opt-group"><span class="opt-label">colour</span><input type="color" id="o-fcolor" value="${state.bucket.color}"></span>
      <span class="opt-group"><span class="opt-label">tolerance</span><input type="range" id="o-ffuzz" min="0" max="60" value="${state.bucket.fuzz}"><em id="o-ffuzz-v">${state.bucket.fuzz}%</em></span>
      <span class="hint">Click an area to flood-fill it</span>`);
    $("o-fcolor").oninput = e => state.bucket.color = e.target.value;
    $("o-ffuzz").oninput = e => { state.bucket.fuzz = +e.target.value; $("o-ffuzz-v").textContent = e.target.value + "%"; };
  } else if (state.tool === "text") {
    o.insertAdjacentHTML("beforeend", `
      <span class="opt-group"><span class="opt-label">font</span><select id="o-tfont" class="mini-select"></select></span>
      <span class="opt-group"><span class="opt-label">colour</span><input type="color" id="o-tcolor" value="${state.text.color}"></span>
      <span class="opt-group"><span class="opt-label">size</span><input type="range" id="o-tsize" min="2" max="20" value="${state.text.size}"><em id="o-tsize-v">${state.text.size}%</em></span>
      <span class="hint">Click, type, then use Move to reposition the text.</span>`);
    const fs = $("o-tfont");
    TEXT_FONTS.forEach(f => {
      const opt = document.createElement("option");
      opt.value = f.value; opt.textContent = f.label; opt.selected = state.text.font === f.value;
      fs.appendChild(opt);
    });
    $("o-tfont").onchange = e => state.text.font = e.target.value;
    $("o-tcolor").oninput = e => state.text.color = e.target.value;
    $("o-tsize").oninput = e => { state.text.size = +e.target.value; $("o-tsize-v").textContent = e.target.value + "%"; };
  } else if (state.tool === "recolor") {
    o.insertAdjacentHTML("beforeend", `
      <span class="opt-group"><span class="opt-label">replace with</span><input type="color" id="o-rto" value="${state.recolor.to}"></span>
      <span class="opt-group"><span class="opt-label">tolerance</span><input type="range" id="o-rfuzz" min="0" max="60" value="${state.recolor.fuzz}"><em id="o-rfuzz-v">${state.recolor.fuzz}%</em></span>
      <span class="hint">Click a colour on the image to replace it</span>`);
    $("o-rto").oninput = e => state.recolor.to = e.target.value;
    $("o-rfuzz").oninput = e => { state.recolor.fuzz = +e.target.value; $("o-rfuzz-v").textContent = e.target.value + "%"; };
  } else {
    if (paintDirty || state.objects.length) {
      o.insertAdjacentHTML("beforeend", `<button class="mini-btn" id="move-flatten">Flatten layers</button>`);
      $("move-flatten").onclick = flattenLayers;
    }
    o.insertAdjacentHTML("beforeend", `<span class="hint">Drag text and shape layers on the canvas. Press Delete to remove the selected layer.</span>`);
  }
}

function renderObjectOptions(o, obj) {
  o.insertAdjacentHTML("beforeend", `<span class="tool-name">${objectLabel(obj)}</span>`);
  if (obj.kind === "text") {
    o.insertAdjacentHTML("beforeend", `
      <span class="opt-group"><span class="opt-label">text</span><input class="inline-text" id="obj-text" type="text" value="${escapeAttr(obj.text)}"></span>
      <span class="opt-group"><span class="opt-label">font</span><select id="obj-font" class="mini-select"></select></span>
      <span class="opt-group"><span class="opt-label">colour</span><input type="color" id="obj-color" value="${obj.color}"></span>
      <span class="opt-group"><span class="opt-label">size</span><input type="range" id="obj-size" min="2" max="24" value="${obj.size}"><em id="obj-size-v">${obj.size}%</em></span>
      <span class="opt-group"><span class="opt-label">opacity</span><input type="range" id="obj-opacity" min="5" max="100" value="${Math.round((obj.opacity ?? 1)*100)}"><em id="obj-opacity-v">${Math.round((obj.opacity ?? 1)*100)}%</em></span>
      <button class="mini-btn" id="obj-edit">Edit</button>
      <button class="mini-btn danger" id="obj-delete">Delete</button>`);
    const fs = $("obj-font");
    TEXT_FONTS.forEach(f => {
      const opt = document.createElement("option");
      opt.value = f.value; opt.textContent = f.label; opt.selected = (obj.font || state.text.font) === f.value;
      fs.appendChild(opt);
    });
    $("obj-text").oninput = e => updateSelectedObject({ text: e.target.value });
    $("obj-font").onchange = e => updateSelectedObject({ font: e.target.value });
    $("obj-color").oninput = e => updateSelectedObject({ color: e.target.value });
    $("obj-size").oninput = e => { updateSelectedObject({ size:+e.target.value }); $("obj-size-v").textContent = e.target.value + "%"; };
    $("obj-opacity").oninput = e => { updateSelectedObject({ opacity:e.target.value/100 }); $("obj-opacity-v").textContent = e.target.value + "%"; };
    $("obj-edit").onclick = () => editTextObject(obj);
    $("obj-delete").onclick = () => removeObject(obj.id);
  } else {
    o.insertAdjacentHTML("beforeend", `
      <span class="opt-group"><span class="opt-label">shape</span><span class="chip-row" id="obj-shape-kinds"></span></span>
      <span class="opt-group"><span class="opt-label">colour</span><input type="color" id="obj-color" value="${obj.color}"></span>
      <span class="opt-group"><span class="opt-label">stroke</span><input type="range" id="obj-size" min="1" max="40" value="${obj.size}"><em id="obj-size-v">${obj.size}</em></span>
      <span class="opt-group"><label class="swatch"><input type="checkbox" id="obj-fill" ${obj.fill ? "checked" : ""}> filled</label></span>
      <span class="opt-group"><span class="opt-label">opacity</span><input type="range" id="obj-opacity" min="5" max="100" value="${Math.round((obj.opacity ?? 1)*100)}"><em id="obj-opacity-v">${Math.round((obj.opacity ?? 1)*100)}%</em></span>
      <button class="mini-btn danger" id="obj-delete">Delete</button>`);
    const kinds = [["rect","Rect"],["ellipse","Oval"],["line","Line"]];
    const kc = $("obj-shape-kinds");
    kinds.forEach(([k,label]) => {
      const b = document.createElement("button");
      b.className = "chip" + (obj.kind === k ? " active" : "");
      b.textContent = label;
      b.onclick = () => { updateSelectedObject({ kind:k }); renderOptions(); };
      kc.appendChild(b);
    });
    $("obj-color").oninput = e => updateSelectedObject({ color: e.target.value });
    $("obj-size").oninput = e => { updateSelectedObject({ size:+e.target.value }); $("obj-size-v").textContent = e.target.value; };
    $("obj-fill").onchange = e => updateSelectedObject({ fill:e.target.checked });
    $("obj-opacity").oninput = e => { updateSelectedObject({ opacity:e.target.value/100 }); $("obj-opacity-v").textContent = e.target.value + "%"; };
    $("obj-delete").onclick = () => removeObject(obj.id);
  }
  if (paintDirty || state.objects.length) {
    o.insertAdjacentHTML("beforeend", `<button class="mini-btn" id="obj-flatten">Flatten layers</button>`);
    $("obj-flatten").onclick = flattenLayers;
  }
  o.insertAdjacentHTML("beforeend", `<span class="hint">Drag on canvas or edit properties here. Double-click text to edit inline.</span>`);
}

function escapeAttr(value) {
  return `${value}`.replaceAll("&", "&amp;").replaceAll('"', "&quot;").replaceAll("<", "&lt;");
}

// --- CROP ---
let cropRatio = null;
function drawCrop() {
  const ov = $("overlay"), c = ov.getContext("2d");
  c.clearRect(0,0,ov.width,ov.height);
  if (!cropRect) return;
  c.fillStyle = "rgba(0,0,0,.5)"; c.fillRect(0,0,ov.width,ov.height);
  const { x,y,w,h } = cropRect; c.clearRect(x,y,w,h);
  c.strokeStyle = "#e0a14a"; c.lineWidth = 1.5; c.strokeRect(x+.5,y+.5,w,h);
  // thirds
  c.strokeStyle = "rgba(224,161,74,.35)"; c.lineWidth = 1;
  for (let i=1;i<3;i++){ c.beginPath(); c.moveTo(x+w*i/3,y); c.lineTo(x+w*i/3,y+h); c.moveTo(x,y+h*i/3); c.lineTo(x+w,y+h*i/3); c.stroke(); }
}
function commitCrop() {
  if (cropRect && cropRect.w > 6 && cropRect.h > 6) {
    const b = imgBox();
    addStep({ op:"crop", x: cropRect.x*b.sx, y: cropRect.y*b.sy, w: cropRect.w*b.sx, h: cropRect.h*b.sy });
  }
  cropRect = null; clearOverlay();
}

// --- BRUSH ---
function initPaintLayer() {
  const d = state.fullDims; if (!d) return;
  paintCanvas = document.createElement("canvas");
  paintCanvas.width = d.w; paintCanvas.height = d.h;
  paintCtx = paintCanvas.getContext("2d");
}

// --- LIVE OBJECT LAYERS (text + shapes, movable before commit) ---
function objectBounds(o, ctx = null) {
  if (o.kind === "text") {
    const fontPx = Math.max(11, (o.size / 100) * imgBox().vh);
    const c = ctx || $("overlay").getContext("2d");
    c.save();
    c.font = fontCss(o, fontPx);
    const width = Math.max(40, c.measureText(o.text).width);
    c.restore();
    return { x: o.x, y: o.y - fontPx * 0.2, w: width + 8, h: fontPx * 1.18 };
  }
  return {
    x: Math.min(o.x1, o.x2),
    y: Math.min(o.y1, o.y2),
    w: Math.abs(o.x2 - o.x1),
    h: Math.abs(o.y2 - o.y1),
  };
}

function hitObject(x, y) {
  for (let i = state.objects.length - 1; i >= 0; i--) {
    const o = state.objects[i];
    const b = objectBounds(o);
    const pad = Math.max(6, o.size || 0);
    if (x >= b.x - pad && x <= b.x + b.w + pad && y >= b.y - pad && y <= b.y + b.h + pad) return o;
  }
  return null;
}

function renderObjectOverlay() {
  const ov = $("overlay"); if (!ov.width || !ov.height) return;
  const c = ov.getContext("2d");
  c.save();
  for (const o of state.objects) {
    c.globalAlpha = o.opacity ?? 1;
    c.strokeStyle = o.color;
    c.fillStyle = o.color;
    c.lineWidth = o.size || 2;
    c.lineCap = "round";
    if (o.kind === "text") {
      const fontPx = Math.max(11, (o.size / 100) * ov.height);
      c.font = fontCss(o, fontPx);
      c.textBaseline = "top";
      c.fillText(o.text, o.x, o.y);
    } else {
      drawObjectShape(c, o);
    }
    c.globalAlpha = 1;
    if (o.id === state.selectedObject) {
      const b = objectBounds(o, c);
      c.setLineDash([5, 4]);
      c.strokeStyle = "rgba(56,189,248,.95)";
      c.lineWidth = 1.5;
      c.strokeRect(b.x - 5, b.y - 5, b.w + 10, b.h + 10);
      c.setLineDash([]);
    }
  }
  c.restore();
  const hasLiveLayer = state.objects.length || paintDirty;
  ov.classList.toggle("hidden", state.tool === "move" && !hasLiveLayer);
  ov.style.pointerEvents = state.tool === "move" && !hasLiveLayer ? "none" : "auto";
}

function drawObjectShape(c, o) {
  c.beginPath();
  if (o.kind === "rect") {
    c.rect(Math.min(o.x1, o.x2), Math.min(o.y1, o.y2), Math.abs(o.x2 - o.x1), Math.abs(o.y2 - o.y1));
  } else if (o.kind === "ellipse") {
    c.ellipse((o.x1 + o.x2) / 2, (o.y1 + o.y2) / 2, Math.abs(o.x2 - o.x1) / 2, Math.abs(o.y2 - o.y1) / 2, 0, 0, Math.PI * 2);
  } else {
    c.moveTo(o.x1, o.y1); c.lineTo(o.x2, o.y2);
  }
  if (o.fill && o.kind !== "line") c.fill(); else c.stroke();
}

function moveObject(o, dx, dy) {
  if (o.kind === "text") {
    o.x += dx; o.y += dy;
  } else {
    o.x1 += dx; o.y1 += dy; o.x2 += dx; o.y2 += dy;
  }
}

async function commitObjects() {
  if (!state.objects.length || !state.fullDims) return;
  const objects = [...state.objects];
  const d = state.fullDims;
  const layer = document.createElement("canvas");
  layer.width = d.w; layer.height = d.h;
  const c = layer.getContext("2d");
  const b = imgBox();
  for (const o of objects) {
    c.save();
    c.scale(b.sx, b.sy);
    c.globalAlpha = o.opacity ?? 1;
    c.strokeStyle = o.color;
    c.fillStyle = o.color;
    c.lineWidth = o.kind === "text" ? 1 : o.size;
    c.lineCap = "round";
    if (o.kind === "text") {
      const fontPx = Math.round((o.size / 100) * b.vh);
      c.font = fontCss(o, fontPx);
      c.textBaseline = "top";
      c.fillText(o.text, o.x, o.y);
    } else {
      drawObjectShape(c, o);
    }
    c.restore();
  }
  try {
    const path = await invoke("save_layer", { src: state.src, id: `o${idSeq}`, dataUrl: layer.toDataURL("image/png") });
    state.objects = []; state.selectedObject = null; clearOverlay();
    addStep({ op:"layer", kind:"objects", path, layer_w:d.w, layer_h:d.h, opacity:1.0 });
  } catch (e) { status(`${e}`, "err"); }
}

function fontCss(o, px) {
  const family = o.font || state.text.font;
  const quoted = family.includes(" ") ? `"${family}"` : family;
  return `700 ${px}px ${quoted}, sans-serif`;
}

// --- overlay pointer handling per tool ---
let shapeStart = null;          // {x,y} for shape drag
let cropMode = null;            // 'draw' | 'move' while dragging crop
function setupOverlay() {
  const ov = $("overlay");
  let sx=0, sy=0, dragging=false, moveOff=null, objectDrag=null, lastX=0, lastY=0;

  function inCrop(x, y) {
    return cropRect && x >= cropRect.x && x <= cropRect.x+cropRect.w && y >= cropRect.y && y <= cropRect.y+cropRect.h;
  }

  ov.addEventListener("mousedown", (e) => {
    const r = ov.getBoundingClientRect(); sx = e.clientX-r.left; sy = e.clientY-r.top; lastX = sx; lastY = sy; dragging = true;
    if (state.selectedObject && state.tool !== "crop") {
      objectDrag = hitObject(sx, sy);
      if (!objectDrag) { dragging = false; deselectObject(); return; }
      state.selectedObject = objectDrag.id;
      clearOverlay(); renderObjectOverlay(); renderOptions(); renderHistory();
      return;
    }
    if (state.tool === "crop") {
      if (inCrop(sx, sy)) { cropMode = "move"; moveOff = { dx: sx - cropRect.x, dy: sy - cropRect.y }; }
      else { cropMode = "draw"; }
    } else if (state.tool === "move") {
      objectDrag = hitObject(sx, sy);
      if (!objectDrag) { dragging = false; deselectObject(); return; }
      state.selectedObject = objectDrag.id;
      clearOverlay(); renderObjectOverlay(); renderOptions(); renderHistory();
    } else if (state.tool === "brush" || state.tool === "eraser") {
      strokePts = [{x:sx, y:sy}];
    } else if (state.tool === "shape") {
      shapeStart = { x: sx, y: sy };
    } else if (state.tool === "text") {
      placeTextInput(sx, sy); dragging = false;
    } else if (state.tool === "recolor") {
      pickAndReplace(sx, sy); dragging = false;
    } else if (state.tool === "bucket") {
      const b = imgBox(); addStep({ op:"fill", x: sx*b.sx, y: sy*b.sy, color: state.bucket.color, fuzz: state.bucket.fuzz }); dragging = false;
    }
  });

  ov.addEventListener("dblclick", (e) => {
    const r = ov.getBoundingClientRect();
    const obj = hitObject(e.clientX - r.left, e.clientY - r.top);
    if (!obj) return;
    selectObject(obj.id);
    if (obj.kind === "text") editTextObject(obj);
  });

  ov.addEventListener("mousemove", (e) => {
    if (!dragging) return;
    const r = ov.getBoundingClientRect(); const cx = e.clientX-r.left, cy = e.clientY-r.top;
    if (state.tool === "crop") {
      if (cropMode === "move") {
        cropRect.x = Math.max(0, Math.min(ov.width - cropRect.w, cx - moveOff.dx));
        cropRect.y = Math.max(0, Math.min(ov.height - cropRect.h, cy - moveOff.dy));
      } else {
        let w = cx-sx, h = cy-sy;
        if (cropRatio) { const ar = cropRatio[0]/cropRatio[1]; if (Math.abs(w) > Math.abs(h)*ar) h = Math.sign(h||1)*Math.abs(w)/ar; else w = Math.sign(w||1)*Math.abs(h)*ar; }
        cropRect = { x: Math.min(sx,sx+w), y: Math.min(sy,sy+h), w: Math.abs(w), h: Math.abs(h) };
      }
      drawCrop();
    } else if (objectDrag) {
      moveObject(objectDrag, cx - lastX, cy - lastY);
      lastX = cx; lastY = cy;
      clearOverlay(); renderObjectOverlay();
    } else if (state.tool === "brush" || state.tool === "eraser") {
      strokePts.push({x:cx,y:cy}); drawLiveStroke();
    } else if (state.tool === "shape" && shapeStart) {
      drawLiveShape(shapeStart, {x:cx,y:cy});
    }
  });

  ov.addEventListener("mouseup", (e) => {
    dragging = false;
    if ((state.tool === "brush" || state.tool === "eraser") && strokePts.length) {
      if (state.tool === "eraser") commitEraseStroke();
      else { bakeStrokeToLayer(); paintDirty = true; showLayerOnOverlay(); renderHistory(); }
      strokePts = [];
    } else if (state.tool === "shape" && shapeStart) {
      const r = ov.getBoundingClientRect();
      const p = { x: e.clientX-r.left, y: e.clientY-r.top };
      if (Math.abs(p.x - shapeStart.x) > 2 || Math.abs(p.y - shapeStart.y) > 2) {
        const obj = {
          id: idSeq++,
          kind: state.shape.kind,
          x1: shapeStart.x,
          y1: shapeStart.y,
          x2: p.x,
          y2: p.y,
          color: state.shape.color,
          size: state.shape.size,
          fill: state.shape.fill,
          opacity: state.shape.opacity,
        };
        state.objects.push(obj);
        state.selectedObject = obj.id;
      }
      shapeStart = null; clearOverlay(); showLayerOnOverlay(); renderOptions(); renderHistory();
    } else { strokePts = []; }
    cropMode = null; objectDrag = null;
  });

  window.addEventListener("keydown", (e) => {
    if (e.target.tagName === "INPUT") return;
    if (state.selectedObject && e.key === "Escape") { deselectObject(); return; }
    if (state.tool === "crop") { if (e.key === "Enter") commitCrop(); if (e.key === "Escape") { cropRect=null; clearOverlay(); } }
    if ((e.key === "Delete" || e.key === "Backspace") && state.selectedObject) {
      removeObject(state.selectedObject);
    }
  });
}

// Shared drawing-session buffers. Brush and eraser paint onto paintCanvas
// (full-res); the overlay mirrors it (scaled) so you see the work in progress.
let strokePts = [];
let paintDirty = false;          // anything drawn since last commit?

// Mirror the full-res paint layer onto the overlay (scaled down), plus the live
// stroke being drawn. Lets you see the whole drawing session, not just one stroke.
function showLayerOnOverlay() {
  const ov = $("overlay"), c = ov.getContext("2d");
  c.clearRect(0,0,ov.width,ov.height);
  if (paintCanvas) c.drawImage(paintCanvas, 0, 0, ov.width, ov.height);
  renderObjectOverlay();
}
function drawLiveStroke() {
  const ov = $("overlay"), c = ov.getContext("2d");
  if (state.tool === "eraser") {
    // True-to-result preview: mirror the current image + paint layer onto the
    // overlay, then cut the stroke straight out of it. In transparent mode the
    // checkerboard behind the frame shows through (like Photoshop); in colour
    // mode we paint the chosen colour instead. No grey "brush" smear.
    const c2 = mirrorImageToOverlay();
    if (!c2) return;
    if (paintCanvas) c2.drawImage(paintCanvas, 0, 0, ov.width, ov.height);
    c2.save();
    c2.lineCap = state.eraser.stroke === "square" ? "square" : "round";
    c2.lineJoin = "round";
    c2.lineWidth = state.eraser.size;
    if (state.eraser.mode === "color") {
      c2.globalCompositeOperation = "source-over";
      c2.globalAlpha = state.eraser.opacity;
      c2.strokeStyle = state.eraser.color;
    } else {
      c2.globalCompositeOperation = "destination-out";
      c2.globalAlpha = state.eraser.opacity;
      c2.strokeStyle = "#000";
    }
    drawStrokePath(c2, strokePts, 1, 1);
    c2.restore();
    c.clearRect(0, 0, ov.width, ov.height);
    c.drawImage(eraseMirror, 0, 0);
    renderObjectOverlay();
    drawEraserCursor(c, strokePts[strokePts.length - 1]);
    return;
  } else {
    showLayerOnOverlay();
    c.strokeStyle = state.brush.color; c.globalAlpha = state.brush.opacity; c.lineWidth = state.brush.size;
    c.lineCap = "round";
  }
  c.lineJoin = "round";
  drawStrokePath(c, strokePts, 1, 1);
  c.globalAlpha = 1;
}
function bakeStrokeToLayer() {
  const b = imgBox();
  paintCtx.save();
  paintCtx.lineCap = state.tool === "eraser" && state.eraser.stroke === "square" ? "square" : "round";
  paintCtx.lineJoin = "round";
  if (state.tool === "eraser") {
    paintCtx.globalCompositeOperation = "destination-out";
    paintCtx.globalAlpha = state.eraser.opacity;
    paintCtx.lineWidth = state.eraser.size * b.sx;
    paintCtx.strokeStyle = "rgba(0,0,0,1)";
  } else {
    paintCtx.globalAlpha = state.brush.opacity;
    paintCtx.lineWidth = state.brush.size * b.sx;
    paintCtx.strokeStyle = state.brush.color;
  }
  drawStrokePath(paintCtx, strokePts, b.sx, b.sy);
  paintCtx.restore();
}

async function commitEraseStroke() {
  if (!state.fullDims || !strokePts.length) return;
  const pts = [...strokePts];
  if (paintDirty) await commitDrawing();
  if (state.objects.length) await commitObjects();
  const d = state.fullDims;
  const b = imgBox();
  // The stroke is rasterised full-res. Transparent mode: black stroke used as a
  // DstOut alpha mask. Colour mode: the chosen colour, composited as a layer.
  const colorMode = state.eraser.mode === "color";
  const mask = document.createElement("canvas");
  mask.width = d.w; mask.height = d.h;
  const c = mask.getContext("2d");
  c.clearRect(0, 0, mask.width, mask.height);
  c.save();
  c.globalAlpha = state.eraser.opacity;
  c.strokeStyle = colorMode ? state.eraser.color : "#000";
  c.lineWidth = state.eraser.size * b.sx;
  c.lineCap = state.eraser.stroke === "square" ? "square" : "round";
  c.lineJoin = "round";
  drawStrokePath(c, pts, b.sx, b.sy);
  c.restore();
  try {
    const path = await invoke("save_layer", { src: state.src, id: `e${idSeq}`, dataUrl: mask.toDataURL("image/png") });
    addStep(colorMode
      ? { op:"layer", kind:"draw", path, layer_w:d.w, layer_h:d.h, opacity:1.0 }
      : { op:"erase", path, layer_w:d.w, layer_h:d.h, opacity:1.0 });
    clearOverlay(); showLayerOnOverlay();
  } catch (e) { status(`${e}`, "err"); }
}

// Offscreen mirror of the displayed image, used so the eraser can cut a live
// preview straight out of the pixels (revealing the checkerboard) instead of
// smearing a fake stroke colour on top.
let eraseMirror = null, eraseMirrorCtx = null;
function mirrorImageToOverlay() {
  const ov = $("overlay"), img = $("preview");
  if (!ov.width || !ov.height || !img.complete || !img.naturalWidth) return null;
  if (!eraseMirror) { eraseMirror = document.createElement("canvas"); eraseMirrorCtx = eraseMirror.getContext("2d"); }
  if (eraseMirror.width !== ov.width || eraseMirror.height !== ov.height) {
    eraseMirror.width = ov.width; eraseMirror.height = ov.height;
  }
  eraseMirrorCtx.clearRect(0, 0, ov.width, ov.height);
  try { eraseMirrorCtx.drawImage(img, 0, 0, ov.width, ov.height); } catch { return null; }
  return eraseMirrorCtx;
}
// Photoshop-style ring showing the eraser footprint so size is always visible.
function drawEraserCursor(c, p) {
  if (!p) return;
  const r = Math.max(2, state.eraser.size / 2);
  c.save();
  c.lineWidth = 1;
  c.strokeStyle = "rgba(0,0,0,.8)";
  c.beginPath(); c.arc(p.x, p.y, r, 0, Math.PI * 2); c.stroke();
  c.strokeStyle = "rgba(255,255,255,.9)";
  c.beginPath(); c.arc(p.x, p.y, r - 1, 0, Math.PI * 2); c.stroke();
  c.restore();
}

function drawStrokePath(ctx, pts, sx, sy) {
  if (!pts.length) return;
  ctx.beginPath();
  pts.forEach((p, i) => {
    const x = p.x * sx, y = p.y * sy;
    i ? ctx.lineTo(x, y) : ctx.moveTo(x, y);
  });
  ctx.stroke();
}

// --- SHAPES ---
function drawLiveShape(a, p) {
  showLayerOnOverlay();
  const ov = $("overlay"), c = ov.getContext("2d");
  c.globalAlpha = state.shape.opacity;
  c.strokeStyle = state.shape.color; c.fillStyle = state.shape.color; c.lineWidth = state.shape.size;
  shapePath(c, a, p);
  if (state.shape.fill && state.shape.kind !== "line") c.fill(); else c.stroke();
  c.globalAlpha = 1;
}
function shapePath(c, a, p) {
  c.beginPath();
  if (state.shape.kind === "rect") {
    c.rect(Math.min(a.x,p.x), Math.min(a.y,p.y), Math.abs(p.x-a.x), Math.abs(p.y-a.y));
  } else if (state.shape.kind === "ellipse") {
    c.ellipse((a.x+p.x)/2, (a.y+p.y)/2, Math.abs(p.x-a.x)/2, Math.abs(p.y-a.y)/2, 0, 0, Math.PI*2);
  } else { // line
    c.moveTo(a.x, a.y); c.lineTo(p.x, p.y);
  }
}

// Commit the shared drawing layer as ONE history step, then start a fresh layer.
async function commitDrawing() {
  if (!paintCanvas || !paintDirty) { paintDirty = false; return; }
  const dataUrl = paintCanvas.toDataURL("image/png");
  try {
    const path = await invoke("save_layer", { src: state.src, id: `d${idSeq}`, dataUrl });
    paintDirty = false; initPaintLayer(); clearOverlay();
    addStep({ op:"layer", kind:"draw", path, layer_w: state.fullDims.w, layer_h: state.fullDims.h, opacity: 1.0 });
  } catch (e) { status(`${e}`, "err"); }
}

// --- TEXT (inline input on canvas) ---
// The previous version was eaten by the overlay: the canvas sat above the input
// and stole focus/clicks, so the field blurred instantly and nothing was typed.
// Fix: while editing, turn the overlay's pointer events OFF and raise the input
// above it, so the field genuinely receives keystrokes.
function placeTextInput(x, y) {
  const frame = $("frame"), ov = $("overlay");
  ov.style.pointerEvents = "none";              // let the input receive events
  const inp = document.createElement("input");
  inp.className = "text-input"; inp.type = "text"; inp.placeholder = "type…";
  inp.style.zIndex = "10";
  const fontPx = Math.max(11, (state.text.size/100) * $("preview").clientHeight);
  inp.style.left = x + "px"; inp.style.top = (y - fontPx*0.2) + "px";
  inp.style.color = state.text.color; inp.style.fontSize = fontPx + "px"; inp.style.fontFamily = state.text.font;
  frame.appendChild(inp);
  // focus on the next frame so the click that created it doesn't blur it.
  requestAnimationFrame(() => inp.focus());
  let done = false;
  const finish = async () => {
    if (done) return; done = true;
    const txt = inp.value.trim(); inp.remove();
    ov.style.pointerEvents = state.tool === "move" ? "none" : "auto";
    if (!txt || !state.fullDims) return;
    const obj = { id: idSeq++, kind:"text", text:txt, x, y, color:state.text.color, size:state.text.size, font:state.text.font, opacity:1.0 };
    state.objects.push(obj);
    state.selectedObject = obj.id;
    clearOverlay(); renderObjectOverlay(); renderOptions(); renderHistory();
  };
  inp.addEventListener("blur", finish);
  inp.addEventListener("keydown", (e)=>{ e.stopPropagation(); if(e.key==="Enter"){ e.preventDefault(); finish(); } if(e.key==="Escape"){ inp.value=""; finish(); } });
}

function editTextObject(obj) {
  const frame = $("frame"), ov = $("overlay");
  ov.style.pointerEvents = "none";
  const inp = document.createElement("input");
  inp.className = "text-input"; inp.type = "text"; inp.value = obj.text;
  inp.style.zIndex = "10";
  const fontPx = Math.max(11, (obj.size / 100) * $("preview").clientHeight);
  inp.style.left = obj.x + "px";
  inp.style.top = (obj.y - fontPx * 0.2) + "px";
  inp.style.color = obj.color;
  inp.style.fontSize = fontPx + "px";
  inp.style.fontFamily = obj.font || state.text.font;
  frame.appendChild(inp);
  clearOverlay(); showLayerOnOverlay();
  requestAnimationFrame(() => { inp.focus(); inp.select(); });
  let done = false;
  const finish = () => {
    if (done) return; done = true;
    const txt = inp.value.trim();
    inp.remove();
    ov.style.pointerEvents = state.tool === "move" && !state.objects.length ? "none" : "auto";
    if (txt) obj.text = txt;
    clearOverlay(); showLayerOnOverlay(); renderOptions(); renderHistory();
  };
  inp.addEventListener("blur", finish);
  inp.addEventListener("keydown", (e) => {
    e.stopPropagation();
    if (e.key === "Enter") { e.preventDefault(); finish(); }
    if (e.key === "Escape") { e.preventDefault(); finish(); }
  });
}

// --- RECOLOR (eyedropper → replace) ---
function pickAndReplace(x, y) {
  // Sample the colour under the cursor from the displayed preview.
  const img = $("preview");
  const c = document.createElement("canvas"); c.width = img.clientWidth; c.height = img.clientHeight;
  c.getContext("2d").drawImage(img, 0, 0, c.width, c.height);
  const [r,g,b] = c.getContext("2d").getImageData(x, y, 1, 1).data;
  const hex = "#" + [r,g,b].map(v=>v.toString(16).padStart(2,"0")).join("");
  addStep({ op:"recolor", from: hex, to: state.recolor.to, fuzz: state.recolor.fuzz });
}

// ---------------------------------------------------------------------------
//  Export
// ---------------------------------------------------------------------------
// Formats that can hold an alpha channel — i.e. real transparency survives.
const ALPHA_FORMATS = ["png", "webp", "tif", "tiff", "gif"];
async function doExport() {
  if (!state.src) return;
  if (paintDirty) await commitDrawing();   // flush an in-progress drawing first
  await commitObjects();                   // flush movable text/shape layers
  const srcExt = state.src.split(".").pop().toLowerCase();
  let ext = srcExt === "heic" ? "jpg" : srcExt;
  // If anything was erased to transparent but the target can't hold alpha,
  // those pixels would be flattened to a solid colour on save. Offer PNG instead.
  const hasTransparency = state.steps.some(s => s.op === "erase");
  if (hasTransparency && !ALPHA_FORMATS.includes(ext)) {
    const keepAlpha = window.confirm(
      `This image has erased (transparent) areas, but .${ext} can't store transparency — ` +
      `they would be filled with a solid colour.\n\nExport as PNG instead to keep the transparency?`
    );
    if (keepAlpha) ext = "png";
  }
  const dest = await save({ defaultPath: `edited.${ext}` });
  if (!dest) return;
  status("exporting full resolution…");
  try {
    const res = await invoke("export_image", { src: state.src, steps: JSON.stringify(state.steps), adjust: JSON.stringify(state.adjust), outPath: dest });
    status(res.ok ? `✓ exported → ${res.path}` : `✗ ${res.log}`, res.ok ? "ok" : "err");
  } catch (e) { status(`${e}`, "err"); }
}

// ---------------------------------------------------------------------------
//  Themes (dark / light / custom)
// ---------------------------------------------------------------------------
function setupThemes() {
  const sel = $("theme"), accent = $("theme-accent"), root = document.documentElement;
  const applyAccent = (hex) => {
    root.style.setProperty("--accent", hex);
    // a slightly lighter hover tint
    root.style.setProperty("--accent-2", hex);
  };
  const apply = (t) => {
    if (t === "custom") {
      root.setAttribute("data-theme", "dark");   // custom builds on the dark base
      accent.classList.remove("hidden");
      applyAccent(accent.value);
    } else {
      root.setAttribute("data-theme", t);
      accent.classList.add("hidden");
      root.style.removeProperty("--accent");
      root.style.removeProperty("--accent-2");
    }
    localStorage.setItem("autotone-theme", t);
    localStorage.setItem("autotone-accent", accent.value);
  };
  sel.onchange = () => apply(sel.value);
  accent.oninput = () => applyAccent(accent.value);
  // restore
  const savedTheme = localStorage.getItem("autotone-theme") || "dark";
  const savedAccent = localStorage.getItem("autotone-accent"); if (savedAccent) accent.value = savedAccent;
  sel.value = savedTheme; apply(savedTheme);
}

// ---------------------------------------------------------------------------
//  Init
// ---------------------------------------------------------------------------
function init() {
  checkEngine(); renderChips(); wireAdjust(); wireGeometry(); setupOverlay(); renderOptions();
  $("open").onclick = openImage; $("open-2").onclick = openImage;
  $("undo").onclick = undo; $("reset").onclick = resetAll; $("export").onclick = doExport;
  document.querySelectorAll(".tool").forEach(b => b.onclick = () => setTool(b.dataset.tool));
  $("preview").addEventListener("load", () => { sizeOverlay(); clearOverlay(); showLayerOnOverlay(); });
  setupThemes();

  window.addEventListener("keydown", (e) => {
    if (e.target.tagName === "INPUT") return;
    if ((e.metaKey||e.ctrlKey) && e.key.toLowerCase()==="z") { e.preventDefault(); undo(); return; }
    const map = { v:"move", c:"crop", b:"brush", e:"eraser", s:"shape", g:"bucket", t:"text", r:"recolor" };
    if (map[e.key.toLowerCase()]) setTool(map[e.key.toLowerCase()]);
  });
}
init();
