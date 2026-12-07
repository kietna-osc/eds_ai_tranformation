/* Line-crop variants for the OCR variant vote (ocrVariantVote.js).
   Port of experiments/variant_vote steps 1 and 4 (Pillow/numpy) to raw pixel buffers:
   the photo is decoded once with sharp (EXIF orientation applied, like Pillow's exif_transpose),
   each weak line is cropped (line box + 20 px, each side at least 50 px, inside the image) and
   turned into the voting variants. Every variant keeps the crop's size and position, so DI's
   word boxes map back to the photo by adding the crop corner.

   Images here are { data: Uint8Array, width, height, channels } with channels 3 (RGB) or 1 (gray). */

const PAD = 20, MIN_SIDE = 50, BW_THRESHOLD = 120;

async function decode(buffer) {
  const sharp = require('sharp');
  const { data, info } = await sharp(buffer, { limitInputPixels: 100e6 }).rotate().removeAlpha().toColourspace('srgb')
    .raw().toBuffer({ resolveWithObject: true });
  return { data: new Uint8Array(data.buffer, data.byteOffset, data.length), width: info.width, height: info.height, channels: info.channels };
}

async function encodePng(img) {
  const sharp = require('sharp');
  return sharp(Buffer.from(img.data.buffer, img.data.byteOffset, img.data.length),
    { raw: { width: img.width, height: img.height, channels: img.channels } }).png({ compressionLevel: 6 }).toBuffer();
}

/** Crop box [x0, y0, x1, y1] for a DI line polygon, as in step 1 (Python int() / round()). */
function cropBox(polygon, width, height, pad = PAD) {
  const xs = polygon.filter((_, i) => i % 2 === 0), ys = polygon.filter((_, i) => i % 2 === 1);
  const b = [Math.trunc(Math.min(...xs) - pad), Math.trunc(Math.min(...ys) - pad), Math.round(Math.max(...xs) + pad), Math.round(Math.max(...ys) + pad)];
  for (const [lo, hi, lim] of [[0, 2, width], [1, 3, height]]) {
    if (b[hi] - b[lo] < MIN_SIDE) { const c = Math.floor((b[lo] + b[hi]) / 2); b[lo] = c - MIN_SIDE / 2; b[hi] = c + MIN_SIDE / 2; }
    b[lo] = Math.max(0, b[lo]); b[hi] = Math.min(lim, b[hi]);
  }
  return b;
}

function crop(img, [x0, y0, x1, y1]) {
  const w = x1 - x0, h = y1 - y0, c = img.channels, out = new Uint8Array(w * h * c);
  for (let y = 0; y < h; y++) out.set(img.data.subarray(((y0 + y) * img.width + x0) * c, ((y0 + y) * img.width + x1) * c), y * w * c);
  return { data: out, width: w, height: h, channels: c };
}

/** Pillow "L": (R*299 + G*587 + B*114) / 1000, rounded (Pillow's fixed-point form). */
function gray(img) {
  if (img.channels === 1) return img;
  const n = img.width * img.height, out = new Uint8Array(n), d = img.data;
  for (let i = 0; i < n; i++) out[i] = (d[3 * i] * 19595 + d[3 * i + 1] * 38470 + d[3 * i + 2] * 7471 + 0x8000) >> 16;
  return { data: out, width: img.width, height: img.height, channels: 1 };
}

const map = (img, f) => { const out = new Uint8Array(img.data.length); for (let i = 0; i < out.length; i++) out[i] = f(img.data[i]); return { ...img, data: out }; };
const clamp = (v) => (v < 0 ? 0 : v > 255 ? 255 : Math.round(v));

/** Separable Gaussian blur (sigma = Pillow's radius), edges extended. Returns floats per channel. */
function gaussFloat(img, sigma) {
  const r = Math.max(1, Math.ceil(3 * sigma)), k = new Float64Array(2 * r + 1);
  let s = 0; for (let i = -r; i <= r; i++) { k[i + r] = Math.exp(-(i * i) / (2 * sigma * sigma)); s += k[i + r]; }
  for (let i = 0; i < k.length; i++) k[i] /= s;
  const { width: w, height: h, channels: c } = img, tmp = new Float64Array(w * h * c), out = new Float64Array(w * h * c);
  for (let y = 0; y < h; y++) for (let x = 0; x < w; x++) for (let ch = 0; ch < c; ch++) {
    let v = 0; for (let i = -r; i <= r; i++) { const xx = Math.min(w - 1, Math.max(0, x + i)); v += k[i + r] * img.data[(y * w + xx) * c + ch]; }
    tmp[(y * w + x) * c + ch] = v;
  }
  for (let y = 0; y < h; y++) for (let x = 0; x < w; x++) for (let ch = 0; ch < c; ch++) {
    let v = 0; for (let i = -r; i <= r; i++) { const yy = Math.min(h - 1, Math.max(0, y + i)); v += k[i + r] * tmp[(yy * w + x) * c + ch]; }
    out[(y * w + x) * c + ch] = v;
  }
  return out;
}
const gauss = (img, sigma) => { const f = gaussFloat(img, sigma); return { ...img, data: Uint8Array.from(f, clamp) }; };

/** 3x3 rank filter per channel (median / min / max), edges extended. */
function rank3(img, pick) {
  const { width: w, height: h, channels: c } = img, out = new Uint8Array(img.data.length), win = new Array(9);
  for (let y = 0; y < h; y++) for (let x = 0; x < w; x++) for (let ch = 0; ch < c; ch++) {
    let n = 0;
    for (let dy = -1; dy <= 1; dy++) for (let dx = -1; dx <= 1; dx++) {
      const yy = Math.min(h - 1, Math.max(0, y + dy)), xx = Math.min(w - 1, Math.max(0, x + dx));
      win[n++] = img.data[(yy * w + xx) * c + ch];
    }
    out[(y * w + x) * c + ch] = pick(win);
  }
  return { ...img, data: out };
}
const median = (a) => a.slice().sort((p, q) => p - q)[4];

const VARIANTS = {
  bw: (rgb) => map(gray(rgb), (v) => (v > BW_THRESHOLD ? 255 : 0)),
  gauss1: (rgb) => gauss(rgb, 1),
  median3: (rgb) => rank3(rgb, median),
  close3: (rgb) => rank3(rank3(gray(rgb), (a) => Math.min(...a)), (a) => Math.max(...a)),   // dark strokes: grow, then shrink
  sharpen: (rgb) => {                                                                          // unsharp mask radius 2, 150 %, threshold 0
    const b = gaussFloat(rgb, 2), out = new Uint8Array(rgb.data.length);
    for (let i = 0; i < out.length; i++) { const v = rgb.data[i]; out[i] = clamp(v + (v - Math.round(b[i])) * 1.5); }
    return { ...rgb, data: out };
  },
  'gamma0.6': (rgb) => { const lut = Array.from({ length: 256 }, (_, v) => Math.round(255 * (v / 255) ** (1 / 0.6))); return map(rgb, (v) => lut[v]); },
  adaptive_gauss: (rgb) => {                                                                   // like OpenCV ADAPTIVE_THRESH_GAUSSIAN_C, window 31, C 10
    const g = gray(rgb), sigma = 0.3 * ((31 - 1) / 2 - 1) + 0.8, mean = gaussFloat(g, sigma), out = new Uint8Array(g.data.length);
    for (let i = 0; i < out.length; i++) out[i] = g.data[i] > Math.round(mean[i]) - 10 ? 255 : 0;
    return { ...g, data: out };
  },
};

module.exports = { decode, encodePng, cropBox, crop, gray, VARIANTS, PAD, MIN_SIDE };
