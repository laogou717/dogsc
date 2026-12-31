const W = 1600,
  H = 900,
  pi = Math.PI,
  twopi = 2 * pi,
  half = pi / 2;
const sans = '"PingFang SC","Hiragino Sans GB","Microsoft YaHei",sans-serif';
const serif = '"Songti SC","STSong","SimSun","Noto Serif CJK SC",serif';
const latin = '"Helvetica Neue",Arial,sans-serif',
  mono = '"SFMono-Regular",Menlo,Consolas,monospace';
const italic = '"Baskerville","Iowan Old Style",Georgia,serif';
const ink = '#172125',
  paper = '#fff5d9',
  chili = '#f45024',
  saffron = '#ffbe27',
  navy = '#112b42';
const clamp = (t, a = 0, b = 1) => Math.max(a, Math.min(b, t)),
  lerp = (a, b, t) => a + (b - a) * t;
const ramp = (t, a, b) => clamp((t - a) / (b - a)),
  smooth = (t) => t * t * (3 - 2 * t);
const out = (t) => 1 - (1 - t) ** 3,
  ease = (t) => (t < 0.5 ? 8 * t ** 4 : 1 - 8 * (1 - t) ** 4);
const enter = (t, a, b) => out(ramp(t, a, b)),
  gone = (t, a, b) => 1 - ramp(t, a, b) ** 3;
const pop = (t, k = 1.35) => 1 + (t - 1) ** 2 * ((1 + k) * (t - 1) + k);

function randomStream(s) {
  return () => {
    s = (Math.imul(s, 1664525) + 1013904223) >>> 0;
    return s / 4294967296;
  };
}
function canvas(w, h) {
  const el = document.createElement('canvas');
  el.width = w;
  el.height = h;
  return el;
}
function grain(w, h, s, contrast = 1) {
  const a = canvas(w, h),
    c = a.getContext('2d'),
    d = c.createImageData(w, h),
    r = randomStream(s);
  for (let i = 0; i < d.data.length; i += 4) {
    const g = 128 + 255 * contrast * (r() - 0.5);
    d.data[i] = d.data[i + 1] = d.data[i + 2] = g;
    d.data[i + 3] = 255;
  }
  c.putImageData(d, 0, 0);
  return a;
}
const noise = grain(720, 480, 79);
const fizz = ['interference', 'rewind'].includes(scene.id) ? grain(784, 490, 17, 1.42) : null;
let g, view, tall;
function rect(x, y, w, h, c) {
  g.fillStyle = c;
  g.fillRect(x, y, w, h);
}
function fill(c) {
  if (appearance.background && ['clowned','insolent','rolling','moment','flipTime'].includes(scene.id)) c = appearance.background;
  rect(view.x - 1, view.y - 1, view.w + 2, view.h + 2, c);
}
function layer(fn, x = 0, y = 0, rot = 0, sx = 1, sy = sx, alpha = 1) {
  if (alpha <= 0 || !sx || !sy) return;
  g.save();
  g.translate(x, y);
  if (rot) g.rotate(rot);
  if (sx !== 1 || sy !== 1) g.scale(sx, sy);
  g.globalAlpha *= clamp(alpha);
  fn();
  g.restore();
}
function faded(a, fn) {
  if (a > 0) {
    g.save();
    g.globalAlpha *= clamp(a);
    fn();
    g.restore();
  }
}
function clipped(x, y, w, h, fn) {
  if (w > 0 && h > 0) {
    g.save();
    g.beginPath();
    g.rect(x, y, w, h);
    g.clip();
    fn();
    g.restore();
  }
}
function stroke(c, w, cap = 'round') {
  g.lineCap = cap;
  g.lineJoin = 'round';
  g.strokeStyle = c;
  g.lineWidth = w;
  g.stroke();
}
function box(x, y, w, h, r, c, strokeC, lw = 1) {
  g.beginPath();
  g.roundRect(x, y, w, h, r);
  if (c) {
    g.fillStyle = c;
    g.fill();
  }
  if (strokeC) stroke(strokeC, lw);
}
function disk(x, y, r, c, line, w = 2) {
  if (r <= 0) return;
  g.beginPath();
  g.arc(x, y, r, 0, twopi);
  if (c) {
    g.fillStyle = c;
    g.fill();
  }
  if (line) stroke(line, w);
}
function ellipse(x, y, rx, ry, angle, c) {
  g.beginPath();
  g.ellipse(x, y, rx, ry, angle, 0, twopi);
  g.fillStyle = c;
  g.fill();
}
function path(d, c, l, w = 2, cap = 'round') {
  const p = new Path2D(d);
  if (c) {
    g.fillStyle = c;
    g.fill(p);
  }
  if (l) {
    g.lineCap = cap;
    g.lineJoin = 'round';
    g.strokeStyle = l;
    g.lineWidth = w;
    g.stroke(p);
  }
}
function seg(x, y, X, Y, c, w, cap = 'round') {
  g.beginPath();
  g.moveTo(x, y);
  g.lineTo(X, Y);
  stroke(c, w, cap);
}
function text(str, x, y, size, color, weight = 600, family = sans, align = 'left', max = 1e5, style = '') {
  g.fillStyle = appearance.textColor || color;
  family = chosenFont(family);
  g.font = (style ? style + ' ' : '') + weight + ' ' + size + 'px ' + family;
  g.textAlign = align;
  g.textBaseline = 'alphabetic';
  g.fillText(str, x, y, max);
}
function measure(str, size, weight = 600, fam = sans) {
  g.font = weight + ' ' + size + 'px ' + chosenFont(fam);
  return g.measureText(str).width;
}
function tracked(str, x, y, size, c, space, wt = 600, fam = latin, align = 'left', limit = Infinity) {
  const chars = Array.from(str),
    charsW = chars.map((v) => measure(v, size, wt, fam));
  const wid = charsW.reduce((a, b) => a + b, 0) + (chars.length - 1) * space;
  if (wid > limit) {
    const fit = limit / wid;
    return tracked(str, x, y, size * fit, c, space * fit, wt, fam, align);
  }
  let xx = x - (align === 'center' ? wid / 2 : align === 'right' ? wid : 0);
  chars.forEach((v, i) => {
    text(v, xx, y, size, c, wt, fam);
    xx += charsW[i] + space;
  });
  return wid;
}
function shade(x, y, X, Y, a, b) {
  const gr = g.createLinearGradient(x, y, X, Y);
  gr.addColorStop(0, a);
  gr.addColorStop(1, b);
  fill(gr);
}
function imageFit(im, x, y, w, h, z = 1, ax = 0.5, ay = 0.5) {
  if (!im) {
    // A drawn background also works when a new project has no source frame.
    clipped(x, y, w, h, () =>
      layer(
        () => {
          rect(0, 0, W, H, paint(0, 0, 0, H, ['#ffeed0', '#ffbc61']));
          disk(997, 342, 186, '#fc6435');
          for (let j = 0; j < 4; j++) path(hillLines[j], ['#e8a954', '#da642f', '#196c6b', '#092e40'][j]);
        },
        x + (w - (h * W) / H) / 2,
        y,
        0,
        h / H,
      ),
    );
    return;
  }
  const iw = im.naturalWidth || im.width,
    ih = im.naturalHeight || im.height;
  if (!iw || !ih) return;
  if (appearance.picture && im.id === appearance.picture) {
    // A photograph can be cropped to the mask. A logo needs its corners
    // inside the visible circle, including on a vertical canvas.
    if (appearance.fitPicture) {
      const round = ['puzzled','clowned','followMe','profile','chapter'].includes(scene.id);
      const fit = round ? Math.min(w,h) / Math.hypot(iw,ih) : Math.min(w / iw, h / ih);
      const a = iw * fit, b = ih * fit;
      if (scene.id === 'rewind') rect(x, y, w, h, '#0c1725');
      g.drawImage(im, x + (w - a) / 2, y + (h - b) / 2, a, b);
      return;
    }
    z = (appearance.pictureZoom ?? 1) * (scene.id === 'rewind' ? z : 1);
    ax = appearance.pictureX ?? 0.5;
    ay = appearance.pictureY ?? 0.5;
  }
  const k = Math.max(w / iw, h / ih) * z,
    sx = w / k,
    sy = h / k;
  g.drawImage(im, (iw - sx) * ax, (ih - sy) * ay, sx, sy, x, y, w, h);
}

// Overlay scenes keep their transparent canvas. Inserts that use a photograph
// can freeze the source at the cut. Never introduce the shelf demo footage.
function field(z = 1, x = 0.5, y = 0.5, veil = 0) {
  if (!scene.overlay) {
    if (bgPhoto) imageFit(bgPhoto, view.x - 1, view.y - 1, view.w + 2, view.h + 2, z, x, y);
    else fill(paint(0, 0, W, H, ['#183947', '#0c1725']));
  }
  if (veil && (!scene.overlay || scene.id === 'rewind')) fill('rgba(8,21,35,' + veil + ')');
}
function texture(strength = 0.09, t = 0, tex = noise, mode = 'soft-light', scale = 1) {
  g.save();
  if (['bars', 'interference', 'rewind'].includes(scene.id)) strength *= appearance.strength;
  g.globalAlpha *= clamp(strength);
  g.globalCompositeOperation = scene.overlay ? 'source-atop' : mode;
  g.imageSmoothingEnabled = false;
  const k = scale,
    w = tex.width * k,
    h = tex.height * k,
    frame = Math.floor(t * 23);
  const ox = (frame * 113) % w,
    oy = (frame * 173) % h;
  const x = Math.floor((Math.min(0, view.x) + ox) / w) * w - ox,
    y = Math.floor((Math.min(0, view.y) + oy) / h) * h - oy;
  for (let i = x; i < Math.max(view.R, W); i += w)
    for (let j = y; j < Math.max(view.B, H); j += h) g.drawImage(tex, i, j, w + 0.2, h + 0.2);
  g.restore();
}
function shadow(col, blur, x, y, fn) {
  const k = g.getTransform().a;
  g.save();
  g.shadowColor = col;
  g.shadowBlur = Math.abs(blur * k);
  g.shadowOffsetX = x * k;
  g.shadowOffsetY = y * k;
  fn();
  g.restore();
}
function paw(x, y, s, a, c) {
  layer(
    () => {
      path('M-19 11 Q-18 4 -8 -5 Q0 -12 8 -5 Q20 5 19 12 Q18 22 7 18 Q0 15 -7 18 Q-20 22 -19 11', c);
      ellipse(-20, -5, 5.5, 8, -0.52, c);
      ellipse(-8, -17, 6, 8.8, -0.21, c);
      ellipse(8, -17, 6, 8.8, 0.21, c);
      ellipse(20, -5, 5.5, 8, 0.52, c);
    },
    x,
    y,
    a,
    s,
  );
}
function star(x, y, s, c, r = 0) {
  layer(() => path('M0 -1 Q.12 -.13 1 0 Q.12 .13 0 1 Q-.12 .13 -1 0 Q-.12 -.13 0 -1Z', c), x, y, r, s);
}
function handLine(points, amount, color, width, taper = 0.72) {
  if (amount <= 0) return;
  const n = points.length - 1,
    cnt = Math.min(n, Math.ceil(n * amount));
  g.beginPath();
  for (let i = 0; i <= cnt; i++) {
    const p = points[i];
    i ? g.lineTo(p[0], p[1]) : g.moveTo(p[0], p[1]);
  }
  if (!taper) {
    stroke(color, width);
    return;
  }
  for (let i = cnt; i >= 0; i--) {
    const p = points[i],
      q = i / n;
    g.lineTo(
      p[0],
      p[1] + width * (1 - taper + Math.sin(q * pi) ** 0.63 * taper) * (1 + 0.058 * Math.cos(85 * q)),
    );
  }
  g.closePath();
  g.fillStyle = color;
  g.fill();
}
function points(fn, n = 140) {
  return Array.from({ length: n + 1 }, (_, i) => fn(i / n));
}
function scan(strength = 0.13) {
  g.save();
  g.globalAlpha *= clamp(strength * appearance.strength);
  g.beginPath();
  for (let y = Math.floor(view.y / 5) * 5; y < view.B; y += 5) {
    g.moveTo(view.x, y);
    g.lineTo(view.R, y);
  }
  stroke('#08080c', 1.6);
  g.restore();
}
// Original, hand-drawn reaction characters. All geometry uses the 1600 x 900 master grid.
const noir = '#161626',
  milk = '#fff5d9',
  cobalt = '#214aec',
  redInk = '#fa4423';
const paint = (x, y, w, h, colors) => {
  const pen = g.createLinearGradient(x, y, w, h);
  colors.forEach((v, j) => pen.addColorStop(j / (colors.length - 1), v));
  return pen;
};
function flash(x, y, r, amount, col = '#fff', n = 22, inner = 0.15, angle = 0) {
  if (amount <= 0 || amount >= 1) return;
  const q = pop(amount, 0.35);
  for (let j = 0; j < n; j++) {
    const a = ((j + 0.29 * Math.sin(j * 4.9)) * twopi) / n + angle,
      k = r * (1 + 0.3 * Math.cos(j * 7.9));
    const f = k * (inner + (0.95 - inner) * amount ** 1.19);
    const z = k * Math.min(1.2, inner + q * (1.2 - inner));
    if (z <= f) continue;
    const u = Math.cos(a),
      v = Math.sin(a);
    seg(
      x + f * u,
      y + f * v,
      x + z * u,
      y + z * v,
      Array.isArray(col) ? col[j % col.length] : col,
      1 + Math.min(13, (1 - amount) * 0.034 * r),
    );
  }
}
function rays(x, y, count, rotation, c1, c2) {
  if (scene.id === 'clowned' && appearance.background) { c1 = '#ffffff38'; c2 = '#25001d18'; }
  layer(
    () => {
      for (let i = 0; i < count; i++) {
        let a = (i * twopi) / count;
        g.beginPath();
        g.moveTo(0, 0);
        g.arc(0, 0, 2200, a, a + (0.93 * pi) / count);
        g.closePath();
        g.fillStyle = i % 2 === 0 ? c1 : c2;
        g.fill();
      }
    },
    x,
    y,
    rotation,
  );
}
const dots = canvas(36, 36);
{
  const c = dots.getContext('2d');
  c.fillStyle = '#0d1039';
  for (const [x, y] of [
    [9, 9],
    [27, 27],
  ]) {
    c.beginPath();
    c.arc(x, y, 5.9, 0, twopi);
    c.fill();
  }
}
function printdots(a = 0.15) {
  g.save();
  g.globalAlpha = a;
  g.fillStyle = g.createPattern(dots, 'repeat');
  g.fillRect(view.x, view.y, view.w, view.h);
  g.restore();
}
function swoop(t, x1, y1, x2, y2, color, w) {
  const a = clamp(t);
  seg(x1, y1, lerp(x1, x2, a), lerp(y1, y2, a), color, w);
}
function drawn(s, x, y, sz, color, outline, width, dpt = 0, tilt = 0, fit = 1450, font = sans, wt = 900) {
  layer(
    () => {
      g.textAlign = 'center';
      g.textBaseline = 'middle';
      g.font = wt + ' ' + sz + 'px ' + chosenFont(font);
      g.lineJoin = 'round';
      if (width) {
        g.lineWidth = width;
        g.strokeStyle = outline;
        if (dpt) {
          g.fillStyle = outline;
          g.strokeText(s, dpt * 0.45, dpt, fit);
          g.fillText(s, dpt * 0.45, dpt, fit);
        }
        g.strokeText(s, 0, 0, fit);
      }
      g.fillStyle = appearance.textColor || color;
      g.fillText(s, 0, 0, fit);
    },
    x,
    y,
    tilt,
  );
}
function stickerStar(x, y, s, rotation, c = '#ffdf49') {
  layer(
    () => {
      path('M0 -60 C4 -24 15 -8 52 -1 C13 6 7 23 0 58 C-6 20 -14 8 -52 -1 Q-6 -8 0 -60Z', c, noir, 8);
    },
    x,
    y,
    rotation,
    s,
  );
}
function actionBg(c, accent, t) {
  if (scene.id === 'puzzled' && appearance.background) {
    c = appearance.background;
    accent = '#ffffff40';
  }
  fill(c);
  rays(740, 515, 22, 0.036 * t, accent, accent);
  printdots(0.115);
  const gr = g.createRadialGradient(765, 505, 143, 765, 495, 859);
  gr.addColorStop(0, c);
  gr.addColorStop(0.97, c + '00');
  fill(gr);
}
function shiba(t, kind = 'ask', look = 0) {
  const funny = kind === 'clown',
    tiny = kind === 'tiny',
    p = enter(t, 0.037, 0.237),
    tilt = kind === 'ask' ? pop(ramp(t, 0.035, 0.31), 1.04) : 0;
  let boing = funny ? Math.sin(ramp(t, 0.3, 0.86) * 4 * pi) * (1 - ramp(t, 0.3, 0.86)) : 0;
  const person = !tiny && chosenImage(appearance.picture);
  if (person) return drawPortrait(person, t, funny);
  // Ruff, bandana and knot
  path(
    'M-243 170 Q-284 237 -291 321 Q-272 309 -256 311 Q-280 360 -254 480 H237 Q257 397 247 333 L278 353 Q263 235 215 173Z',
    '#ffdc94',
    noir,
    14,
  );
  path('M-109 290 Q-165 382 -149 488 H160 Q164 401 123 301Z', '#fff4d2');
  path('M146 188 Q232 171 327 217 Q318 269 269 281 Q309 314 298 372 Q203 350 165 295Z', '#ff5031', noir, 14);
  path(
    'M-237 207 Q-260 230 -237 269 Q-173 306 -37 374 Q-19 385 2 370 Q182 299 231 247 L204 179Z',
    '#fd3b36',
    noir,
    14,
  );
  path('M-219 246 Q21 324 202 215 Q12 351 -219 246Z', '#b72131');
  paw(-30, 328, 0.73, -0.2, milk);
  layer(
    () => {
      // Ears are separate pivots. Their tips follow the turn a little later.
      for (const side of [-1, 1]) {
        layer(
          () => {
            path(
              'M-281 -75 Q-307 -185 -296 -287 Q-294 -328 -261 -317 Q-186 -286 -115 -206 L-112 -118Z',
              '#f6aa42',
              noir,
              15,
            );
            path(
              'M-259 -122 Q-275 -170 -266 -263 Q-264 -275 -249 -264 Q-189 -216 -181 -182Z',
              '#ee8065',
              noir,
              9,
            );
            path('M-253 -169 Q-239 -189 -227 -176 L-225 -198 L-199 -166 L-236 -151Z', '#ffcb8e');
          },
          0,
          0,
          side * 0.058 * Math.sin(t * 15) * Math.exp(-2 * t),
          -side,
          1,
        );
      }
      const head =
        'M-260 -150 Q-197 -219 -52 -233 L-70 -255 Q-25 -255 7 -237 L48 -254 L44 -234 Q207 -228 263 -124 Q290 -79 295 -39 L321 -54 Q326 2 311 30 L337 23 Q334 68 302 104 L320 109 Q291 174 195 205 Q11 278 -172 217 Q-286 178 -319 121 L-301 110 Q-341 83 -343 22 L-311 36 Q-333 -9 -318 -54 L-295 -37 Q-289 -108 -260 -150Z';
      path(head, paint(0, -200, 0, 203, ['#ffcc60', '#ffae3e', '#ec752b']), noir, 16);
      g.save();
      g.clip(new Path2D(head));
      path(
        'M-340 -11 Q-305 7 -262 2 Q-206 -1 -168 56 Q-123 13 -76 21 Q-8 -30 64 16 Q132 5 179 49 Q236 -19 331 -14 L399 281 L-350 287Z',
        '#fff2cf',
      );
      path('M-331 115 Q-77 278 301 119 Q221 300 -198 259Z', '#ffdd9f');
      g.restore();
      for (const side of [-1, 1]) {
        const cy = side < 0 ? -49 + tilt * 8 : -60 - tilt * 14;
        const browY = funny ? -133 + 32 * enter(t, 0.36, 0.58) : -133 + (side < 0 ? 31 * tilt : -24 * tilt);
        ellipse(side * 139, browY, 45, 18, side * (tilt * 0.13 - 0.14), '#fff6d1');
        const blink = tiny ? 1 : 1 - 0.96 * Math.max(0, 1 - Math.abs(t - (funny ? 0.442 : 0.482)) / 0.068);
        layer(
          () => {
            const radius = funny ? 44 : side < 0 ? 43 : 54;
            disk(0, 0, radius, '#fff8ea', noir, 10);
            const dx = funny ? look : 8 + 9 * p + 5 * Math.sin(t * 7);
            disk(dx, -7 + (funny ? 12 : 0), radius * 0.52, noir);
            disk(dx + 6, -13 + (funny ? 12 : 0), 6, '#fffef9');
            if (side < 0 && !funny) path('M-49 -13 Q-31 -62 19 -43 Q47 -33 48 2Z', '#ffb84a', noir, 8);
          },
          side * 140,
          cy,
          0,
          1,
          blink,
        );
        ellipse(side * 207, 45, 38, 14, side * -0.08, '#ff9476');
        for (let j = 0; j < 3; j++)
          seg(side * 209 - 18 + j * 16, 38, side * 209 - 26 + j * 16, 54, '#c96044', 3.4);
      }
      path('M-57 73 Q-69 59 -46 48 Q2 36 42 47 Q65 56 53 75 Q18 110 -2 108 Q-21 110 -57 73Z', noir);
      ellipse(-19, 59, 19, 5, -0.1, '#646071');
      seg(0, 101, 0, 127, noir, 9);
      if (funny) path('M-74 151 Q-3 98 69 148', null, noir, 10);
      else path('M-67 123 Q-54 146 -27 141 L1 127 Q30 151 53 126', null, noir, 10);
      if (kind === 'ask' && t > 0.186) {
        const u = pop(ramp(t, 0.19, 0.46), 1.3);
        layer(
          () => {
            path('M0 -41 C-10 -23 -35 1 -30 21 C-23 56 33 51 31 12 Q29 -12 0 -41Z', '#81eeff', noir, 7);
            seg(-14, 9, -9, 0, '#fff', 7);
          },
          268,
          -61 + 22 * enter(t, 0.36, 1.12),
          0.23,
          u,
        );
      }
      if (funny) drawNose(t);
    },
    0,
    0,
    0.21 * tilt + 0.019 * Math.sin(6 * t) + 0.11 * boing,
    1 - 0.04 * boing,
    1 + 0.072 * boing,
  );
}
const hillLines = [
  'M-30 573 L74 508 L163 549 L356 391 L523 532 L611 483 L809 590 L972 527 L1033 552 L1260 360 L1440 490 L1494 437 L1670 561 L1670 960 L-30 960Z',
  'M-30 668 Q161 515 366 569 T861 644 Q1130 532 1352 615 L1519 506 L1670 576 L1670 956 L-30 960Z',
  'M-30 618 Q241 738 522 694 T1075 673 Q1285 696 1660 543 L1660 950 L-30 950Z',
  'M-30 760 Q260 649 563 761 T1062 787 Q1245 665 1660 727 L1660 970 L-30 970Z',
];
