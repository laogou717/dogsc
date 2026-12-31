function moment(t, [txt]) {
  const p = enter(t, 0, 0.16),
    fade = 1 - ease(ramp(t, 1.562, 1.833));
  fill('#070809');
  const light = g.createRadialGradient(783, 420, 5, 783, 420, 688);
  light.addColorStop(0, '#232326');
  light.addColorStop(1, '#0b0a0b');
  fill(light);
  faded(fade * p, () => {
    layer(
      () => {
        for (let i = 0; i < 12; i++) {
          layer(() => seg(0, -60, 0, i % 3 ? -54 : -46, '#e9dbb0', i % 3 ? 2 : 4), 0, 0, (i * twopi) / 12);
        }
        const h = t / 0.098,
          x = (Math.floor(h) + ease(ramp(h % 1, 0.16, 0.55))) / 12;
        layer(() => seg(0, 8, 0, -43, '#eadaad', 5), 0, 0, twopi * x);
        layer(() => seg(0, 2, 0, -26, '#fff7df', 5), 0, 0, 2.16 + (x * pi) / 6);
        disk(0, 0, 6, '#ffeab8');
      },
      800,
      276,
    );
    const n = [...txt].length,
      sz = Math.min(145, Math.min(1190, view.w * 0.72) / n),
      span = sz * (1.05 + 0.24 * enter(t, 0, 1.42));
    [...txt].forEach((item, i) => {
      const q = enter(t, 0.017 + i * 0.045, 0.297 + i * 0.045);
      faded(q, () =>
        text(item, 800 + (i - (n - 1) / 2) * span, 542 + 19 * (1 - q), sz, '#fff8e6', 630, serif, 'center'),
      );
    });
    for (let j = 0; j < 3; j++) {
      const a = ramp(t, 0.392 * j, 0.392 * j + 0.073);
      disk(747 + j * 53, 680, 6, a > 0.01 ? '#fbe5af' : '#424038');
    }
  });
  texture(0.21, t, noise, 'soft-light', 0.91);
}
function flipLeaf(d, isTop) {
  const c = isTop
    ? paint(0, -198, 0, 0, ['#2a2b2e', '#3d4046'])
    : paint(0, 0, 0, 193, ['#292b2f', '#1c1e20']);
  clipped(-148, isTop ? -211 : 2, 296, 209, () => {
    box(-143, -200, 286, 400, 23, c, '#ffffff2b', 4);
    text(d, 0, 124, 358, isTop ? '#eee5d1' : '#fff6df', 720, latin, 'center', 239);
    if (isTop) rect(-143, -8, 286, 6, '#12131680');
    else rect(-143, 2, 286, 7, '#151618b8');
  });
}
function splitCard(t, endDigit, j) {
  const len = 4 + 2 * j,
    dt = 0.173,
    step = clamp((t - 0.095) / dt, 0, len);
  const d = Math.floor(step),
    v = step % 1,
    old = String((endDigit + 10 - len + d) % 10);
  const next = String((Number(old) + 1) % 10);
  const degree = pi * ease(ramp(v, 0, 0.944)),
    k = Math.cos(degree);
  shadow('rgba(0,0,0,.4)', 25, 1, 8, () => box(-154, -214, 308, 428, 32, '#0d0d0e', '#454448', 5));
  flipLeaf(next, true);
  flipLeaf(old, false);
  if (k > 0) {
    layer(
      () => {
        flipLeaf(old, true);
        faded(1 - k, () => box(-143, -200, 286, 201, [20, 20, 0, 0], '#0d0d0ebc'));
      },
      0,
      0,
      0,
      1,
      k,
    );
  } else {
    faded(1 + k, () => box(-143, 1, 286, 196, [0, 0, 21, 21], '#10101297'));
    layer(
      () => {
        flipLeaf(next, false);
        faded(1 + k, () => box(-143, 2, 286, 199, [0, 0, 20, 20], '#fffbee4e'));
      },
      0,
      0,
      0,
      1,
      -k,
    );
  }
  seg(-143, 0, 143, 0, '#08090b', 6, 'butt');
  for (let z of [-1, 1])
    box(
      z * 137 - 7,
      -26,
      14,
      52,
      4,
      paint(0, -24, 0, 23, ['#2b2929', '#dad8ca', '#38383d', '#66676c']),
      '#0e1012',
      3,
    );
}
function flipTime(t, [num, unit]) {
  fill(paint(0, 0, 1540, 790, ['#f9cf52', '#edaa38', '#e9942d']));
  const p = pop(ramp(t, 0.009, 0.228), 0.83),
    q = enter(t, 0.131, 0.438),
    n = String(num).padStart(2, '0');
  layer(
    () => {
      const sz = Math.min(142, 508 / Math.max(1, [...unit].length));
      for (let j = 0; j < 2; j++)
        layer(
          () => splitCard(t, Number(n[j]) || 0, j),
          (tall ? -132.5 : -416) + j * 331,
          tall ? -131 : 0,
          0,
          1,
        );
      if (tall) g.translate(0, 224);
      const t0 = tall ? 33 - Math.min(536, measure(unit, sz, 900)) / 2 : 153;
      clipped(t0, -198, 602, 415, () => {
        text(unit, t0 - 559 * (1 - q), 55, sz, '#1e1c21', 900, sans, 'left', 536);
        const w = Math.min(536, measure(unit, sz, 900));
        rect(t0, 126, w * enter(t, 0.52, 0.85), 12, '#221e20');
      });
    },
    767,
    445 + (1 - p) * 612,
    0,
    p,
  );
  texture(0.099, 0, noise, 'multiply', 1.29);
  texture(0.15, 0, noise, 'soft-light');
}
