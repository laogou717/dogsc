// Four ways to walk a joke back.
function buckler(t = 1, small = false) {
  const plate =
    'M0 -264 Q74 -226 215 -198 L209 -3 C202 145 111 224 0 278 C-111 224 -202 145 -209 -3 L-215 -198 Q-74 -226 0 -264Z';
  const sheen = paint(-150, -166, 133, 213, ['#e4f8ff', '#7796cb', '#fff', '#8199cf', '#defcff']);
  layer(() => path(plate, '#344475', noir, 19), 7, 22);
  path(plate, sheen, noir, 17);
  layer(
    () => path(plate, paint(-130, -142, 163, 177, ['#457bff', '#143dcb', '#0c2695']), '#152459', 9),
    0,
    2,
    0,
    0.784,
  );
  layer(
    () => {
      g.save();
      g.clip(new Path2D(plate));
      rect(-223, -261, 224, 561, '#80dafe49');
      const pos = lerp(-555, 448, ramp(t, 0.21, 0.91));
      layer(
        () => {
          rect(0, -473, 74, 974, '#b1dbff55');
          rect(90, -473, 19, 974, '#c2e2ff77');
        },
        pos,
        -76,
        0.45,
      );
      g.restore();
    },
    0,
    2,
    0,
    0.784,
  );
  if (!small) {
    for (let [a, b] of [
      [0, -232],
      [-182, -171],
      [182, -171],
      [-174, 16],
      [174, 16],
      [0, 242],
      [-113, 146],
      [113, 146],
    ]) {
      disk(a, b, 11, '#273468', '#e1f0ff', 5);
      disk(a - 2, b - 2, 7, '#fff9cb');
    }
  }
  paw(0, 18, 5.1, 0, '#111d52');
  paw(0, 3, 5.1, 0, paint(0, -93, 0, 66, ['#fff4b6', '#ffbf22']));
}
function tomato(t, a, b, flip) {
  if (t < a || t > b) return;
  const when = (b - a) * 0.46,
    p = ramp(t, a, a + when),
    q = ramp(t, a + when, b);
  const x = lerp(-130, 187, p) - 330 * q,
    y = 100 + flip * 354 + 211 * p + 175 * q * q;
  layer(
    () => {
      disk(0, 0, 62, redInk, noir, 11);
      ellipse(-22, -20, 17, 8, -0.7, '#ffeabe');
      path('M-39 -61L-13 -64L-6 -90L11 -65L41 -68L17 -52L28 -28L1 -40L-24 -26L-19 -51Z', '#95e658', noir, 7);
    },
    x,
    y,
    p * 0.93 - 6 * q,
    0.89,
  );
  flash(192, 310 + 354 * flip, 189, ramp(t, a + when, b), ['#fff', '#ffd041'], 9, 0.07);
}
function shieldUp(t, [title, description]) {
  fill(paint(0, 19, 1420, 766, ['#2334a6', '#233567', '#121d46']));
  for (let x = Math.floor(view.x / 96) * 96 - 13; x < view.R; x += 96)
    seg(x, view.y, x, view.B, '#c4e1ff1f', 2);
  for (let y = Math.floor(view.y / 96) * 96 - 28; y < view.B; y += 96)
    seg(view.x, y, view.R, y, '#c4e1ff1f', 2);
  g.save();
  if (tall) g.translate(390, -275);
  layer(
    () => {
      for (let i of [314, 356]) disk(0, 0, i, null, '#a6deff52', 2);
      for (let j = 0; j < 72; j++) {
        const r = (twopi * j) / 72;
        layer(
          () => seg(j % 9 ? 342 : 316, 0, 356, 0, j % 9 ? '#99dfff88' : '#e4ffff', j % 9 ? 2 : 6),
          0,
          0,
          r,
        );
      }
    },
    410,
    445,
    0.07 * t,
  );
  const impact = (s) => (t > s ? 0.125 * Math.sin(46 * (t - s)) * Math.exp(-11 * (t - s)) : 0);
  const bring = pop(ramp(t, 0, 0.31), 0.86);
  layer(() => buckler(t), 404, 438 - 660 * (1 - bring), -0.16 + impact(0.71) + impact(1.27), 1.01);
  tomato(t, 0.48, 0.98, 0);
  tomato(t, 1.04, 1.54, 1);
  if (t > 0.21) {
    star(532, 219, 43 * Math.sin(pi * ramp(t, 0.21, 0.99)), '#fff');
    star(214, 572, 38 * Math.sin(pi * ramp(t, 1.19, 1.8)), '#fff');
  }
  g.restore();
  const q = enter(t, 0.15, 0.4),
    w = pop(ramp(t, 0.32, 0.54), 0.95);
  layer(
    () => {
      const width = Math.min(646, measure(description, 51, 700) + 65);
      layer(
        () => {
          box(-width / 2, 5, width, 92, 13, noir);
          box(-width / 2, 0, width, 92, 13, '#ffdc4f', noir, 7);
          text(description, 0, 63, 51, '#171629', 750, sans, 'center', width - 44);
        },
        0,
        78,
        0,
        w,
      );
      drawn(title, 0, -51, 161, '#fff8dc', '#0b102f', 18, 13, 0, 707);
      for (let i = 0; i < 3; i++) {
        let x = 215 + 49 * i;
        seg(x, -197, x + 29, -243, '#ffd646', 21, 'butt');
      }
    },
    (tall ? 800 : 1089) + 673 * (1 - q),
    tall ? 806 : 444,
    -0.04,
    1,
    1,
    q,
  );
  texture(0.128, 0, noise, 'soft-light', 1.31);
}
function placard(t, [s, sub]) {
  fill('#fee69e');
  for (let j = Math.floor((view.x - view.h * 0.4) / 180) - 1; j < (view.R + view.h * 0.4) / 180 + 1; j++)
    layer(() => rect(-49, -view.h, 98, view.h * 2, '#ffd589'), j * 180 + 34 * t, 450, 0.29);
  const p = pop(ramp(t, 0, 0.31), 0.9);
  const q = pop(ramp(t, 0.18, 0.51), 1.03);
  const angle = -0.034 + 0.064 * Math.sin(Math.max(0, t - 0.3) * 12) * Math.exp(-3 * Math.max(0, t - 0.3));
  layer(() => shiba(t, 'board'), 797, 332 + (1 - p) * 881, 0.037, 0.83);
  layer(
    () => {
      box(-591, -166, 1200, 380, 32, '#a85429', noir, 15);
      box(-599, -192, 1198, 383, 32, '#fff9e5', noir, 14);
      box(-578, -171, 1158, 341, 20, null, '#e9b76b', 4);
      for (const i of [-1, 1]) {
        layer(
          () => {
            path(
              'M-77 -8 Q-76 -97 6 -88 Q82 -88 79 3 C74 54 21 49 0 44 Q-82 58 -77 -8Z',
              '#ffca74',
              noir,
              11,
            );
            path('M-73 -7Q-47 -39 -10 -19 Q36 -39 75 -11 L71 6 Q64 44 8 41 Q-66 47 -73 15Z', '#fff1cf');
            path('M-24 46 Q-39 18 -22 -5M27 43 Q44 20 30 0', null, noir, 7);
          },
          435 * i,
          -208 + Math.max(0, 1 - enter(t, 0.23, 0.42)) * -11,
          0.085 * i,
        );
      }
      drawn(s, 0, -40, 132, noir, noir, 4, 0, 0, 1084);
      const subSize = 61;
      faded(enter(t, 0.44, 0.58), () => {
        const m = Math.min(661, measure(sub, subSize, 800));
        text(sub, 0, 112, subSize, '#d04c30', 800, sans, 'center', 662);
        for (const side of [-1, 1]) seg(side * (m / 2 + 36), 87, side * (m / 2 + 119), 87, '#e85a30', 6);
      });
    },
    790,
    633 + 744 * (1 - q),
    angle,
  );
  for (let i = 0; i < 2; i++) {
    const r = enter(t, 0.35, 0.6);
    for (let j = 0; j < 3; j++)
      layer(
        () => seg(67, 0, 67 + 80 * r, 0, noir, 18),
        i ? 1156 : 434,
        264,
        (i ? 0 : pi) + (0.45 * j - 0.52),
        1,
        1,
        r,
      );
  }
  texture(0.15);
}
function notice(t, [s, sub, stamp, heading, number]) {
  fill('#a49783');
  texture(0.38, 0, noise, 'multiply', 1.8);
  const progress = pop(ramp(t, 0, 0.33), 0.71),
    press = ramp(t, 1.09, 1.235);
  const recoil = t > 1.219 ? Math.sin((t - 1.219) * 68) * Math.exp(-14 * (t - 1.219)) : 0;
  layer(
    () => {
      const h = tall ? 812 : 432;
      shadow('#2b160650', 41, 16, 28, () => rect(-779, -h, 1558, 2 * h + 1, '#faf3de'));
      g.save();
      if (tall) g.translate(0, -370);
      for (let j = 0; j < 2; j++) seg(-649, -260 - 10 * j, 649, -260 - 10 * j, '#342c26', j ? 6 : 2, 'butt');
      seg(-649, tall ? 1054 : 310, 649, tall ? 1054 : 310, '#423831', 3, 'butt');
      paw(-617, -330, 1.28, -0.16, '#251f18');
      tracked(heading, -554, -305, 53, '#241e1a', 11, 850, serif, 'left', 736);
      text(number, 638, -307, 40, '#3c332a', 700, mono, 'right', 405);
      g.restore();
      if (tall) g.translate(0, -185);
      const w = Math.min(602, measure(sub, 112, 900, serif));
      for (let j = 0; j < 2; j++) {
        const a = enter(t, 0.145 + 0.161 * j, 0.309 + 0.161 * j);
        const y = -25 + j * 167;
        clipped(-679, y - 118, 1360, 154, () =>
          text(
            j ? sub : s,
            -636,
            y + (1 - a) * 146,
            j ? 112 : 93,
            '#211d18',
            900,
            serif,
            'left',
            j ? 762 : 1247,
          ),
        );
      }
      const draw = enter(t, 0.543, 0.944);
      handLine(
        points((x) => [-630 + x * (w + 20), 178 - 11 * Math.sin(3 * x) + 2 * Math.cos(24 * x) + 4 * x]),
        draw,
        '#d22d21',
        13,
      );
      const r = 1 + 1.25 * (1 - press) ** 1.8 + recoil * 0.03;
      layer(
        () => {
          box(-190, -97, 380, 194, 9, null, '#ce2e20', 11);
          box(-174, -80, 348, 159, 5, null, '#ce2e20', 4);
          text(stamp, 0, 29, 77, '#ce2e20', 900, serif, 'center', 322);
          const rr = randomStream(124);
          for (let j = 0; j < 540; j++)
            disk(-198 + rr() * 402, -106 + rr() * 210, 0.5 + rr() * 2.4, '#fff5dc94');
        },
        tall ? 345 : 421,
        tall ? 533 : 133,
        -0.261,
        r,
        r,
        press ** 0.5,
      );
    },
    803,
    -635 * (1 - progress) + 447 - 7 * recoil,
    -0.019 + 0.117 * (1 - progress),
    1 + 0.005 * recoil,
  );
  texture(0.18, 0, noise, 'multiply', 1.2);
  texture(0.16, 0, noise, 'soft-light', 1.2);
}
function disclaim(t, [label]) {
  field();
  const p = pop(ramp(t, 0.03, 0.37), 0.87),
    q = ease(ramp(t, 2.08, 2.42));
  const w = Math.min(766, measure(label, 46, 720) + 157);
  const e = enter(t, 0.235, 0.509);
  layer(
    () => {
      clipped(0, -89, 133 + w * e, 178, () => {
        shadow('#10193442', 20, 0, 7, () => box(30, -55, w - 33, 108, 54, '#fffdf6', '#162841', 6));
        text(label, 124, 16, 46, '#142749', 720, sans, 'left', w - 159);
      });
      layer(() => buckler(t, true), 55, -4, -0.14 + Math.sin(t * 7) * 0.04, 0.269);
    },
    80 - (1 - p) * 209 - q * (w + 125),
    157,
    0,
    1,
    1,
    p * (1 - q),
  );
}
