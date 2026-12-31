// A bright travel film, an editorial lower third and a strip of typed paper.
const trail = points((x) => [
  x * 1,
  -Math.sin(x * 2.67) * 24 - 12 * x + 1.5 * Math.sin(14 * x) + 0.65 * Math.sin(79 * x),
]);
function opening(t, [title, sub, series, number]) {
  const exit = ease(ramp(t, 3.28, 3.92)),
    inky = enter(t, 0.1, 0.68) * (1 - exit);
  field(1.075 - 0.075 * out(t / 4), 0.64, 0.53, 0.02);
  faded(inky, () => {
    shade(30, 590, 1170, 350, 'rgba(0,21,46,.44)', 'rgba(4,16,49,0)');
    shade(510, 820, 550, 155, 'rgba(2,18,44,.3)', 'rgba(3,21,35,0)');
  });
  const left = 108,
    spaced = [...title],
    size = Math.min(201, 808 / Math.max(1, spaced.length));
  const adv = size * 1.013,
    ww = adv * spaced.length;
  layer(
    () => {
      const mark = pop(ramp(t, 0.17, 0.74), 1.28);
      layer(
        () => {
          disk(0, 0, 28, '#ff6529');
          path('M-20 9 L-8 -8 L-4 -3 L3 -14 L21 9 L7 9 L0 0 L-2 3 L3 9Z', '#fff8dc');
        },
        32,
        305,
        -0.5 * (1 - mark),
        mark,
      );
      clipped(78, 273, 400 * enter(t, 0.33, 0.94), 66, () => {
        text(series, 79, 317, 32, '#fff9e5', 600, sans, 'left', 180);
        seg(275, 305, 320, 305, '#fff9e5', 2.5);
        text(number, 343, 317, 32, '#fff9e5', 550, mono, 'left', 101);
      });
      spaced.forEach((char, i) => {
        const q = enter(t, 0.27 + i * 0.077, 0.97 + i * 0.077);
        clipped(i * adv - 7, 354, adv + 13, 230, () => {
          text(char, i * adv - 8, 536 + 246 * (1 - q), size, '#fffdf2', 900, sans, 'left', adv + 4);
        });
      });
      const pathT = enter(t, 0.92, 1.65),
        loc = ww * 0.48;
      layer(
        () => {
          handLine(
            trail.map(([x, y]) => [x * loc, y * 0.63]),
            pathT,
            '#ff6826',
            15,
            0.78,
          );
          handLine(
            points((x) => [loc * (0.16 + 0.58 * x), 6 - 15 * x + Math.sin(17 * x) * 0.7]),
            ramp(t, 1.22, 1.52),
            '#ff6826',
            4,
            0.88,
          );
        },
        ww * 0.49,
        585,
        -0.015,
      );
      const q = enter(t, 1.01, 1.73);
      faded(q, () =>
        text(
          sub,
          6,
          635 + 24 * (1 - q),
          61,
          '#fff9e8',
          400,
          italic,
          'left',
          Math.max(570, ww - 0.5 * loc),
          'italic',
        ),
      );
    },
    left - 40 * exit,
    -64 * exit,
    0,
    1,
    1,
    1 - exit,
  );
  texture(0.065, t);
}
function profile(t, [name, role]) {
  const off = ease(ramp(t, 2.72, 3.38)),
    a = enter(t, 0.13, 0.64);
  field(1 + 0.097 * smooth(t / 3.5), 0.79, 0.57, 0.025);
  faded(a * (1 - off), () => shade(132, 940, 648, 488, 'rgba(1,14,19,.82)', 'rgba(1,21,44,0)'));
  const panelWidth = Math.max(
    440,
    Math.min(685, measure(name, 81, 800) + 236),
    Math.min(685, measure(role, 32, 500) + 180),
  );
  const r = a * (1 - off);
  layer(
    () => {
      const q = pop(ramp(t, 0.22, 0.73));
      layer(
        () => {
          box(0, 0, 108, 108, 30, appearance.accent || '#fd5e25');
          const im = chosenImage(appearance.picture);
          if (im) {
            g.beginPath();
            g.roundRect(0, 0, 108, 108, 30);
            g.clip();
            imageFit(im, 0, 0, 108, 108);
          } else paw(55, 58, 1.11, -0.22, '#fff8e1');
        },
        0,
        12,
        -0.22 * (1 - q),
        q,
      );
      const wipe = enter(t, 0.33, 0.9) * (1 - off);
      clipped(141, -18, panelWidth - 120, 164, () => {
        text(name, 144 + (wipe - 1) * panelWidth, 79, 81, '#fffff9', 800, sans, 'left', panelWidth - 155);
        text(
          role,
          148,
          134 + (1 - enter(t, 0.53, 0.94)) * 65,
          32,
          '#fffcf2',
          550,
          sans,
          'left',
          panelWidth - 151,
        );
      });
      const lx = 145,
        sw = enter(t, 0.64, 1.16);
      seg(lx, 97, lx + (panelWidth - lx) * sw, 97, 'rgba(255,255,255,.48)', 1.6);
      if (sw > 0) seg(lx, 97, lx + (panelWidth - lx) * sw * 0.22, 97, appearance.accent || '#ff6426', 4.4);
    },
    110 + (appearance.fromRight ? 1 : -1) * (1 - r) * 180,
    642,
    0,
    1,
    1,
    r,
  );
  // Handwritten leader, independent of the lower-third itself.
  faded(gone(t, 2.43, 2.75), () => {
    const q = enter(t, 0.88, 1.52);
    if (q <= 0) return;
    handLine(
      points((u) => [845 + 144 * u, 550 - 130 * u + 86 * u * u + 2 * Math.sin(u * 6.4)]),
      q,
      '#fffceb',
      6,
      0,
    );
    const p = enter(t, 1.13, 1.48);
    layer(() => path('M-27 -26 Q-15 -10 1 0 L-32 15', null, '#fffceb', 6), 991, 505, 0.03, p);
  });
  texture(0.052, t);
}
function keyTimes(str) {
  const v = Array.from(str),
    w = v.map((s, i) =>
      i === 0 ? 0 : /[，。？！、,.!？]/.test(v[i - 1]) ? 1.79 : 1 + 0.19 * Math.cos(2.3 * i),
    );
  const sum = w.reduce((a, b) => a + b, 0) || 1;
  let p = 0;
  return w.map((d) => 0.48 + (p += d) * Math.min(0.209, 1.99 / sum));
}
function typewriter(t, [str]) {
  field(1.34 + 0.027 * t, 0.43, 0.63, 0.1);
  const q = enter(t, 0.08, 0.52),
    exit = ease(ramp(t, 2.94, 3.53));
  const chars = [...str],
    beats = keyTimes(initial[keys[0]]);
  // Retain the keystroke rhythm when a different line replaces the example.
  const times = chars.map((_, i) => {
    const j = (i * (beats.length - 1)) / Math.max(1, chars.length - 1);
    return lerp(beats[Math.floor(j)], beats[Math.ceil(j)], j % 1);
  });
  const size = Math.min(84, 755 / Math.max(1, chars.length)),
    step = size * 1.046;
  const w = step * chars.length + 208,
    h = 176,
    i = times.filter((d) => t >= d).length;
  const kick = i ? (1 - ramp(t, times[i - 1], times[i - 1] + 0.072)) ** 2 : 0;
  layer(
    () => {
      const random = randomStream(499);
      shadow('#15110c42', 23, 2, 11, () => {
        g.beginPath();
        g.moveTo(0, 0);
        g.lineTo(w, 0);
        for (let x = 0; x < h; x += 4) g.lineTo(w - random() * 5, x);
        g.lineTo(w, h);
        g.lineTo(0, h);
        for (let x = h; x >= 0; x -= 4) g.lineTo(random() * 7, x);
        g.fillStyle = '#fff9df';
        g.fill();
      });
      clipped(5, 0, w - 9, h, () => {
        texture(0.23, 0, noise, 'multiply');
        for (let n = 0; n < 3; n++) seg(0, 45 + 42 * n, w, 45 + 42 * n, '#495b7c19', 1.6);
        seg(56, 0, 56, h, '#cc40155c', 2.2);
      });
      for (let j = 0; j < i; j++) {
        const dt = ramp(t, times[j], times[j] + 0.07);
        layer(
          () => text(chars[j], 0, size * 0.35, size, '#262620', 700, serif, 'center', size),
          84 + step * (j + 0.49),
          h * 0.5 + Math.sin(j * 7.2) * 1.9 - 4 * (1 - dt),
          0.022 * Math.cos(4 * j),
          1 + 0.15 * (1 - dt),
        );
      }
      if (i < chars.length || Math.cos(14 * t) > -0.2) rect(86 + i * step, 41, 5.7, 92, chili);
    },
    (tall ? 800 - w * 0.5 : Math.max(88, 552 - w * 0.5)) - (1480 + Math.max(0, -view.x)) * exit,
    509 - h / 2 + 120 * (1 - q) + 4 * kick,
    -0.029 + 0.145 * (1 - q) - 0.06 * exit,
    1,
    1,
    q,
  );
  texture(0.08, t);
}
function fir(x, y, s, c) {
  layer(
    () =>
      path(
        'M0 -115 L-26 -62 L-14 -65 L-39 -30 L-20 -34 L-49 4 L-4 0 L-5 22 L4 22 L4 0 L46 5 L23 -32 L36 -29 L14 -65 L25 -63Z',
        c,
      ),
    x,
    y,
    0,
    s,
  );
}
function later(t, [str]) {
  fill('#ffedb4');
  const q = enter(t, 0, 0.42),
    rise = smooth(ramp(t, 0.06, 2.7)),
    off = ease(ramp(t, 2.4, 2.86));
  const sx = view.x + 230 + (view.w - 472) * rise,
    sy = 770 - 212 * Math.sin(pi * rise);
  layer(
    () => {
      for (let n = 0; n < 22; n++)
        layer(
          () => {
            rect(-5, -204, 10, 36, '#fb521c');
          },
          0,
          0,
          (twopi / 22) * n,
        );
      disk(0, 0, 142, '#f95122');
    },
    sx,
    sy,
    t * 0.6,
    1,
  );
  const raw = [...str],
    line = raw.length,
    sz = Math.min(183, 1100 / line);
  const totalW = sz * line * 1.09;
  const enterAmount = enter(t, 0.04, 0.63) * (1 - off);
  layer(
    () => {
      disk(0, 0, 40, null, '#c74221', 5);
      disk(0, 0, 5, '#c74221');
      layer(() => seg(0, 4, 0, -29, '#c74221', 5), 0, 0, 0.08 + (Math.floor(t * 10) * pi) / 3);
      layer(() => seg(0, 4, 0, -19, '#c74221', 5), 0, 0, -2 + t * 2.8);
      seg(-11, -51, 11, -51, '#c74221', 6);
    },
    800,
    127,
    -0.14,
    enterAmount,
  );
  for (let i = 0; i < raw.length; i++) {
    const v = pop(ramp(t, 0.1 + 0.049 * i, 0.6 + 0.049 * i), 0.94);
    layer(
      () => {
        text(raw[i], 4, 10, sz, '#f4a13e', 900, sans, 'center', sz);
        text(raw[i], 0, 0, sz, '#103849', 900, sans, 'center', sz);
      },
      800 - totalW / 2 + (i + 0.5) * sz * 1.09,
      377 - 174 * (1 - v) + 5 * Math.sin(4 * t + i) - off * 340,
      Math.sin(i * 3.6 + 0.4) * 0.052,
      1,
      1,
      clamp(v),
    );
  }
  for (let j = 0; j < 4; j++) {
    const yy = (1 - enter(t, j * 0.045, 0.56 + j * 0.045)) * 340 + off * 375;
    layer(
      () => {
        const color = ['#e8a954', '#da642f', '#196c6b', '#092e40'][j];
        path(hillLines[j], color);
        if (view.B > 900) rect(-25, 892, W + 50, view.B - 890, color);
        if (!j)
          path(
            'M218 504 L356 391 L458 477 L406 466 L368 495 L348 462 L294 490 L297 471Z M1151 453 L1260 360 L1382 448 L1309 419 L1285 455 L1249 413 L1217 438 L1216 419Z',
            '#fff7d4',
          );
        if (j === 2) {
          for (let n = 0; n < 4; n++)
            fir(107 + 110 * n, 675 + n * 11, 0.6 + 0.42 * Math.cos(1 + n * 2), '#196c6b');
          fir(1447, 645, 0.68, '#196c6b');
        }
        if (j === 3) {
          fir(1343, 757, 1.4, '#092e40');
          fir(1460, 782, 2.15, '#092e40');
          fir(121, 752, 1.65, '#092e40');
          fir(210, 737, 0.79, '#092e40');
        }
      },
      Math.min(0, view.x),
      yy,
      0,
      Math.max(1, view.w / W),
      1,
    );
  }
  for (let j = 0; j < 3; j++) {
    let x = 995 + 230 * j - 205 * t,
      y = 515 + j * 18 + 5 * Math.sin(t * 6 + j);
    layer(
      () => path('M-29 0 Q-14 -5 0 10 Q11 -9 27 -8', null, navy, 5.4),
      x,
      y,
      0.17,
      0.86,
      0.85 * Math.sin(t * 7 + j),
    );
  }
  texture(0.24, 0, noise, 'soft-light', 1.54);
  texture(0.1, 0, noise, 'multiply');
}

// Kinetic text, a clean 0.8-second test signal and a field-guide chapter divider.
function wordTimes(str) {
  return [...str].map((v, j) => 0.18 + j * Math.min(0.155, 0.83 / Math.max(1, [...str].length - 1)));
}
function comic(t, [str]) {
  const chars = [...str.replaceAll('？', '?').replaceAll('！', '!')],
    arr = wordTimes(str),
    n = chars.length;
  const steps = chars.map((c) => (c === '!' ? 0.43 : c === '?' ? 0.69 : 1.02)),
    sum = steps.reduce((a, b) => a + b, 0),
    unit = Math.min(224, 833 / sum),
    width = unit * sum;
  const exit = ease(ramp(t, 2.04, 2.55)),
    strength = enter(t, 0.1, 0.81) * (1 - exit);
  const scale = 1.08 + 0.085 * strength + 0.035 * Math.sin(Math.exp(-Math.max(0, t - 0.78) * 6.7) * pi);
  field(scale, 0.64, 0.44, 0.08 + 0.18 * strength);
  faded(0.62 * strength, () => {
    const rnd = randomStream(13);
    for (let i = 0; i < 41; i++) {
      const x = 420 + 180 * rnd() + 22 * Math.sin(i + t * 6);
      layer(
        () => path('M' + x + ' -1 L970 -11 L970 10Z', '#fffbdd'),
        742,
        454,
        (twopi * (i + rnd() * 0.5)) / 41,
        1.42,
        1,
      );
    }
  });
  for (let j = 0; j < n; j++) {
    const p = ramp(t, arr[j], arr[j] + 0.36);
    if (p <= 0) continue;
    const k = pop(p, 2.3),
      rot = -0.107 + 0.078 * Math.sin(j * 9.6 + t * 3.2);
    const x = 555 + unit * (steps.slice(0, j).reduce((a, b) => a + b, 0) + steps[j] / 2) - width / 2,
      y = 436 + Math.sin(j * 2.31 + t * 3.27) * 10 - 0.115 * (x - 555) + 265 * (1 - k) - exit * 570;
    const w = unit * 1.08,
      h = unit * 0.357,
      fillColor = appearance.textColor || (j >= Math.min(2, n - 1) ? '#ffe63e' : '#fffce6');
    layer(
      () => {
        g.textAlign = 'center';
        g.textBaseline = 'alphabetic';
        g.lineJoin = 'round';
        g.font = '900 ' + w + 'px ' + chosenFont(steps[j] < 1 ? latin : sans);
        for (let dz = 0; dz < 3; dz++) {
          const a = dz === 0 ? 12 : 0,
            b = dz === 0 ? 26 : 0;
          g.lineWidth = dz === 0 ? 28 : dz === 1 ? 25 : 4.8;
          g.strokeStyle = dz === 2 ? fillColor : '#151515';
          g.fillStyle = dz === 2 ? fillColor : '#151515';
          g.strokeText(chars[j], a, h + b, w * 1.19);
          g.fillText(chars[j], a, h + b, w * 1.19);
        }
      },
      x,
      y,
      rot,
      Math.max(0.01, k * (1 + 0.066 * Math.sin(j + 8 * p) * (1 - p))),
      k,
      1 - exit,
    );
  }
  const blaze = pop(ramp(t, 0.67, 0.97), 2) * (1 - exit);
  layer(
    () => path('M9 -80 L-53 13 L-13 5 L-40 76 L54 -25 L10 -20 L43 -80Z', '#ff6522', '#111518', 10),
    159,
    277,
    -0.18,
    blaze,
  );
  layer(
    () => {
      star(0, 0, 64, '#161918');
      star(0, 0, 45, '#ffed4c');
    },
    864,
    174,
    0.2 + 0.25 * t,
    blaze,
  );
  layer(
    () => {
      star(0, 0, 48, '#161918');
      star(0, 0, 32, '#fffbdd');
    },
    821,
    596,
    -0.1 - 0.22 * t,
    blaze,
  );
  texture(0.11, t);
}
function bars(t) {
  // Opaque undercoat prevents sub-pixel seams between the colour blocks.
  fill('#101012');
  g.save();
  g.translate(view.x - 1, view.y - 1);
  g.scale((view.w + 2) / W, (view.h + 2) / H);
  const widths = W / 7;
  ['#c1c1c1', '#c1c100', '#00c1c1', '#00c100', '#c100c1', '#c10000', '#0000c1'].forEach((v, j) =>
    rect(Math.round(j * widths), 0, Math.ceil(widths) + 1, 603, v),
  );
  ['#0000bf', '#111114', '#bf00bf', '#111114', '#00bfbf', '#111114', '#bfbfbf'].forEach((v, j) =>
    rect(Math.round(j * widths), 603, Math.ceil(widths) + 1, 76, v),
  );
  let x = 0;
  for (const [length, c] of [
    [286, '#002344'],
    [285, '#f9f9f7'],
    [286, '#340069'],
    [286, '#111113'],
    [76, '#040406'],
    [76, '#111112'],
    [77, '#1c1c1d'],
    [228, '#101012'],
  ]) {
    rect(x, 679, length, H - 679, c);
    x += length;
  }
  g.restore();
  scan(0.09);
  texture(0.09, t);
  const yy = view.y + ((t * 1360) % (view.h + 100));
  faded(0.045, () => rect(view.x, yy, view.w, 9, 'white'));
}
const contours =
  scene.id !== 'chapter'
    ? []
    : Array.from(
        { length: 36 },
        (_, j) =>
          new Path2D(
            points((u) => {
              const a = u * twopi,
                h =
                  1 +
                  0.13 * Math.cos(a * 3 - 0.2) +
                  0.064 * Math.sin(a * 5 + 0.5) +
                  0.022 * Math.sin(a * 12 + j * 0.037) +
                  0.065 * Math.cos(2 * a + j * 0.21);
              return [Math.cos(a) * h * (211 + j * 22), Math.sin(a) * h * (220 + j * 28)];
            }, 156)
              .map((v, i) => (i ? 'L' : 'M') + v.join(' '))
              .join('') + 'Z',
          ),
      );
function chapter(t, [title, no, kicker]) {
  const r = ease(ramp(t, 0.0, 0.54)),
    ex = ease(ramp(t, 3.03, 3.6));
  // The photograph belongs only inside the round window. The paper slides
  // over a second printed sheet, even on the very first and last frames.
  if (r < 1 || ex > 0) {
    fill(ink);
    layer(
      () => {
        g.lineWidth = 2;
        g.strokeStyle = '#fff5d931';
        contours.forEach((p) => g.stroke(p));
      },
      440 + 110 * t,
      320,
      0.21 * t,
    );
    if (r < 1) {
      const edge = view.x + view.w * (1 - enter(t, 0, 0.48));
      rect(edge, view.y - 1, view.w + 1, view.h + 2, chili);
    }
  }
  layer(
    () => {
      g.beginPath();
      g.rect(view.x - 1, view.y - 1, view.w + 2, view.h + 2);
      g.clip();
      fill('#f4eedc');
      layer(
        () => {
          g.lineWidth = 1.8;
          g.strokeStyle = '#b7b5a68b';
          contours.forEach((p) => g.stroke(p));
        },
        (tall ? 870 : 1390) - t * 14,
        (tall ? 95 : 440) + t * 6,
        -0.15 - 0.035 * t,
      );
      const block = enter(t, 0.39, 1.02),
        slide = 1 - enter(t, 0.48, 1.04),
        cx = (tall ? 800 : 1144) + slide * 560,
        cy = tall ? 70 : 448;
      // Print the photograph inside the circular window.
      layer(
        () => {
          disk(0, 0, 347, '#f15126');
          g.save();
          g.beginPath();
          g.arc(0, 0, 328, 0, twopi);
          g.clip();
          imageFit(bgPhoto, -328, -328, 656, 656, 1.25 - 0.034 * t, 0.77, 0.61);
          g.restore();
          disk(0, 0, 362, null, '#152325', 1.8);
          layer(
            () => {
              for (let i = 0; i < 72; i++)
                layer(
                  () => seg(0, -362, 0, -362 - (i % 9 ? 6 : 21), '#162e30', i % 9 ? 1.4 : 3, 'butt'),
                  0,
                  0,
                  (i * pi) / 36,
                );
              layer(() => path('M0 -390 L-11 -360 L11 -360Z', chili), 0, 0, 0);
            },
            0,
            0,
            1.55 * (1 - block) + t * 0.032,
          );
        },
        cx,
        cy,
        0,
        0.85 + 0.15 * block,
      );
      layer(
        () => {
          seg(0, 0, 127, 0, ink, 3.4, 'butt');
          tracked(kicker, 149, 11, 31, ink, 6, 700, latin, 'left', 475);
          const a = enter(t, 0.59, 1.12),
            b = enter(t, 0.71, 1.22);
          const numeral = Math.min(366, (366 * 615) / Math.max(1, measure(no, 366, 850, latin)));
          clipped(-30, 37, 690, 344, () => {
            text(no, -12, 345 + 361 * (1 - a), numeral, '#ee5023', 850, latin, 'left', 625);
          });
          const sz = Math.min(125, 617 / Math.max(1, [...title].length));
          clipped(-12, 387, 703, 179, () =>
            text(title, -5, 522 + 176 * (1 - b), sz, '#192629', 850, sans, 'left', 639),
          );
          const q = enter(t, 1.13, 1.83);
          const dd = points((x) => [
            x * 446,
            649 - 42 * x + 23 * Math.sin(x * 6.8 + 0.7) + 16 * Math.sin(x * 13.5 + 0.15),
          ]);
          disk(0, dd[0][1], 8, ink);
          g.setLineDash([8, 13]);
          handLine(dd, q, ink, 4.8, 0);
          g.setLineDash([]);
          const stamp = pop(ramp(t, 1.61, 1.92), 1.66);
          layer(
            () => {
              disk(0, 0, 37, chili);
              paw(0, 1, 0.89, 0.18, '#fffae6');
            },
            467,
            dd[dd.length - 1][1],
            -0.27 * stamp,
            stamp,
          );
        },
        tall ? 504 : 115,
        tall ? 559 : 138,
      );
      texture(0.25, 0, noise, 'soft-light', 1.46);
      texture(0.072, 0, noise, 'multiply');
    },
    view.w * (1 - r - ex),
    0,
  );
}
const terrier = [
  '  11      11  ',
  '  131    131  ',
  '  1331111331  ',
  '  1333333331  ',
  '  1313333131  ',
  '  1333113331  ',
  '  1333333331  ',
  '   12222221   ',
  '   1312231   1',
  '  133311331 31',
  '  133333331331',
  '  13333333111 ',
  '  1133113311  ',
  '  1111111111  ',
];
function interference(p, [title, sub]) {
  const end = span;
  const active = Math.max(1 - ramp(p, 0, 0.17), ramp(p, end - 0.17, end));
  const frame = Math.floor(p * 20),
    r = randomStream(frame + 822);
  fill('#171921');
  texture(0.37 + 0.27 * active, p, fizz, 'source-over', 2.37);
  const xshift = (r() - 0.5) * active * 95;
  for (let j = 0; j < 25; j++) {
    const y = view.y + r() * view.h;
    rect(view.x, y, view.w, 2 + r() * 5, r() > 0.35 ? '#15192244' : '#e3ede72d');
  }
  const y = view.y + ((p * 567) % (view.h + 180)) - 68;
  rect(view.x, y, view.w, 21, '#e6efec1f');
  rect(view.x, y - 7, view.w, 5, '#19182250');
  const tile = pop(ramp(p, 0.06, 0.22), 0.75) * (1 - ease(ramp(p, end - 0.2, end)));
  layer(
    () => {
      box(-370, -73, 740, 146, 2, '#12131a');
      const sz = Math.min(104, 663 / [...title].length),
        offset = (r() - 0.5) * active * 32;
      for (const [x, y, c] of [
        [-6 + offset, -4, '#53ffff'],
        [6 - offset, 3, '#ff424a'],
        [0, 0, '#fffde8'],
      ]) {
        text(title, x, 37 + y, sz, c, 900, sans, 'center', 690);
      }
      const snap = Math.floor(p * 5) % 3;
      layer(
        () => {
          const pix = 13;
          terrier.forEach((row, j) =>
            [...row].forEach((c, k) => {
              if (c === ' ' || (j > 6 && k > 10 && snap === 1)) return;
              const tail = j > 6 && k > 10 ? [0, -3, 2][snap] : 0;
              rect(
                k * pix,
                (j + tail) * pix,
                pix + 0.4,
                pix + 0.4,
                ['', '#13161c', '#ff582f', '#fff8e5'][+c],
              );
            }),
          );
        },
        -96,
        -288 - (snap === 1 ? 12 : 0),
      );
      tracked(sub, 0, 143, 37, '#fffde8', 13, 650, mono, 'center', 1000);
    },
    800 + xshift,
    532,
    0,
    tile,
  );
  if (Math.sin(p * 14) > 0.79 || active > 0.2) {
    for (let j = 0; j < 4; j++) {
      const y = 300 + r() * 264,
        k = 19 + r() * 14;
      rect(view.x, y, view.w, k, '#0907176f');
      rect(r() * 722, y + 7, r() * 720, 7, j % 2 ? '#ff254750' : '#36ffff80');
    }
  }
  scan(0.32);
  texture(0.15, p, fizz, 'soft-light', 1.5);
}
function blackout(t) {
  if (scene.overlay) {
    const fade = Math.min(t, scene.duration - t);
    faded(smooth(ramp(fade, 0, 0.42)), () => fill('#000000'));
    return;
  }
  fill('#000000');
}

function countdown(t, labels) {
  const f = Math.floor(t * 24),
    n = Math.min(2, Math.floor(t)),
    p = (f % 24) / 24,
    rnd = randomStream(f + 798);
  if (t >= 3.06) {
    fill('#191911');
    return;
  }
  const offset = (rnd() - 0.5) * 5;
  fill('#e0c494');
  layer(
    () => {
      const gg = g.createRadialGradient(790, 399, 11, 768, 439, 967);
      gg.addColorStop(0, '#fff6d9');
      gg.addColorStop(0.58, '#d4c1a2');
      gg.addColorStop(1, '#4a3225');
      fill(gg);
      const radius = Math.hypot(view.w, view.h);
      g.beginPath();
      g.moveTo(800, 450);
      g.arc(800, 450, radius, -half, twopi * p - half);
      g.closePath();
      g.fillStyle = 'rgba(58,50,45,.27)';
      g.fill();
      seg(800, 450, 800 + radius * Math.sin(twopi * p), 450 - radius * Math.cos(twopi * p), '#34241c', 4);
      for (let rad of [326, 369]) disk(800, 450, rad, null, '#fff3d9', 6);
      seg(view.x, 450, view.R, 450, '#37291e', 3);
      seg(800, view.y, 800, view.B, '#37291e', 3);
      const label = labels[n],
        face = 'Impact,"Arial Narrow","DIN Condensed",sans-serif';
      const size = Math.min(511, (511 * 488) / Math.max(1, measure(label, 511, 600, face)));
      text(label, 800, 450 + size * 0.354, size, '#241d18', 600, face, 'center', 498);
      for (const x of [view.x + 32, view.R - 76]) {
        rect(x - 35, view.y - 10, 116, view.h + 20, '#271e19');
        for (let j = Math.floor(view.y / 119) - 1; j < Math.ceil(view.B / 119) + 1; j++)
          box(x - 3, j * 119 + ((f * 4) % 119) - 17, 53, 76, 9, '#f0d9ac');
      }
      for (let j = 0; j < 5; j++) {
        const x = view.x + rnd() * view.w;
        seg(x, view.y, x + rnd() * 2, view.B, '#422f1b55', 0.28 + rnd() * 2);
      }
      for (let j = 0; j < 72; j++)
        disk(view.x + rnd() * view.w, view.y + rnd() * view.h, 1.4 * rnd() + 0.1, '#0e090a60');
    },
    offset,
    (rnd() - 0.5) * 5,
  );
  texture(0.29, t, noise, 'soft-light', 1.39);
  texture(0.14, t, noise, 'multiply');
  fill('rgba(68,36,12,' + (0.025 + 0.06 * rnd()) + ')');
}
function locationTag(t, [title, info]) {
  const a = enter(t, 0.18, 0.61),
    b = enter(t, 0.5, 0.99),
    e = ease(ramp(t, 2.86, 3.42));
  field(1.18 - 0.12 * smooth(t / 3.5), 0.36, 0.34, 0.055);
  const targetX = 938 - 11 * t,
    targetY = 274 + 5 * t;
  const v = pop(ramp(t, 0.17, 0.68));
  layer(
    () => {
      const rad = (t - 0.29) % 1.27;
      if (rad > 0) faded(1 - rad / 1.27, () => disk(0, 0, 14 + rad * 51, null, '#fffcf0', 3));
      disk(0, 0, 14, '#ff6926', '#fffdf0', 5);
    },
    targetX,
    targetY,
    0,
    v,
    v,
    1 - e,
  );
  const p = b * (1 - e),
    pathP = points((u) => [lerp(targetX, 676, Math.min(1, u * 1.28)), lerp(targetY, 468, u)]);
  if (p > 0.001) {
    shadow('#19385244', 6, 0, 1, () => handLine(pathP, p, '#fffcf5', 3.5, 0));
  }
  const show = enter(t, 0.73, 1.19) * (1 - e),
    width = Math.max(475, Math.min(592, measure(title, 73, 780) + 150)),
    left = 675 - width;
  if (show > 0)
    layer(
      () => {
        shadow('#061c3180', 36, 0, 12, () => box(0, 0, width, 216, 21, '#fffdf0'));
        clipped(0, 0, width * show, 232, () => {
          layer(
            () => {
              path(
                'M0 -27 C-17 -27 -25 -16 -25 -3 C-25 11 0 35 0 35 C0 35 25 11 25 -3 C25 -17 13 -27 0 -27Z',
                chili,
              );
              disk(0, -4, 9, '#fffdf0');
            },
            69,
            77,
            0,
            1,
          );
          text(title, 119, 103, 73, navy, 780, sans, 'left', width - 154);
          seg(42, 132, width - 42, 132, '#b6bfbb', 1.5);
          const c = enter(t, 1, 1.59),
            txt = info.replace(/[0-9][0-9,]*/g, (v) => {
              if (c >= 1 || v.length > 10) return v;
              const digits = v.replaceAll(',', '');
              const value = String(Math.floor(Number(digits) * c)).padStart(digits.length, '0');
              let i = 0;
              return v.replace(/[0-9]/g, () => value[i++]);
            });
          text(txt, 47, 184, 34, navy, 550, sans, 'left', width - 165);
          for (let j = 0; j < 9; j++)
            seg(
              width - 108 + j * 8,
              178,
              width - 108 + j * 8,
              178 - (j % 4 === 0 ? 22 : 12),
              j === 8 ? chili : ink,
              3,
            );
        });
      },
      left + (1 - show) * width,
      443 + (1 - show) * 25,
      0,
      show,
      show,
      show,
    );
  texture(0.061, t);
}
function ending(t, [title, credit, sub, tag]) {
  const take = 0.07;
  fill('#102420');
  const grd = g.createRadialGradient(583, 453, 15, 684, 427, 1105);
  grd.addColorStop(0, '#24494a');
  grd.addColorStop(1, '#0d1d1b');
  fill(grd);
  const a = enter(t, take, 0.96),
    photo = pop(ramp(t, 0.06, 1.06), 0.49);
  const px = lerp(800, tall ? 800 : 427, a),
    py = lerp(450, tall ? 148 : 452, a) - Math.sin(pi * a) * 45;
  layer(
    () => {
      shadow('#02090875', 53, 11, 22, () => rect(-296, -336, 592, 672, '#fffbec'));
      imageFit(bgPhoto, -268, -308, 536, 526, 1.21, 0.798, 0.536);
      faded(0.92 * (1 - enter(t, 0.18, 1.27)), () => rect(-268, -308, 536, 526, '#d8d7b2'));
      clipped(-296, -336, 592, 672, () => texture(0.13, 0, noise, 'soft-light'));
      text(tag, -238, 294, 24, '#3b4741', 600, mono, 'left', 348);
      layer(
        () => {
          disk(0, 0, 44, null, '#ef5023', 3);
          paw(0, 3, 1.14, -0.09, '#ef5023');
        },
        214,
        264,
        0.32,
        enter(t, 0.98, 1.35),
      );
    },
    px,
    py,
    -0.107 * photo,
    1.17 - photo * 0.14,
  );
  layer(
    () => {
      const tt = enter(t, 0.54, 1.2),
        r = enter(t, 0.96, 1.7);
      clipped(0, -68, 619 * tt, 110, () => {
        seg(1, -4, 68, -4, '#ff7037', 5);
        tracked(sub, 98, 8, 33, '#ff8355', 8, 650, latin, 'left', 505);
      });
      let str = [...title],
        split = str.findIndex((v) => /[，！。,.!]/.test(v));
      if (split === str.length - 1 || split < 0)
        split = str.length < 6 ? str.length - 1 : Math.floor(str.length / 2) - 1;
      const rows = [str.slice(0, split + 1).join(''), str.slice(split + 1).join('')].filter(Boolean);
      const sz = Math.min(103, 607 / Math.max(1, ...rows.map((v) => [...v].length)));
      rows.forEach((line, j) => {
        const a = enter(t, 0.75 + 0.17 * j, 1.44 + 0.17 * j),
          y = 147 + j * 129;
        clipped(-4, y - 110, 680, 145, () =>
          text(line, 0, y + 142 * (1 - a), sz, '#fff7de', 800, serif, 'left', 670),
        );
      });
      const rule = enter(t, 1.44, 2.12);
      handLine(
        trail.map(([x, y]) => [x * 334, 331 + y * 0.37]),
        rule,
        '#ff6836',
        8,
      );
      faded(enter(t, 1.59, 2.24), () =>
        text(credit, 1, 421 + 22 * (1 - r), 32, '#dbddd2', 500, sans, 'left', 620),
      );
    },
    tall ? 511 : 833,
    tall ? 664 : 239,
  );
  texture(0.14, 0, noise, 'soft-light', 1.35);
  faded(0.67 * ramp(t, 0, take) * (1 - ramp(t, take, take + 0.28)) ** 2, () => fill('#fff8e7'));
}
