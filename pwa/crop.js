// PhotoCull remote — crop and tilt geometry.
//
// Pure functions, no DOM: app.js renders with them and store.js compares outbox
// values with them. Every rule here mirrors a Mac or image-core counterpart:
//
//   coverScale     image-core/src/lib.rs      `cover_scale` / ImagePipeline.coverScale
//   crop_rect      image-core/src/geometry.rs (floor the origin, round the size)
//   normalizeCrop  AppState.commitCrop + CropRect.clamped(minSize: 0.02)
//   normalizeTilt  AppState.nudgeTilt / the Mac's 0.25° slider
//   resizedCrop    CropOverlay.swift          `resized(start:dx:dy:)`
//
// Tilt sign: positive degrees turn the image clockwise on screen. `geometry.rs`
// samples `turned = centre + Rᵀ · (tilted − centre) / scale`, so the forward map
// is `tilted = centre + scale · R · (turned − centre)` with
// R = [[cos, −sin], [sin, cos]] in y-down pixel space — a clockwise turn, which
// is what CSS `rotate(θ)` and SwiftUI `rotationEffect(.degrees(θ))` both do.

/** Minimum crop side, matching `CropRect.clamped(minSize:)` (AppState 0.02). */
const MIN_SIZE = 0.02;
/** Full-frame tolerance, matching `CropRect.isFullFrame`. */
const FULL_FRAME_TOL = 0.005;
const MAX_TILT = 45;
const TILT_GRID = 4; // 0.25° steps
const TILT_CLEAR = 0.05;
const CROP_EPS = 1e-9;

function clamp(value, lo, hi) {
  return value < lo ? lo : value > hi ? hi : value;
}

function finite(value) {
  return typeof value === 'number' && Number.isFinite(value);
}

/**
 * Scale that keeps a `width` x `height` canvas covered when it is turned by
 * `degrees` — the exact formula of `ImageCore.coverScale`.
 */
export function coverScale(width, height, degrees) {
  const theta = (degrees * Math.PI) / 180;
  const c = Math.abs(Math.cos(theta));
  const s = Math.abs(Math.sin(theta));
  return Math.max((width * c + height * s) / width, (width * s + height * c) / height);
}

/** Tilt degrees on the Mac's 0.25° grid, ±45, cleared below 0.05° (halves away from zero, matching Swift). */
export function normalizeTilt(degrees) {
  const value = finite(degrees) ? degrees : 0;
  const scaled = clamp(value, -MAX_TILT, MAX_TILT) * TILT_GRID;
  const v = (Math.sign(scaled) * Math.round(Math.abs(scaled))) / TILT_GRID;
  return Math.abs(v) < TILT_CLEAR ? 0 : v;
}

/** True when a normalized crop covers the whole frame (within 0.5%). */
export function isFullFrame(rect) {
  if (!rect) return true;
  const { x, y, w, h } = rect;
  if (![x, y, w, h].every(finite)) return true;
  return (
    Math.abs(x) <= FULL_FRAME_TOL &&
    Math.abs(y) <= FULL_FRAME_TOL &&
    Math.abs(w - 1) <= FULL_FRAME_TOL &&
    Math.abs(h - 1) <= FULL_FRAME_TOL
  );
}

/**
 * Clamp a normalized crop into the frame with a minimum side, and reduce a
 * full-frame rect to `null` — what the Mac's Apply does before it stores a crop.
 */
export function normalizeCrop(rect) {
  if (!rect || typeof rect !== 'object') return null;
  if (![rect.x, rect.y, rect.w, rect.h].every(finite)) return null;
  const w = clamp(rect.w, MIN_SIZE, 1);
  const h = clamp(rect.h, MIN_SIZE, 1);
  const x = clamp(rect.x, 0, 1 - w);
  const y = clamp(rect.y, 0, 1 - h);
  const crop = { x, y, w, h };
  return isFullFrame(crop) ? null : crop;
}

/** Same rect (or both absent) within a nanounit — JSON float round trips. */
export function sameCrop(a, b) {
  const left = a || null;
  const right = b || null;
  if (!left || !right) return left === right;
  return (
    Math.abs(left.x - right.x) <= CROP_EPS &&
    Math.abs(left.y - right.y) <= CROP_EPS &&
    Math.abs(left.w - right.w) <= CROP_EPS &&
    Math.abs(left.h - right.h) <= CROP_EPS
  );
}

/**
 * Structural equality for outbox values: primitives, `null`, and the
 * `{x, y, w, h}` crop object (IndexedDB hands back fresh instances, so `===`
 * never matches one).
 */
export function sameValue(a, b) {
  if (a === b) return true;
  if (typeof a === 'number' || typeof b === 'number') {
    return typeof a === 'number' && typeof b === 'number' && Number.isNaN(a) && Number.isNaN(b);
  }
  if (!a || !b) return false;
  if (typeof a !== 'object' || typeof b !== 'object') return false;
  if (Array.isArray(a) !== Array.isArray(b)) return false;
  const keys = new Set([...Object.keys(a), ...Object.keys(b)]);
  for (const key of keys) if (!sameValue(a[key], b[key])) return false;
  return true;
}

/** Turned frame size: quarter turns swap the sides on odd counts. */
export function turnedSize(naturalWidth, naturalHeight, rotation) {
  const turns = ((Math.trunc(rotation) || 0) % 4 + 4) % 4;
  const odd = turns % 2 === 1;
  return {
    turns,
    width: odd ? naturalHeight : naturalWidth,
    height: odd ? naturalWidth : naturalHeight,
  };
}

/**
 * Constrain a crop to a geometric aspect ratio (w/h as seen on screen), anchored
 * at its centre — `AppState.constrainTo`, but with the frame's own screen aspect
 * so a quarter-turned photo keeps the preset it was asked for.
 */
export function constrainCrop(rect, ratio, imageAspect) {
  const start = rect || { x: 0, y: 0, w: 1, h: 1 };
  if (!finite(ratio) || ratio <= 0 || !finite(imageAspect) || imageAspect <= 0) return start;
  const r = ratio / imageAspect; // normalized w/h
  const cx = start.x + start.w / 2;
  const cy = start.y + start.h / 2;
  let w = start.w;
  let h = w / r;
  // Grow both sides together so neither falls under the minimum; the ratio
  // only gives way where the frame itself cannot fit it.
  const grow = Math.max(1, MIN_SIZE / w, MIN_SIZE / h);
  w *= grow;
  h *= grow;
  if (h > 1) {
    h = 1;
    w = h * r;
  }
  if (w > 1) {
    w = 1;
    h = w / r;
  }
  w = clamp(w, MIN_SIZE, 1);
  h = clamp(h, MIN_SIZE, 1);
  const x = clamp(cx - w / 2, 0, 1 - w);
  const y = clamp(cy - h / 2, 0, 1 - h);
  return { x, y, w, h };
}

/**
 * The crop after dragging `handle` by (dx, dy) in normalized frame units —
 * `CropOverlay.resized(start:dx:dy:)`, including its aspect-ratio lock.
 * `aspect` is geometric (w/h on screen) or null for free; `imageAspect` is the
 * displayed frame's aspect (turned width / turned height).
 */
export function resizedCrop(start, handle, dx, dy, aspect, imageAspect) {
  const rect = start || { x: 0, y: 0, w: 1, h: 1 };
  let { x, y, w, h } = rect;
  const sx = rect.x;
  const sy = rect.y;
  const sw = rect.w;
  const sh = rect.h;

  switch (handle) {
    case 'move':
      x = sx + dx;
      y = sy + dy;
      break;
    case 'tl':
      x = sx + dx;
      y = sy + dy;
      w = sw - dx;
      h = sh - dy;
      break;
    case 't':
      y = sy + dy;
      h = sh - dy;
      break;
    case 'tr':
      y = sy + dy;
      w = sw + dx;
      h = sh - dy;
      break;
    case 'l':
      x = sx + dx;
      w = sw - dx;
      break;
    case 'r':
      w = sw + dx;
      break;
    case 'bl':
      x = sx + dx;
      w = sw - dx;
      h = sh + dy;
      break;
    case 'b':
      h = sh + dy;
      break;
    case 'br':
      w = sw + dx;
      h = sh + dy;
      break;
    default:
      return rect;
  }

  // Locked aspect: the preset, expressed in normalized units. Presets are
  // geometric, so divide by the frame's own screen aspect.
  const lock =
    finite(aspect) && aspect > 0 && finite(imageAspect) && imageAspect > 0 && handle !== 'move'
      ? aspect / imageAspect
      : null;

  if (lock) {
    switch (handle) {
      case 't':
      case 'b':
        w = h * lock;
        break;
      case 'l':
      case 'r':
        h = w / lock;
        break;
      default:
        h = w / lock;
        break;
    }
    // Clamp coupled dimensions together so hitting a frame boundary never breaks the ratio.
    const maxW = Math.min(1, lock);
    const maxH = maxW / lock;
    const minW = Math.max(MIN_SIZE, MIN_SIZE * lock);
    const minH = minW / lock;
    w = clamp(w, Math.min(minW, maxW), maxW);
    h = clamp(w / lock, Math.min(minH, maxH), maxH);
    w = h * lock;

    switch (handle) {
      case 't':
        x = sx + (sw - w) / 2;
        y = sy + sh - h;
        break;
      case 'b':
        x = sx + (sw - w) / 2;
        y = sy;
        break;
      case 'l':
        x = sx + sw - w;
        y = sy + (sh - h) / 2;
        break;
      case 'r':
        x = sx;
        y = sy + (sh - h) / 2;
        break;
      case 'tl':
        x = sx + sw - w;
        y = sy + sh - h;
        break;
      case 'tr':
        x = sx;
        y = sy + sh - h;
        break;
      case 'bl':
        x = sx + sw - w;
        y = sy;
        break;
      default:
        x = sx;
        y = sy;
        break;
    }
  } else {
    w = clamp(w, MIN_SIZE, 1);
    h = clamp(h, MIN_SIZE, 1);
  }

  x = clamp(x, 0, 1 - w);
  y = clamp(y, 0, 1 - h);
  return { x, y, w, h };
}

/**
 * Which handle a pointer grabbed: a point inside or near the crop's screen rect
 * (px), with `hit` px of tolerance outside each edge and only the nearer edge
 * winning so small crops keep all eight handles and an interior `move` region.
 */
export function hitHandle(px, py, screenRect, hit = 24) {
  const { x, y, w, h } = screenRect;
  const insideX = px > x - hit && px < x + w + hit;
  const insideY = py > y - hit && py < y + h + hit;
  if (!(insideX && insideY)) return 'none';
  const inX = Math.min(hit, w * 0.3);
  const inY = Math.min(hit, h * 0.3);
  const dl = Math.abs(px - x);
  const dr = Math.abs(px - (x + w));
  const dt = Math.abs(py - y);
  const db = Math.abs(py - (y + h));
  const nearLeft = (px <= x ? dl < hit : px - x < inX) && dl <= dr;
  const nearRight = (px >= x + w ? dr < hit : (x + w) - px < inX) && dr < dl;
  const nearTop = (py <= y ? dt < hit : py - y < inY) && dt <= db;
  const nearBottom = (py >= y + h ? db < hit : (y + h) - py < inY) && db < dt;
  if (nearLeft && nearTop) return 'tl';
  if (nearLeft && nearBottom) return 'bl';
  if (nearRight && nearTop) return 'tr';
  if (nearRight && nearBottom) return 'br';
  if (nearLeft) return 'l';
  if (nearRight) return 'r';
  if (nearTop) return 't';
  if (nearBottom) return 'b';
  return 'move';
}

/**
 * Display geometry for one photo.
 *
 * The turned frame keeps its size through the tilt (`rotateToFill`), so the
 * layout is: a clipped `canvas` box of turnedWidth×turnedHeight (times `scale`),
 * holding the unturned image centred and transformed by
 * `rotate(rotation·90 + tilt) scale(cover)`; the visible window is `crop` of
 * that canvas. Passing `crop: null` shows the whole frame (crop mode).
 */
export function layoutFrame({
  naturalWidth,
  naturalHeight,
  rotation = 0,
  tilt = 0,
  crop = null,
  availWidth,
  availHeight,
}) {
  const turned = turnedSize(naturalWidth, naturalHeight, rotation);
  const degrees = finite(tilt) ? tilt : 0;
  const cover = coverScale(turned.width, turned.height, degrees);
  const rect = crop || { x: 0, y: 0, w: 1, h: 1 };
  const cropWidth = Math.max(1, rect.w * turned.width);
  const cropHeight = Math.max(1, rect.h * turned.height);
  const fit = Math.min(availWidth / cropWidth, availHeight / cropHeight);
  const scale = Number.isFinite(fit) && fit > 0 ? fit : 1;
  return {
    scale,
    cover,
    angle: turned.turns * 90 + degrees,
    canvasWidth: turned.width * scale,
    canvasHeight: turned.height * scale,
    imageWidth: naturalWidth * scale,
    imageHeight: naturalHeight * scale,
    viewWidth: cropWidth * scale,
    viewHeight: cropHeight * scale,
    offsetX: -rect.x * turned.width * scale,
    offsetY: -rect.y * turned.height * scale,
  };
}
