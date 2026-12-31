// The framed composition occupies y = -70 ... 1028, including the
// springing question marks and the shadow. A rounding pixel of extra
// height must never switch a wide title into this taller composition.
function portraitLayout() {
  const framed = view.h >= 1180;
  g.save();
  if (!framed) g.translate(0, view.B - H);
  return framed;
}

function portrait(fn, x, y, r, framed) {
  if (!framed) {
    fn();
    return;
  }
  layer(
    () => {
      disk(0, 14, r + 19, noir);
      disk(0, 0, r + 15, '#fff7de', noir, 7);
      disk(0, 0, r, '#ffcb46');
      g.save();
      g.beginPath();
      g.arc(0, 0, r, 0, twopi);
      g.clip();
      g.translate(-x, -y);
      fn();
      g.restore();
    },
    x,
    y,
  );
}

function puzzled(t, [symbol]) {
  actionBg('#71d8ff', '#4bafff', t);
  const swivel = pop(ramp(t, 0.01, 0.255), 1.22);
  const sz = 1.03 + 0.081 * swivel + 0.021 * Math.cos(t * 5);
  const inset = portraitLayout();
  const cx = inset ? 800 : 628,
    cy = inset ? 575 : 534;
  portrait(
    () => layer(() => shiba(t), cx + 10 * (swivel - 1), cy + 13 * (1 - swivel), 0.015, sz),
    cx,
    cy,
    420,
    inset,
  );
  const marks = inset
    ? [
        [1137, 232, 346, 0.13, 0.104],
        [478, 207, 205, -0.34, 0.25],
        [773, 45, 198, -0.17, 0.347],
      ]
    : [
        [1135, 375, 482, -0.013, 0.104],
        [248, 220, 196, -0.34, 0.25],
        [1368, 175, 179, 0.25, 0.347],
      ];
  for (let i = 0; i < marks.length; i++) {
    const [x, y, w, a, s] = marks[i],
      p = pop(ramp(t, s, s + 0.228), 1.76);
    layer(
      () => {
        drawn(
          symbol,
          0,
          0,
          w,
          '#ffec43',
          noir,
          w * 0.091,
          w * 0.056,
          0,
          w,
          'Impact,"DIN Condensed",Arial,sans-serif',
        );
        drawn(
          symbol,
          0,
          0,
          w,
          '#ffea3e',
          '#fff9e3',
          w * 0.025,
          0,
          0,
          w,
          'Impact,"DIN Condensed",Arial,sans-serif',
        );
      },
      x,
      y + Math.cos(8 * t + i) * 7,
      a - 0.11 * (1 - p),
      p,
    );
  }
  const r = pop(ramp(t, 0.295, 0.57));
  stickerStar(inset ? 1262 : 1320, 626, 0.86 * r, 0.1);
  stickerStar(inset ? 340 : 257, 658, 0.59 * r, 0.24);
  g.restore();
  texture(0.156, 0, noise, 'soft-light', 1.38);
}
function clowned(t, [txt]) {
  const q = enter(t, 0.32, 0.66);
  fill('#fac9d6');
  rays(800, 460, 18, 0.036 * t, '#fda9c3', '#ee93af');
  printdots(0.085);
  const inset = portraitLayout();
  portrait(
    () => layer(() => shiba(t, 'clown', 8), 800, 427 + 0.9 * Math.cos(8 * t), -0.04, 0.95 + 0.12 * q),
    800,
    408,
    434,
    inset,
  );
  flash(801, 495, 526, ramp(t, 0.365, 0.8), ['#fff1a5', '#fffffd'], 22, 0.25);
  const k = pop(ramp(t, 0.51, 0.77), 1.09);
  layer(
    () => drawn(txt, 0, 0, 144, '#fff7df', noir, 21, 11, -0.037, Math.min(1320, view.w * 0.88)),
    800,
    inset ? 827 : 754,
    0,
    k,
  );
  for (let i = 0; i < 5; i++) {
    const p = enter(t, 0.3 + i * 0.059, 0.57 + i * 0.059);
    stickerStar(
      i % 2 ? 351 + i * 12 : 1235 + 22 * i,
      150 + i * 124,
      p * (0.56 + 0.19 * Math.sin(t * 6 + i)),
      t * 0.7,
    );
  }
  g.restore();
  texture(0.14);
}
function notSure(t, [txt]) {
  // Screen-lit cat slowly looks up over the phone.
  const response = enter(t, 0.25, 0.49),
    zoom = 1 + 0.103 * response;
  fill(paint(0, 0, 1600, 900, ['#6d80b0', '#323d66', '#1c2341']));
  const glow = g.createRadialGradient(787, 404, 30, 787, 482, 827);
  glow.addColorStop(0, '#b9cbff92');
  glow.addColorStop(1, '#a3ccff00');
  fill(glow);
  layer(
    () => {
      path(
        'M-465 415 Q-441 258 -337 201 Q-439 95 -381 -75 L-391 -311 Q-397 -342 -358 -327 L-157 -232 Q-34 -266 112 -239 L314 -343 Q351 -365 354 -314 L371 -88 Q435 117 325 223 Q428 322 452 444Z',
        '#1e2237',
        '#101326',
        16,
      );
      path('M-338 -153 L-359 -286 L-208 -205Z M185 -217 L312 -302 L318 -148Z', '#c8869a');
      path('M-180 459 Q-237 204 -93 141 Q0 101 86 165 Q228 246 176 451Z', '#b1c8e5');
      const blink = 1 - 0.967 * clamp(1 - Math.abs(t - 0.632) / 0.061);
      for (const s of [-1, 1]) {
        layer(
          () => {
            const eye = 'M-104 -6 L102 -22 Q97 71 8 72 Q-73 80 -104 -6Z';
            path(eye, '#ffe499', '#0f1429', 10);
            g.save();
            g.clip(new Path2D(eye));
            ellipse(30 - 55 * response, 59 - 44 * response, 20, 47, 0, '#171827');
            disk(37 - 55 * response, 47 - 44 * response, 6, '#fff7bd');
            g.restore();
            seg(-105, -8, 108, -24, '#0d1224', 12);
          },
          s * 169,
          -71 + s * 0.5,
          0,
          1,
          blink,
        );
        seg(s * 243, -119 - 20 * response, s * 134, -111 + 6 * s, '#080e21', 12);
        seg(s * 278, 60, s * 421, 35, '#b6ceef', 5);
        seg(s * 292, 99, s * 450, 107, '#b6ceef', 5);
      }
      path('M-28 58 Q-25 47 24 53 L5 76 Q-5 83 -28 58Z', '#f79899');
      path('M-56 116 Q-34 127 0 95 Q16 119 57 107', null, '#090e1d', 9);
      const glow2 = g.createRadialGradient(-102, 250, 50, -69, 206, 358);
      glow2.addColorStop(0, '#48cfff54');
      glow2.addColorStop(1, '#6ba5ff00');
      rect(-373, -146, 780, 570, glow2);
      layer(
        () => {
          box(-135, -207, 270, 427, 37, '#3c4568', '#14152a', 13);
          box(-120, -188, 109, 112, 23, '#2b3357', '#626e8c', 4);
          for (const [x, y] of [
            [-86, -151],
            [-43, -108],
          ])
            disk(x, y, 24, '#0b1227', '#919cb5', 5);
          disk(-44, -154, 10, '#ffedc9');
          paw(0, 58, 1.23, -0.08, '#9eafce');
          path(
            'M-151 112 Q-214 -57 -132 -80 Q-77 -98 -78 -19 Q-50 72 -74 126 Q-118 199 -151 112Z',
            '#292c49',
            '#11192c',
            11,
          );
          path('M140 138 Q223 0 153 -41 Q93 -77 93 20 Q73 124 96 145Z', '#292c49', '#11192c', 11);
        },
        -206,
        266 + 46 * response,
        -0.135 - 0.11 * response,
      );
    },
    808 - 26 * response,
    436 - 0.5 * response,
    -0.054 + 0.026 * response,
    zoom,
  );
  shade(0, 666, 0, 900, '#090c1700', view.B > H + 0.1 ? '#080d20' : '#080d20e5');
  const alpha = enter(t, 0.336, 0.48);
  faded(alpha, () =>
    drawn(txt, 800, 773 + 18 * (1 - alpha), 97, '#f6efc8', '#080b1d', 8, 5, 0, Math.min(1310, view.w * 0.88)),
  );
  texture(0.2, 0, noise, 'soft-light');
}

// The headline is painted stroke by stroke instead of scaling a typeface.
function wildBrush(x, y, u, v, weight, seed, c) {
  const length = Math.hypot(u - x, v - y),
    rand = randomStream(seed);
  layer(
    () => {
      const k = weight;
      g.beginPath();
      g.moveTo(0, -k * 0.32);
      g.lineTo(length * 0.17, -k * 0.57);
      g.lineTo(length * 0.92, -k * 0.41);
      for (let j = 0; j < 10; j++) g.lineTo(length + rand() * 24, -k * 0.47 + k * 0.092 * j);
      g.lineTo(length * 0.5, k * 0.4);
      g.lineTo(-k * 0.11, k * 0.54);
      g.lineTo(-k * 0.02, k * 0.21);
      g.closePath();
      g.fillStyle = c;
      g.fill();
      for (let j = 0; j < 18; j++) {
        const a = rand() > 0.5 ? -1 : 1;
        const yy = a * (k * 0.32 + rand() * k * 0.22);
        seg(
          rand() * k * 0.34,
          yy,
          length + rand() * k * 0.5,
          yy + 5 - 10 * rand(),
          c,
          0.75 + 3 * rand(),
          'butt',
        );
      }
    },
    x,
    y,
    Math.atan2(v - y, u - x),
  );
}
function brushWord(i, c) {
  if (i === 0) {
    wildBrush(-255, -51, 230, -105, 86, 19, c);
    path(
      'M-38 -297 Q39 -289 88 -273 Q64 -125 11 -10 Q-55 187 -315 241 Q-165 145 -112 43 Q-37 -103 -38 -297Z',
      c,
    );
    path('M7 -79 Q92 48 291 158 L214 248 Q50 143 -35 -18Z', c);
    wildBrush(-29, -285, 66, -287, 24, 66, c);
    for (let j = 0; j < 9; j++)
      path('M' + (-44 + j * 0.4) + ' -268 Q-32 87 -291 ' + (213 + j * 4), null, c, 3);
    wildBrush(58, 12, 256, 186, 35, 92, c);
  } else {
    wildBrush(-194, -230, -225, 180, 63, 67, c);
    path('M-218 66 L-191 182 Q-207 222 -309 277 Q-254 164 -245 72Z', c);
    wildBrush(-211, -226, -62, -244, 64, 12, c);
    wildBrush(-71, -263, -94, 180, 69, 26, c);
    path('M-127 139 L-53 142 L-66 202 L-93 236 L-185 133 L-125 162Z', c);
    for (let j = 0; j < 2; j++) wildBrush(-193, -90 + j * 114, -102, -108 + j * 114, 44, 20 + j, c);
    wildBrush(20, -235, 1, 100, 67, 4, c);
    wildBrush(-3, -229, 208, -251, 61, 6, c);
    wildBrush(205, -273, 183, 86, 67, 8, c);
    wildBrush(25, -77, 183, -90, 56, 9, c);
    wildBrush(12, 55, 196, 39, 47, 10, c);
    wildBrush(-38, 192, 274, 157, 72, 14, c);
  }
}
function insolent(t, [txt]) {
  const a = ramp(t, 0.021, 0.15),
    b = ramp(t, 0.131, 0.26),
    shake = appearance.strength * Math.exp(-10 * Math.max(0, t - 0.227)) * b;
  fill('#ee4024');
  const rnd = randomStream(416);
  for (let i = 0; i < 113; i++) {
    const angle = rnd() * twopi,
      dx = 468 + rnd() * 450;
    layer(
      () => path('M' + dx + ' 0 L1340 -21 L1180 32Z', appearance.background ? (i % 3 ? '#23061626' : '#ffffff29') : i % 3 ? '#bc2b1e' : '#ff7343'),
      800,
      427,
      angle,
      1.16 - shake * 0.14,
      0.9,
    );
  }
  printdots(0.16);
  const defaultTitle = txt === '大胆' && !appearance.font;
  layer(
    () => {
      for (let i = 0; i < 58; i++) {
        const tx = view.x + rnd() * (view.w + 60),
          ty = view.y + rnd() * (view.h + 20);
        disk(tx, ty, 1 + rnd() ** 4 * 14, rnd() < 0.82 ? '#241818' : '#fff5c9');
      }
      for (let i = 0; i < 2; i++) {
        const q = i ? b : a;
        if (q < 0.01) continue;
        const k = 1 + 1.29 * (1 - q) ** 4 - 0.044 * Math.sin(q * pi);
        layer(
          () => {
            if (defaultTitle) {
              layer(() => brushWord(i, '#ffebaf'), -12, -11);
              brushWord(i, appearance.textColor || '#1c1216');
            } else {
              const n = [...txt].length,
                s = Math.ceil(n / 2),
                part = i ? [...txt].slice(s).join('') : [...txt].slice(0, s).join('');
              drawn(
                part,
                n === 1 && !tall ? 318 : 0,
                0,
                n > 2 ? 302 : 535,
                '#211515',
                '#ffedbe',
                13,
                8,
                0,
                604,
              );
            }
          },
          tall ? 780 : i ? 1122 : 481,
          tall ? ([...txt].length === 1 ? 483 : i ? 809 : 172) : i ? 474 : 493,
          i ? 0.013 : -0.03,
          k,
          k,
          clamp(q * 3),
        );
      }
      const q = pop(ramp(t, 0.24, 0.373), 0.85);
      layer(
        () => {
          box(-67, -67, 134, 134, 12, '#211517');
          box(-56, -56, 112, 112, 6, null, '#fee4a7', 4);
          paw(0, 3, 1.7, 0.1, '#fee6aa');
        },
        tall ? 1140 : 1423,
        tall ? -89 : 158,
        0.158,
        q,
      );
    },
    t > 0.23 ? 12 * Math.sin(t * 145) * shake : 0,
    33 * Math.sin(147 * t) * shake,
    -0.048 - 0.02 * shake,
  );
  flash(838, 453, 954, ramp(t, 0.21, 0.47), '#ffeba2', 24, 0.52);
  texture(0.36, 0, noise, 'multiply', 1.04);
  texture(0.26, 0, noise, 'soft-light');
}
function stuck(t, [s, working, failed, task]) {
  fill('#7fa2da');
  const v = ramp(t, 0.33, 0.64),
    err = t > 0.74;
  const rnd = randomStream(507);
  for (let j = 0; j < 11; j++) {
    const x = view.x + rnd() * view.w,
      y = view.y + 80 + rnd() * view.h,
      k = 0.54 + rnd();
    layer(
      () => {
        rect(-95, -31, 88, 21, '#b3d0fe');
        rect(-60, -52, 57, 23, '#dce6ff');
        rect(-46, -76, 38, 29, '#dce6ff');
        rect(-24, -52, 71, 45, '#dce6ff');
        rect(18, -29, 61, 21, '#dce6ff');
        rect(-113, -9, 223, 16, '#dce6ff');
      },
      x - t * 42,
      y,
      0,
      k,
    );
  }
  const q = pop(ramp(t, 0, 0.202), 0.9);
  layer(
    () => {
      rect(-538 + 18, -313 + 23, 1076, 626, '#1b2143');
      rect(-538, -313, 1076, 626, '#11172e');
      rect(-528, -303, 1056, 606, '#fffdef');
      rect(-518, -293, 1036, 586, '#dedbd1');
      rect(-509, -286, 1018, 67, '#153ca2');
      text(task, -477, -240, 37, '#fffce7', 800, mono);
      rect(444, -274, 44, 43, '#fffadf');
      seg(454, -264, 478, -240, noir, 6, 'butt');
      seg(454, -240, 478, -264, noir, 6, 'butt');
      layer(
        () => {
          rect(-94, -94, 188, 144, noir);
          rect(-83, -83, 166, 122, '#fffce9');
          rect(-69, -72, 138, 91, '#142e44');
          rect(-32, 48, 64, 18, noir);
          rect(-63, 61, 126, 12, noir);
          for (let s of [-1, 1])
            if (err) {
              seg(s * 34 - 14, -52, s * 34 + 12, -28, '#ff9375', 8, 'butt');
              seg(s * 34 + 12, -52, s * 34 - 14, -28, '#ff9375', 8, 'butt');
            } else rect(s * 34 - 8, -53, 14, 28, '#bff973');
          rect(-16, -8, 32, 8, err ? '#ff9375' : '#bff973');
          if (err)
            for (let n = 0; n < 3; n++) {
              const j = (t * 2.6 + n / 3) % 1;
              rect(-28 + n * 26 + Math.sin(t * 17 + n) * 11, -91 - 73 * j, 11, 18, '#625b62');
            }
        },
        -348,
        -46,
        0,
        0.86,
      );
      const font = Math.min(69, (69 * 494) / Math.max(1, measure(s, 69, 800)));
      text(s, -214, -47 + font * 0.35, font, noir, 800, sans, 'left', 498);
      text(
        (err ? '99' : Math.round(99 * out(ramp(t, 0.04, 0.734)))) + '%',
        460,
        -14,
        63,
        err ? '#d52c2c' : noir,
        700,
        mono,
        'right',
        164,
      );
      rect(-443, 70, 886, 85, noir);
      rect(-433, 80, 866, 65, '#fffdf7');
      const blocks = Math.floor(22 * out(ramp(t, 0.04, 0.72)));
      for (let j = 0; j < blocks; j++) rect(-425 + 39 * j, 87, 31, 51, err ? '#eb6342' : '#214ada');
      const content = err ? failed : working;
      text(content, 7, 246, 42, err ? '#9a3227' : '#445376', 600, sans, 'center');
      if (err && Math.floor(t * 4) % 2 === 1)
        rect(32 + measure(content, 42, 600) * 0.5, 208, 22, 43, '#9a3227');
    },
    800 + (err ? Math.sin(t * 115) * 6 * Math.exp(-8 * (t - 0.74)) : 0),
    450,
    0,
    q,
    q,
  );
  scan(0.075);
}
function caw(t) {
  fill(paint(0, 0, 0, H, ['#e5edf1', '#fff7d9']));
  const p = ramp(t, 0, 1.9),
    x = view.x - 180 + (view.w + 340) * p,
    y = 316 + 67 * Math.sin(p * 6.28);
  g.save();
  g.translate(view.x, view.B - H);
  g.scale(view.w / W, 1);
  for (let j = 0; j < 4; j++) {
    const xx = j * 512 + 79;
    path(
      'M' +
        (xx - 159) +
        ' 820 Q' +
        xx +
        ' 600 ' +
        (xx + 227) +
        ' 777 L' +
        (xx + 282) +
        ' 901 H' +
        (xx - 260) +
        'Z',
      '#e5e5c4',
    );
  }
  path('M0 823 Q268 751 563 814 T1100 790 Q1344 749 1600 800 V900 H0Z', '#b4bb99');
  for (let i = 0; i < 4; i++) {
    const tx = 140 + i * 447,
      ty = 580 + 74 * i;
    layer(
      () => {
        seg(0, 0, 0, 367, '#485359', 22);
        seg(-85, 20, 83, 20, '#485359', 17);
        for (let j = 0; j < 3; j++) seg(-66 + j * 66, 16, -66 + j * 66, -6, '#485359', 8);
      },
      tx,
      ty,
      0,
      1 - i * 0.06,
    );
    path(
      'M' + tx + ' ' + ty + ' q 183 131 447 74 M' + (tx + 59) + ' ' + ty + ' q 213 145 447 74',
      null,
      '#485359',
      4,
    );
  }
  g.restore();
  const x1 = x - 65;
  for (let j = 0; j < 3; j++) {
    const tt = ramp(t, 0.36 + 0.134 * j, 0.45 + 0.134 * j);
    disk(x1 - 178 - 96 * j, y + 35, 16 * tt, noir);
  }
  layer(
    () => {
      const dy = Math.sin(15 * t),
        beak = -1 + 11 * (Math.sin(pi * ramp(t, 0.404, 0.564)) + Math.sin(pi * ramp(t, 1.141, 1.345)));
      layer(
        () => path('M-53 -3 Q-104 -71 -84 -159 Q-15 -83 47 -9Z', '#394155', noir, 6),
        7,
        -2,
        0.27 + 0.45 * dy,
        0.8,
        dy * 0.9,
      );
      path('M-52 15 L-149 7 L-129 49 L-145 65 L-36 47Z', noir);
      ellipse(-5, 9, 101, 54, -0.075, noir);
      disk(67, -25, 61, noir);
      disk(82, -39, 16, '#fffdf6');
      disk(88, -41, 5, noir);
      path('M108 -37 L187 -11 L103 -5Z', '#e6ae38', noir, 7);
      layer(() => path('M0 0 L71 11 L-1 23Z', '#e6ae38', noir, 7), 102, -11, beak * 0.03);
      path('M-26 44L-54 76L-89 67M13 50L-7 82L-33 77', null, noir, 8);
      layer(
        () =>
          path(
            'M8 12 Q-51 22 -87 -16 Q-126 -58 -122 -147 L-81 -106 L-75 -141 Q-27 -121 -21 -65 L-10 -102 Q16 -68 10 8Z',
            '#292f42',
            noir,
            8,
          ),
        -12,
        2,
        0.2 + 0.13 * dy,
        1,
        dy * 0.93,
      );
    },
    x,
    y,
    -0.1,
    1.04,
  );
  texture(0.16, 0, noise, 'multiply', 1.35);
}
function rolling(t, [word]) {
  fill('#f46438');
  const q = enter(t, 0, 0.17);
  for (let j = Math.floor(view.y / 208); j < Math.ceil(view.B / 208) + 1; j++) {
    const y = 70 + j * 208;
    const cell = Math.max(1, measure(word, 190, 850));
    if (word.trim())
      text(
        word.repeat(Math.min(80, Math.ceil((view.w + 1700) / cell))),
        view.x - 795 + (j % 2 ? 1 : -1) * t * 217,
        y,
        190,
        '#ffca52',
        850,
        sans,
      );
  }
  layer(
    () => {
      disk(0, 16, 305, noir, noir, 23);
      disk(0, 0, 305, paint(0, -294, 10, 268, ['#fff15a', '#ffb322']), noir, 21);
      ellipse(-130, -202, 69, 17, -0.52, '#fff6a7');
      for (const s of [-1, 1]) {
        layer(
          () => {
            path('M158 -166 L56 -107 L167 -61', null, noir, 33);
            ellipse(220, -4, 41, 18, 0.07, '#ff8546');
            const fall = (t * 3.6 + (s < 0 ? 0.27 : 0)) % 1;
            layer(
              () => {
                path('M-38 -7 Q0 -38 53 -39 Q32 -6 18 20 Q5 52 -34 44 Q-71 34 -38 -7Z', '#78eaff', noir, 11);
                ellipse(-25, 10, 14, 8, -0.7, '#fff');
              },
              251 + 178 * fall,
              -28 + 317 * fall * fall,
              0.18 - fall * 1.1,
              1.29 - fall * 0.23,
            );
          },
          0,
          0,
          0,
          s,
          1,
        );
      }
      const mouth = 'M-194 -8 Q0 45 195 -8 Q183 206 7 224 Q-173 228 -194 -8Z';
      g.save();
      g.clip(new Path2D(mouth));
      fill('#3d1524');
      rect(-203, -20, 413, 270, '#3d1524');
      ellipse(40, 227, 169, 105, -0.16, '#ff5b54');
      path('M-203 -23 L195 -27 L165 46 Q-8 94 -187 43Z', '#fffdf3');
      g.restore();
      path(mouth, null, noir, 19);
    },
    800 + 16 * Math.sin(t * 38),
    459 - 51 * Math.abs(Math.sin(t * 9)),
    0.16 * Math.cos(11 * t),
    q * (1 + 0.03 * Math.sin(t * 37)),
    q * (1 - 0.024 * Math.sin(t * 37)),
  );
  texture(0.11, t);
}
function rewind(t, [s, label]) {
  const u = clamp(t / 1.45),
    y = Math.floor(24 * t),
    rr = randomStream(y + 210);
  field(1.42 - 0.39 * ease(u), 0.55, 0.51, 0.4);
  for (let i = 0; i < 16; i++) {
    const ty = view.y + rr() * view.h,
      th = rr() * 18;
    rect(view.x - 5, ty, view.w + 10, th, i % 2 ? '#acdade44' : '#201e393f');
    rect(view.x + rr() * view.w, ty + th, rr() * view.w, 4, i % 2 ? '#fe5a7299' : '#43dffd99');
  }
  texture(0.21, t, noise, 'soft-light', 1.78);
  const h = view.y + ((t * 1730) % (view.h + 200)) - 90;
  rect(view.x, h, view.w, 65, '#efefff48');
  texture(0.16, t, fizz, 'source-over', 2);
  const a = pop(ramp(t, 0, 0.166), 0.72);
  layer(
    () => {
      for (let k of [-1, 1]) {
        layer(
          () => path('M-54 0L48 -65L48 65Z', k === 1 && y % 10 > 4 ? '#fff9a9' : '#fffef4', null),
          k * 61,
          0,
          0,
          1,
        );
      }
      drawn(s, 0, 226, 165, '#fffdee', '#0f1731', 18, 11, 0, 1260);
    },
    804 + (y % 6 ? 0 : 20),
    310,
    0.004 * Math.cos(t * 42),
    a,
  );
  text(label, view.x + 73, view.y + 110, 56, '#fff5e3', 650, mono, 'left', 470);
  const f = 2264 - Math.floor(t * 169);
  text(
    '00:01:' + String(Math.floor(f / 30) % 60).padStart(2, '0') + ':' + String(f % 30).padStart(2, '0'),
    view.R - 86,
    view.B - 66,
    53,
    '#fff5e3',
    600,
    mono,
    'right',
  );
  scan(0.19);
}
