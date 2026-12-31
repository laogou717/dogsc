// In-video calls to action, drawn over the source image.  The lower subtitle area stays free.
const likePath =
  'M-16 -26 C-10 -32 5 -44 6 -69 C7 -84 35 -77 34 -53 Q34 -41 27 -28 L54 -28 C68 -28 75 -18 72 -5 L62 42 Q59 55 44 55 H2 Q-3 55 -17 51Z M-52 -26 H-35 V55 H-53 Q-64 55 -64 44 V-16 Q-64 -26 -52 -26Z';
const favPath =
  'M-8 -60 Q0 -77 9 -59 L25 -25 L61 -20 Q81 -16 66 -2 L39 24 L45 60 Q48 78 32 70 L0 52 L-32 70 Q-48 78 -45 60 L-39 24 L-66 -2 Q-81 -16 -61 -20 L-25 -25Z';
const heartPath =
  'M0 66 C-9 59 -71 18 -71 -18 C-71 -68 -20 -78 0 -47 C24 -78 71 -66 71 -19 C71 14 14 56 0 66Z';
function badge(i, c, l, w = 5, highlights = false) {
  const im = chosenImage(appearance.badges[i]);
  if (im) {
    const scale = 146 / Math.max(im.naturalWidth, im.naturalHeight);
    const a = im.naturalWidth * scale, b = im.naturalHeight * scale;
    g.drawImage(im, -a/2, -b/2, a, b);
    return;
  }
  if (i === 0) layer(() => path(likePath, c, l, w), -1, 7, 0, 0.94);
  if (i === 1) {
    disk(0, 0, 66, c, l, w);
    if (c) disk(0, 0, 53, null, '#ffffff9e', 3);
    const mark = c ? (highlights ? '#a56505' : c === '#fff' ? '#fb9931' : '#ffffff') : l;
    path('M-28 -23 L26 -30 M-23 22 V-7 H24 V23 H16 M0 -23 V32', null, mark, 9);
  }
  if (i === 2) layer(() => path(favPath, c, l, w), 0, -5, 0, 0.98);
  if (highlights && i === 0) path('M-45 -8V5M12 -31L17 -43', null, '#ffffffcf', 8);
  if (highlights && i === 2) path('M-42 -4L-17 -9L-5 -31', null, '#fff8bc', 8);
}
function rgbSticker(i, top, bottom, outline = '#14172e') {
  layer(() => badge(i, bottom, outline, 12), 0, 12);
  badge(i, top, outline, 10, true);
}
function cursorArt(press) {
  const p = 'M0 0L12 86L32 65L51 101L68 91L48 55L76 54Z';
  const k = 1 - 0.14 * press;
  layer(() => shadow('#0914333b', 8, 0, 7, () => path(p, '#fff', '#152339', 6)), 0, 0, -0.16, k);
}
function fireworks(x, y, u, r, seed) {
  if (u <= 0 || u >= 1) return;
  const rand = randomStream(201 + seed),
    cols = ['#ff547e', '#fff6a4', '#ffdf4c', '#5dfaea', '#fff', '#71aaff'];
  layer(
    () => {
      for (let j = 0; j < 28; j++) {
        const a = (twopi * (j + rand())) / 28,
          b = (0.32 + rand() * 0.68) * r,
          rx = Math.cos(a) * b,
          ry = Math.sin(a) * b;
        const k = out(u) * 0.93 + 0.07,
          dy = 231 * u * u - 201 * u,
          spin = rand() * 13 * u + rand() * 3,
          sz = (0.54 + rand() * 0.9) * Math.min(1, (1 - u) * 3);
        layer(
          () => {
            const color = cols[j % 6];
            if (j % 4 === 1) star(0, 0, 17, color);
            else if (j % 4 === 2) disk(0, 0, 6, color);
            else box(-6, -11, 12, 22, 2, color);
          },
          k * rx,
          k * ry + dy,
          spin,
          sz * (0.15 + 0.85 * Math.abs(Math.cos(spin))),
          sz,
        );
      }
    },
    x,
    y,
  );
}
function holdThree(t, [hint, success, ...names]) {
  field();
  const totalPress = ramp(t, 0.467, 1.457),
    activate = ramp(t, 1.457, 1.685),
    tail = ease(ramp(t, 2.735, 3.174));
  const pressed = enter(t, 0.431, 0.55) * (1 - enter(t, 1.46, 1.56));

  for (let j = 0; j < 3; j++) {
    const hit = 1.46 + j * 0.069,
      p = pop(ramp(t, 0.03 + j * 0.074, 0.354 + j * 0.074), 1.06),
      b = ramp(t, hit, hit + 0.31);
    const x = 211 + 212 * j,
      cy = 608;
    const amp = 1 + 0.194 * Math.sin(b * twopi) * (1 - b) ** 0.81;
    const scale = p * amp * (1 - (j ? 0 : 0.1 * pressed));
    const y = cy - 44 * Math.sin(b * pi) + (1 - p) * 125 + tail * 322;
    layer(
      () => {
        const bg0 = ['#ff6391', '#ffc64d', '#2ddfc6'][j],
          bg1 = ['#e72e69', '#ff9632', '#14b897'][j];
        shadow('#07163966', 23, 0, 9, () => disk(0, 0, 88, '#fff'));
        if (t < hit && totalPress > 0) {
          disk(0, 0, 79, '#ffe6f0');
          g.beginPath();
          g.arc(0, 0, 81, -half, -half + twopi * totalPress);
          stroke(appearance.accent || '#fd538d', 10);
        }
        if (t >= hit) disk(0, 0, 79, appearance.accent || paint(0, -66, 0, 66, [bg0, bg1]));
        const angle = b ? Math.sin(b * twopi) * 0.28 : 0.027 * Math.sin(1.4 * t + j);
        layer(() => badge(j, b ? '#fff' : null, b ? null : '#28314c', 9), 0, 0, angle, 0.695);
        shadow('#0f1b38d5', 10, 0, 2, () => drawn(names[j], 0, 130, 41, '#fff', '#0c2235b3', 5, 1, 0, 165));
      },
      x,
      y,
      0,
      scale,
      scale,
      1 - tail,
    );
    fireworks(x, cy, ramp(t, hit, hit + 0.86), 175, 4 * j);
  }
  const source = enter(t, 0.152, 0.435),
    leave = ease(ramp(t, 1.5, 1.86));
  layer(
    () => cursorArt(pressed),
    224 + 217 * (1 - source) + 84 * leave,
    613 + 323 * (1 - source) + 329 * leave,
    0,
    0.96,
    0.96,
    source * (1 - leave),
  );
  if (t < 1.58) {
    const r = pop(ramp(t, 0.21, 0.49), 1.2) * (1 - ramp(t, 1.43, 1.58));
    layer(
      () => {
        path('M-24 35 L-4 57 L19 34Z', '#fff3aa');
        box(-147, -37, 294, 74, 34, '#fff3aa');
        text(hint, 0, 14, 37, '#302230', 800, sans, 'center', 260);
      },
      249,
      439 + 6 * Math.sin(t * 8),
      -0.06,
      r,
    );
  } else {
    const s = pop(ramp(t, 1.57, 1.936), 1.6);
    layer(
      () => drawn(success, 0, 0, 70, '#fff3a3', '#18284a', 11, 5, -0.092, 660),
      436,
      421 - 11 * s + tail * 95,
      0,
      s,
      s,
      1 - tail,
    );
  }
}
function tapThree(t) {
  field();
  const p = pop(ramp(t, 0.018, 0.33), 0.92),
    exit = ease(ramp(t, 2.48, 2.859));
  layer(
    () => {
      shadow('#030c2850', 42, 0, 12, () => box(-326, -78, 652, 156, 78, '#fffffffa'));
      for (let i = 0; i < 3; i++) {
        const hit = 0.54 + 0.528 * i,
          k = ramp(t, hit, hit + 0.301);
        const x = (i - 1) * 207;
        if (i < 2) seg(x + 103, -26, x + 103, 26, '#e6eaf2', 3);
        if (k > 0) disk(x, 0, 60 * pop(k, 1.3), '#e4efff');
        const size = 0.573 * (1 + 0.2 * Math.sin(k * twopi));
        layer(
          () => badge(i, k ? (appearance.accent || '#1468ef') : null, k ? null : '#252f43', 9),
          x,
          -1,
          k ? -0.14 * Math.sin(k * twopi) : 0,
          size,
        );
        flash(x, 0, 88, k, '#3291ff', 10, 0.59, 0.3);
      }
      const a = enter(t, 0.23, 0.52),
        b = ease(ramp(t, 0.68, 1.05)) + ease(ramp(t, 1.189, 1.584));
      const hover = -54 * Math.sin(b * pi) ** 2,
        z = ease(ramp(t, 1.83, 2.28));
      const press = Math.max(
        ...[0, 1, 2].map((j) => Math.max(0, 1 - Math.abs(t - 0.54 - 0.528 * j) / 0.126)),
      );
      layer(
        () => cursorArt(press),
        -193 + (1 - a) * 64 + b * 207 + 116 * z,
        7 + hover + 201 * (1 - a) + 224 * z,
        0,
        0.833,
        0.833,
        a * (1 - z),
      );
    },
    425,
    647 + (1 - p) * 362 + exit * 265,
    0,
    0.96 + 0.04 * p,
    0.96 + 0.04 * p,
    p * (1 - exit),
  );
}
function thumbUp(t, [s]) {
  field();
  const a = pop(ramp(t, 0.034, 0.391), 1.54),
    exit = ease(ramp(t, 1.395, 1.809));
  const turn = ramp(t, 0.41, 0.79),
    x = 238,
    y = 589 + 313 * (1 - a) + 309 * exit;
  layer(
    () => {
      const popUp = pop(ramp(t, 0.394, 0.693), 1.74);
      flash(0, 0, 280, ramp(t, 0.38, 0.744), ['#fff', '#ffcb55'], 13, 0.36);
      layer(
        () => {
          shadow('#0c152743', 12, 0, 5, () => {
            layer(() => badge(0, '#fff', '#fff', 25), 0, 6);
            badge(0, '#fff', '#fff', 24);
          });
          rgbSticker(0, '#ff5576', '#ce2850');
        },
        0,
        0,
        -0.155 - 0.221 * Math.sin(turn * twopi),
        1.52 + 0.27 * Math.sin(turn * pi),
      );
      const w = measure(s, 123, 900, latin),
        sz = Math.min(123, (123 * 326) / Math.max(1, w));
      layer(
        () => drawn(s, 0, 0, sz, '#ffd949', noir, 14, 8, -0.16, 330, latin),
        171 + Math.max(0, Math.min(326, w) - 151) * 0.5,
        -78 + 71 * (1 - popUp),
        0,
        popUp,
      );
    },
    x,
    y,
    0,
    a,
    a,
    1 - exit,
  );
  for (let i = 0; i < 7; i++) {
    const r = ramp(t, 0.41 + i * 0.094, 1.04 + i * 0.093);
    if (r === 0 || r === 1) continue;
    const j = 0.51 + 0.13 * Math.sin(i * 2),
      k = j * Math.sin(pi * r) ** 0.6;
    layer(
      () => path(heartPath, i % 3 ? '#ff577e' : '#ffc840', noir, 10),
      x + 22 + 174 * Math.sin(i * 6.95 + 0.93) * Math.sin(r * pi * 0.75),
      y - 96 - 339 * r,
      Math.sin(i + t) * 0.46,
      k,
    );
  }
}

function twoCoins(t, [label]) {
  field();
  const enterBox = pop(ramp(t, 0.01, 0.28), 1.09),
    outBox = ease(ramp(t, 1.82, 2.16));
  const hits = [0.596, 1.074];
  const flex = hits
    .map((v) => ramp(t, v, v + 0.226))
    .reduce((a, u) => a + 0.096 * Math.sin(u * twopi) * (1 - u), 0);
  layer(
    () => {
      layer(
        () => {
          box(-151, -57, 302, 150, 35, '#405dea', noir, 10);
          path('M-151 -35L-125 -102Q-120 -119 -93 -119H92Q116 -119 125 -102L151 -35Z', '#acdcff', noir, 10);
          box(-96, -96, 193, 31, 14, noir);
        },
        0,
        0,
        0,
        1 + flex,
        1 - flex,
      );
      for (let i = 0; i < 2; i++) {
        let hit = hits[i],
          p = ramp(t, hit - 0.48, hit + 0.098);
        if (p === 0 || p === 1) continue;
        const k = (1 - i * 2) * Math.sin(pi * p) * 92;
        const squeeze = Math.abs(Math.cos(2 * twopi * p + 1.68));
        clipped(-256, -650, 510, 569, () => {
          layer(
            () => {
              disk(9, 3, 68, '#ffa719', noir, 8);
              badge(1, '#ffd642', noir, 9, true);
              star(-38, -44, 23, '#fffae4', 0.34);
            },
            k,
            -279 - 151 * Math.sin(pi * p) + 294 * p * p,
            -0.32 * (1 - p),
            (0.24 + 0.76 * squeeze) * 0.952,
            0.97,
            clamp(6 * p),
          );
        });
      }
      layer(
        () => {
          box(-151, -49, 302, 152, 32, paint(0, -50, 0, 89, ['#607dfa', '#3954d7']), noir, 10);
          seg(-124, -31, 119, -31, '#91c1ff', 6);
          drawn(label, -46, 18, 61, '#fff', noir, 5, 3, 0, 142);
          const n = Number(t >= hits[0]) + Number(t >= hits[1]);
          const u = pop(ramp(t, n ? hits[n - 1] : 0, (n ? hits[n - 1] : 0) + 0.17), 2);
          layer(() => drawn('×' + n, 0, 0, 62, '#fff36b', noir, 6, 4, -0.05, 96, latin), 73, 18, 0, u);
        },
        0,
        0,
        0,
        1 + flex,
        1 - flex,
      );
      for (let i = 0; i < 2; i++)
        flash(0, -81, 248, ramp(t, hits[i], hits[i] + 0.28), ['#ffd841', '#fff'], 13, 0.56);
      fireworks(0, -81, ramp(t, 1.07, 1.77), 247, 5);
    },
    279,
    633 + 288 * (1 - enterBox + outBox),
    -0.046,
    enterBox,
    enterBox,
    1 - outBox,
  );
}
function keepIt(t, [s]) {
  field();
  const p = pop(ramp(t, 0, 0.304), 0.849),
    stamp = pop(ramp(t, 0.206, 0.736), 0.86),
    a = enter(t, 0.495, 0.845);
  const clear = ease(ramp(t, 1.748, 2.113)),
    sz = Math.min(665, measure(s, 48, 800) + 111);
  layer(
    () => {
      clipped(32, -90, sz * a, 185, () => {
        shadow('#1a162544', 17, 7, 4, () => box(33, -58, sz, 118, 22, '#fff7cf', noir, 6));
        text(s, 107, 18, 48, '#1d1c2f', 800, sans, 'left', sz - 101);
      });
      layer(
        () => {
          box(-85, -90, 156, 191, 19, '#225b61', noir, 8);
          box(-79, -94, 143, 39, 15, '#fff9e9', noir, 6);
          box(-86, -65, 157, 176, 17, '#51d5b6', noir, 9);
          seg(-57, -57, -57, 98, '#228b85', 5);
          path('M16 -87H48V-12L31 -26L16 -12Z', '#fc724a', noir, 7);
          const u = 0.82 + 0.27 * (1 - stamp);
          layer(
            () => rgbSticker(2, '#ffdc4f', '#ec8c1d'),
            18 + 62 * (1 - stamp),
            13 - 248 * (1 - stamp),
            0.11 + 1.72 * (1 - stamp),
            u,
            u,
            stamp * 3,
          );
          flash(14, 7, 196, ramp(t, 0.488, 0.82), ['#fff', '#ffcc39'], 16, 0.19);
          star(44, -40, 26 * Math.sin(pi * ramp(t, 0.72, 1.28)), '#fff', 0.1);
        },
        0,
        0,
        -0.158 - 0.093 * (1 - p),
      );
    },
    191 - (1 - p) * 346 - clear * (sz + 254),
    622,
    0,
    1,
    1,
    p * (1 - clear),
  );
}
function littleBell(x, y, t) {
  const q = ramp(t, 1.56, 2.23),
    scale = pop(ramp(t, 1.44, 1.657));
  const s = Math.sin(q * 6 * pi) * (1 - q) ** 1.5;
  layer(
    () => {
      disk(0, -24, 8, '#9b611d');
      disk(-11 * s, 19, 9, '#ae6b06');
      path(
        'M-26 15Q-19 9 -19 -5C-20 -31 19 -31 19 -5 Q19 9 26 15 Q32 19 23 20H-23Q-31 18 -26 15Z',
        '#ffd657',
        '#734b16',
        3.7,
      );
      path('M-10 -6Q-9 -12 -4 -13', null, '#fff9da', 5);
      faded(Math.sin(pi * q), () => path('M-32 -17Q-39 -6 -35 6 M31 -17 Q38 -5 35 5', null, '#c28204', 4));
    },
    x,
    y,
    0.55 * s,
    scale,
  );
}
function followMe(t, [name, line, follow, confirmed]) {
  field();
  const p = pop(ramp(t, 0.031, 0.42), 0.843),
    leave = ease(ramp(t, 2.52, 2.91)),
    press = ramp(t, 1.034, 1.242);
  const on = t > 1.108,
    swell = 1 - 0.113 * Math.sin(pi * press);
  layer(
    () => {
      shadow('#10172c66', 22, 0, 7, () => box(-374, -94, 748, 188, 94, '#fff'));
      layer(
        () => {
          disk(0, 0, 73, '#ffda63');
          g.save();
          g.beginPath();
          g.arc(0, 0, 73, 0, twopi);
          g.clip();
          const im = chosenImage(appearance.picture);
          if (im) imageFit(im, -73, -73, 146, 146);
          else layer(() => shiba(t, 'tiny'), -4, 19, -0.11, 0.174);
          g.restore();
        },
        -277,
        0,
      );
      text(name, -176, -5, 48, '#151a29', 800, sans, 'left', 262);
      text(line, -176, 42, 28, '#636679', 560, sans, 'left', 276);
      layer(
        () => {
          box(-109, -44, 218, 88, 44, on ? '#f0f2f7' : (appearance.accent || '#fd476e'));
          if (on) {
            text(confirmed, -21, 12, 33, '#425069', 710, sans, 'center', 137);
            littleBell(62, -3, t);
          } else {
            seg(-65, 0, -30, 0, '#fff', 5);
            seg(-47, -17, -47, 17, '#fff', 5);
            text(follow, 26, 13, 37, '#fff', 800, sans, 'center', 114);
          }
        },
        227,
        -1,
        0,
        swell,
      );
      const move = enter(t, 0.64, 1.047),
        away = ease(ramp(t, 1.21, 1.689));
      layer(
        () => cursorArt(Math.sin(press * pi)),
        239 + 162 * (1 - move) + 64 * away,
        10 + 251 * (1 - move) + 200 * away,
        0,
        0.85,
        0.85,
        move * (1 - away),
      );
      flash(232, 0, 130, ramp(t, 1.1, 1.39), '#fa6088', 12, 0.52);
    },
    463,
    633 + 393 * (1 - p) + 386 * leave,
    0,
    1,
    1,
    p * (1 - leave),
  );
}
