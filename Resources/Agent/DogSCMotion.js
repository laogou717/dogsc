// DogSC HTML motion helpers. All times are local seconds, angles in degrees.
// No player, frame history or DOM ownership. A seek reconstructs the same pose.
const DogSCMotion = (() => {
  const rad = Math.PI / 180;
  const clamp = (x, min = 0, max = 1) => Math.min(max, Math.max(min, x));
  const mix = (a, b, u) => a + (b - a) * u;
  function smooth(t, a, b) {
    const u = clamp((t - a) / (b - a));
    return u * u * (3 - 2 * u);
  }

  // cubic-bezier(x1,0,x2,1). Invert its time coordinate once per preset.
  function profile(x1, x2) {
    const n = 2048, values = new Float64Array(n + 1);
    for (let i = 1; i < n; i++) {
      let lo = 0, hi = 1;
      for (let j = 0; j < 24; j++) {
        const u = (lo + hi) / 2, v = 1 - u;
        const x = 3 * u * v * (v * x1 + u * x2) + u ** 3;
        if (x < i / n) lo = u;
        else hi = u;
      }
      values[i] = smooth((lo + hi) / 2, 0, 1);
    }
    values[n] = 1;
    function at(x) {
      const f = clamp(x) * n, i = Math.min(n - 1, Math.floor(f));
      return mix(values[i], values[i + 1], f - i);
    }
    at.mid = .125 + .375 * (x1 + x2);
    return at;
  }
  const curves = Object.freeze({
    sweep: profile(.878, 0), reframe: profile(.767, .032), detail: profile(.657, .065),
    reach: profile(.595, .003), flick: profile(.879, .06), point: profile(.61, .124)
  });
  // beat means 50% displacement, independent of shot length.
  function move(t, beat, duration, kind = 'detail') {
    const curve = curves[kind];
    if (!(duration > 0) || !curve) throw new RangeError('Invalid motion duration or preset');
    return curve((t - beat) / duration + curve.mid);
  }
  function handoff(t, beat, {lead = 'sweep', follow = 'detail', duration = 1.34,
                              incoming = 1.04, lag = .041} = {}) {
    return [move(t, beat, duration, lead), move(t, beat + lag, incoming, follow)];
  }

  // The same plane drives CSS, pointer hit targets and screen-space reveals.
  function camera({x = 0, y = 0, anchor = [0, 0], scale = 1, pitch = 0, yaw = 0, roll = 0, distance = 2880} = {}) {
    const p = new DOMMatrix();
    p.m34 = -1 / distance;
    const m = new DOMMatrix().translate(x, y).multiplySelf(p)
      .scaleSelf(scale, scale, scale).rotateSelf(pitch, yaw, roll).translateSelf(-anchor[0], -anchor[1]);
    function project(x, y) {
      const w = m.m14 * x + m.m24 * y + m.m44;
      return [(m.m11 * x + m.m21 * y + m.m41) / w, (m.m12 * x + m.m22 * y + m.m42) / w];
    }
    function local(x, y) {
      const a = m.m11 - x * m.m14, b = m.m21 - x * m.m24, c = x * m.m44 - m.m41;
      const d = m.m12 - y * m.m14, e = m.m22 - y * m.m24, f = y * m.m44 - m.m42;
      const det = a * e - b * d;
      if (Math.abs(det) < 1e-9) throw new RangeError('Camera plane is edge-on');
      return [(c * e - b * f) / det, (a * f - c * d) / det];
    }
    return {matrix: m, project, local};
  }

  // Coordinates describe the tip at rest. During flight rotate about the
  // body centre. Pass lock(t) for a drag to keep the tip on a moving handle.
  function pointer(t, {from, to, start, end, kind = 'reach', bend = .07, turn = .85,
                       size = 1, press, release = press, lock, rest = -34}) {
    const curve = curves[kind], span = end - start;
    if (!(span > 0) || !curve) throw new RangeError('Invalid stroke duration or preset');
    const u = clamp((t - start) / span), k = curve(u);
    const dx = to[0] - from[0], dy = to[1] - from[1], h = 4 * bend * k * (1 - k);
    let x = from[0] + dx * k - dy * h, y = from[1] + dy * k + dx * h;
    const tangent = 4 * bend * (1 - 2 * curve(u - .024 / span));
    // Unwrap the chord once. A tangent crossing the opposite heading
    // must not flip the pointer by a half turn during a fast exit.
    const heading = Math.atan2(dx, -dy) / rad;
    const mid = curve.mid + .02;
    const lean = smooth(u, 0, mid) * (kind === 'flick' ? 1 : 1 - smooth(u, mid, 1));
    const delta = ((heading - rest + 540) % 360) - 180 + Math.atan(tangent) / rad;
    const angle = rest + clamp(delta, -93, 143) * lean * turn * Math.min(1, Math.hypot(dx, dy) / 228);
    x += 40 * size * (Math.sin(angle * rad) - Math.sin(rest * rad));
    y -= 40 * size * (Math.cos(angle * rad) - Math.cos(rest * rad));
    let down = 0;
    if (press != null) {
      down = smooth(t, press - .072, press) * (1 - smooth(t, release, release + .143));
      if (lock && t >= end) [x, y] = lock(Math.min(t, release));
    }
    return {x, y, angle, size: size * (1 - .188 * down), down};
  }

  // Keep the entire line laid out, including the unrevealed suffix. Seeking
  // backwards or replacing the editable text reconstructs the same prefix.
  const lines = new WeakMap();
  const graphemes = new Intl.Segmenter(undefined, {granularity: 'grapheme'});
  function typewriter(label, progress, caret) {
    const svg = label.namespaceURI === 'http://www.w3.org/2000/svg';
    let row = lines.get(label);
    const text = label.textContent;
    if (!row || row.text !== text || label.firstChild !== row.first) {
      const units = Array.from(graphemes.segment(text), ({segment}) => {
        const unit = svg ? document.createElementNS(label.namespaceURI, 'tspan') : document.createElement('span');
        // The editor still selects and edits the original line as one object.
        unit.setAttribute('class', 'dogsc-unit');
        unit.textContent = segment;
        unit.style.cssText = 'white-space:pre;padding:0;margin:0';
        return unit;
      });
      label.replaceChildren(...units);
      row = {text, units, first: label.firstChild, shown: -1};
      lines.set(label, row);
    }
    const n = row.units.length, shown = Math.floor(clamp(progress) * n);
    if (row.shown !== shown) {
      row.units.forEach((u, i) => u.style.visibility = i < shown ? 'inherit' : 'hidden');
      row.shown = shown;
    }
    if (caret) {
      caret.style.visibility = n && progress >= 0 && progress <= 1 ? 'inherit' : 'hidden';
      if (n && progress >= 0 && progress <= 1) {
        const edge = row.units[Math.max(0, shown - 1)];
        if (svg) {
          const count = edge.getNumberOfChars();
          if (count) {
            const p = shown ? edge.getEndPositionOfChar(count-1) : edge.getStartPositionOfChar(0);
            caret.setAttribute('x', p.x);
          } else {
            caret.style.visibility = 'hidden';
          }
        } else {
          caret.style.left = (edge.offsetLeft + (shown ? edge.offsetWidth : 0)) + 'px';
          caret.style.top = edge.offsetTop + 'px';
        }
      }
    }
    return shown;
  }
  return Object.freeze({move, handoff, camera, pointer, typewriter, smooth, mix, clamp});
})();
