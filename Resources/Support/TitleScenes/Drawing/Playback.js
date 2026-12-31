// A title is evaluated by the existing frame clock, including reverse seeks,
// split clips and renders that request frames out of playback order.
const screenCanvas = document.getElementById('stage');
const initial = JSON.parse(document.getElementById('dogsc-params').textContent);
const keys = Object.keys(initial).slice(0, scene.fields);
let input = {};
let words = Object.values(initial);
let span = scene.duration;
let editorSize, editorLayer;
let bgPhoto = (['ending','chapter','rewind'].includes(scene.id) && chosenImage(appearance.picture)) || document.getElementById('frozen');
const photoReady = Promise.all(Array.from(document.images, im => im.decode()));

const footer = {
  bars: [800, 780],
  blackout: [800, 462],
  caw: [800, 155],
  tapThree: [425, 467],
}[scene.id];

function optionalLabel(t, value) {
  if (!footer || !value.trim()) return;
  const [x, baseY] = footer;
  const isTestPattern = scene.id === 'bars';
  const y = isTestPattern ? view.y + 0.88 * view.h : scene.id === 'caw' && tall ? baseY - 135 : baseY;
  const p = isTestPattern ? 1 : enter(t, 0.18, 0.38) * gone(t, scene.duration - 0.44, scene.duration - 0.16);
  if (!p) return;
  const size = scene.overlay ? 54 : 72;
  layer(
    () => {
      drawn(
        value,
        0,
        0,
        size,
        '#fff',
        '#0c1929ca',
        9,
        3,
        0,
        scene.overlay ? 706 : Math.min(1370, view.w * 0.86),
      );
    },
    x,
    y + (1 - p) * 24,
    0,
    1,
    1,
    p,
  );
}

// The original compositions use a 1600 × 900 grid. On narrow displays,
// keep the subject inside this safe area and draw the actual backdrop all
// the way out to the viewport. Only left-aligned elements specify an origin.
const narrowLayout = {
  opening: [1100, H, 0],
  profile: [1085, H, 0],
  typewriter: [1240],
  comic: [1140, H, 0],
  locationTag: [1120, H, 0],
  later: [1360],
  chapter: [980, 1640],
  interference: [1200],
  countdown: [1080],
  ending: [980, 1510],
  puzzled: [1130],
  clowned: [1140],
  notSure: [1160],
  insolent: [980, 1480],
  stuck: [1270],
  caw: [1350],
  rolling: [1030],
  rewind: [1400],
  shieldUp: [1000, 1370],
  placard: [1400],
  notice: [1590, 1800],
  disclaim: [1010, H, 0],
  holdThree: [1020, H, 0],
  tapThree: [975, H, 0],
  thumbUp: [880, H, 0],
  twoCoins: [870, H, 0],
  keepIt: [925, H, 0],
  followMe: [965, H, 0],
  moment: [1230],
  flipTime: [890, 1050],
};

function render(t, elapsed) {
  const width = Math.max(2, editorSize?.width || innerWidth),
    height = Math.max(2, editorSize?.height || innerHeight);
  if (screenCanvas.width !== width) screenCanvas.width = width;
  if (screenCanvas.height !== height) screenCanvas.height = height;
  g = screenCanvas.getContext('2d');
  g.clearRect(0, 0, width, height);
  tall = width / height < 0.92;
  const [safeWidth = W, safeHeight = H, alignment = 0.5] = (tall && narrowLayout[scene.id]) || [];
  const k = Math.min(width / safeWidth, height / safeHeight);
  const x = (width - W * k) * alignment;
  const margin = tall && scene.overlay ? Math.min(0.04 * height, k * 110) : 0;
  const y = (height - H * k) * scene.anchor + margin * (1 - 2 * scene.anchor);
  view = { x: -x / k, y: -y / k, w: width / k, h: height / k, R: (width - x) / k, B: (height - y) / k };
  g.save();
  g.setTransform(k, 0, 0, k, x, y);
  g.imageSmoothingQuality = 'high';
  g.lineCap = g.lineJoin = 'round';
  g.beginPath();
  draw(t, words);
  optionalLabel(t, words[0]);
  g.restore();
  drawLayers(elapsed, span, width, height, input);
}

window.dogsc = {
  async seek(t) {
    await photoReady;
    t = clamp(t, 0, span);
    // Keep the scan and static moving when an interruption is extended.
    if (scene.id === 'bars' || scene.id === 'interference') {
      render(t, t);
      return;
    }
    // Extending a title adds a hold in the middle. Its exit stays at the
    // end of the clip, without stretching or looping the entrance sound.
    const local = t - clamp(t - scene.poster, 0, span - scene.duration);
    render(clamp(local, 0, scene.duration), t);
  },
  // Only the local, trusted designer replaces the in-memory description.
  design(next, seconds, size, selected) {
    editorSize = size;
    editorLayer = selected;
    design = next;
    appearance = design.style;
    bgPhoto = (['ending','chapter','rewind'].includes(scene.id) && chosenImage(appearance.picture)) || document.getElementById('frozen');
    if (scene.id === 'studio') {
      scene.duration = seconds;
      scene.overlay = !appearance.background;
    }
  },
  params(values) {
    input = values;
    words = keys.map((key) => String(values[key] ?? initial[key]));
    const override = Number(values.dogscTitleSpan);
    span = scene.id === 'studio' && override > 0 ? override : Math.max(scene.duration, override || 0);
  },
};
