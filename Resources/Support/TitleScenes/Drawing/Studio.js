// A template supplies data only. All time is local to the current take.
let design = JSON.parse(document.getElementById('dogsc-design').textContent);
let appearance = design.style;
const families = {
  modern: '"PingFang SC",-apple-system,sans-serif',
  rounded: 'ui-rounded,"Hiragino Maru Gothic ProN","PingFang SC",sans-serif',
  serif: '"Songti SC","STSong",Georgia,serif',
  mono: 'ui-monospace,Menlo,monospace',
};
function chosenFont(fallback) { return families[appearance.font] || fallback; }
function chosenImage(key) { return key ? document.getElementById(key) : null; }
function drawBlank() { if (appearance.background) fill(appearance.background); }

function drawNose(t) {
  const q = pop(ramp(t, 0.28, 0.56), 1.9) * appearance.noseScale;
  layer(() => {
    disk(0, 0, 87, paint(3, -71, 2, 78, ['#ff6a56', '#fb252a', '#b60631']), noir, 11);
    ellipse(-31, -39, 24, 14, -0.53, '#fff7e1');
  }, (appearance.noseX - 0.5) * 720, 70 + (appearance.noseY - 0.59) * 720, -0.29, q);
}
function drawPortrait(im, t, funny) {
  g.save();
  g.beginPath();
  g.arc(0, 0, 356, 0, twopi);
  g.clip();
  disk(0, 0, 356, '#fff6dc');
  imageFit(im, -356, -356, 712, 712);
  g.restore();
  disk(0, 0, 356, null, noir, 12);
  if (funny) drawNose(t);
}

function studioObject(item, value, w, h, progress) {
  const left = -w / 2, top = -h / 2;
  g.fillStyle = item.color;
  if (item.kind === 'text') {
    const face = families[item.font];
    const full = value.split('\n');
    const lineH = h / full.length;
    const font = size => item.weight + ' ' + size + 'px ' + face;
    g.font = font(100);
    const measure = Math.max(1, ...full.map(s => g.measureText(s).width));
    g.font = font(Math.min(lineH * 0.81, w * 99 / measure));
    g.textBaseline = 'middle';
    g.textAlign = 'center';
    let lines = full;
    if (item.entrance === 'type' && progress < 1) {
      const units = Array.from(new Intl.Segmenter(undefined, {granularity:'grapheme'}).segment(value), s => s.segment);
      lines = units.slice(0, Math.ceil(progress * units.length)).join('').split('\n');
      g.textAlign = 'left';
    }
    lines.forEach((s, i) => {
      const x = g.textAlign === 'left' ? -g.measureText(full[i]).width / 2 : 0;
      g.fillText(s, x, top + lineH * (i + 0.5));
    });
  } else if (item.kind === 'image') {
    const im = chosenImage(item.asset);
    if (!im || !im.naturalWidth) return;
    const f = Math.min(w / im.naturalWidth, h / im.naturalHeight);
    const a = im.naturalWidth * f, b = im.naturalHeight * f;
    g.beginPath();
    g.roundRect(-a / 2, -b / 2, a, b, Math.min(a, b) * item.radius);
    g.clip();
    g.drawImage(im, -a / 2, -b / 2, a, b);
  } else if (item.kind === 'ellipse') {
    ellipse(0, 0, w / 2, h / 2, 0, item.color);
  } else if (item.kind === 'star' || item.kind === 'heart') {
    const n = Math.min(w,h);
    g.scale(n / 160, n / 160);
    const shape = item.kind === 'star'
      ? 'M0 -80 L22 -28 79 -23 36 14 48 73 0 43 -48 73 -36 14 -79 -23 -22 -28Z'
      : 'M0 70C-10 60 -78 14 -78 -24C-78 -71 -22 -83 0 -48C22 -83 78 -71 78 -24C78 14 10 60 0 70Z';
    path(shape, item.color);
  } else if (item.kind === 'arrow') {
    const head = Math.min(w * 0.45, h * 0.85), stem = Math.min(w * 0.06, h * 0.15);
    g.beginPath();
    g.moveTo(left, -stem);
    g.lineTo(-left - head, -stem);
    g.lineTo(-left - head, top);
    g.lineTo(-left, 0);
    g.lineTo(-left - head, -top);
    g.lineTo(-left - head, stem);
    g.lineTo(left, stem);
    g.fill();
  } else box(left, top, w, h, Math.min(w,h) * (item.kind === 'line' ? 0.5 : item.radius), item.color);
}

// Compute every pose from time. The same frame is produced by playback,
// backwards scrubbing and a parallel export requesting the last frame first.
function drawLayers(t, duration, width, height, params) {
  if (!design.layers.length) return;
  g.save();
  const ratio = appearance.layerAspect;
  if (ratio > 0) {
    const w = Math.min(width, height * ratio), h = Math.min(height, width / ratio);
    g.translate((width - w) * (appearance.layerX ?? 0.5), (height - h) * (appearance.layerY ?? 0.5));
    width = w;
    height = h;
  }
  for (const item of design.layers) {
    const editing = item.id === editorLayer;
    const local = editing ? item.enter : t - item.delay;
    if (local < 0) continue;
    const available = Math.max(0, duration - item.delay);
    const stretch = Math.min(1, available / Math.max(0.001, item.enter + item.exit));
    const p = !item.enter || item.entrance === 'still' ? 1 : clamp(local / Math.max(0.001, item.enter * stretch));
    const leave = editing || !item.exit ? 0 : ease(clamp(1 - (duration - t) / Math.max(0.001, item.exit * stretch)));
    const show = out(p), entry = item.entrance;
    const w = width * item.width, h = height * item.height;
    const x = width * item.x - (entry === 'slide' ? 0.2 * width * (1 - show) : 0);
    const y = height * item.y + (entry === 'rise' ? (1 - show) * h * 0.86 : 0);
    const scale = Math.max(0.001, (entry === 'pop' || entry === 'spin' ? pop(p,1.24) : 1) * (1 - 0.12 * leave));
    const angle = item.angle * pi / 180 - (entry === 'spin' ? (1 - show) * pi * 0.58 : 0);
    const alpha = entry === 'fade' ? smooth(p) : Math.min(1, p * 4);
    const value = String(params['title-' + item.id] ?? item.text);
    layer(() => {
      if ((entry === 'wipe' || entry === 'scan') && show < 1) {
        g.beginPath();
        g.rect(-w / 2, -h, w * show, h * 2);
        g.clip();
      }
      studioObject(item, value, w, h, p);
      if (entry === 'scan' && p < 1) {
        const edge = w * (show - 0.5);
        g.shadowColor = '#49ccff'; g.shadowBlur = h * 0.18;
        seg(edge, -h/2, edge, h/2, '#b9faff', Math.max(1, w * 0.009));
      }
    }, x, y, angle, scale, scale, item.opacity * (1 - leave) * alpha);
  }
  g.restore();
}
