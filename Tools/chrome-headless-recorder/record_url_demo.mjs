#!/usr/bin/env node
/**
 * End-to-end non-disruptive Chrome capture -> DogSC pseudo-headless import & 3D zoom export.
 *
 * Example:
 *   node Tools/chrome-headless-recorder/record_url_demo.mjs \
 *     --url http://127.0.0.1:5175/discovery \
 *     --actions '[{"type":"wait","ms":1000},{"type":"clickText","text":"段永平"},{"type":"wait","ms":1200}]' \
 *     --out-project /tmp/demo.dogscproject \
 *     --out-mp4 /tmp/demo.mp4
 */
import fs from 'fs';
import path from 'path';
import { fileURLToPath } from 'url';
import { DogSCBrowserRecorder, runDogSCHeadless } from './dogsc_browser_recorder.mjs';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const repoRoot = path.resolve(__dirname, '../..');

function parseArgs(argv) {
  const out = {};
  for (let i = 2; i < argv.length; i++) {
    const k = argv[i];
    if (!k.startsWith('--')) continue;
    const key = k.slice(2);
    const next = argv[i + 1];
    if (!next || next.startsWith('--')) {
      out[key] = true;
    } else {
      out[key] = next;
      i++;
    }
  }
  return out;
}

async function main() {
  const args = parseArgs(process.argv);
  if (!args.url || !args['out-mp4']) {
    console.error('Usage: record_url_demo.mjs --url <URL> --out-mp4 <OUT.mp4> [--out-project <P.dogscproject>] [--actions <JSON|path.json>] [--audio <AUDIO>] [--title <TITLE>] [--dogsc-bin <BIN>] [--bg <PRESET>] [--frame-style <STYLE>] [--zoom-scale <1.6>] [--fps <30|60>]');
    process.exit(2);
  }

  const defaultCandidates = [
    path.join(repoRoot, '.build/local/DogSC Headless.app/Contents/MacOS/dogsc-headless'),
    path.join(repoRoot, '.build/local/DogSC Dev.app/Contents/MacOS/DogSC'),
  ];
  const dogscBin =
    args['dogsc-bin'] ||
    defaultCandidates.find((p) => fs.existsSync(p)) ||
    defaultCandidates[0];
  if (!fs.existsSync(dogscBin)) {
    throw new Error(`DogSC binary not found at ${dogscBin}. Run: bash scripts/build-headless.sh`);
  }

  let actions = [];
  if (args.actions) {
    const raw = fs.existsSync(args.actions) ? fs.readFileSync(args.actions, 'utf8') : args.actions;
    actions = JSON.parse(raw);
  }

  const outMp4 = path.resolve(args['out-mp4']);
  const outProject = path.resolve(
    args['out-project'] || outMp4.replace(/\.mp4$/i, '') + '.dogscproject'
  );
  const fps = Number(args.fps || 30);

  const recorder = new DogSCBrowserRecorder({
    width: 1920,
    height: 1080,
    userDataDir: args['user-data-dir'] || null,
    storageState: args['storage-state'] || null,
  });

  await recorder.launch();
  await recorder.goto(args.url);

  for (const step of actions) {
    switch (step.type) {
      case 'wait':
        await recorder.wait(step.ms ?? 800);
        break;
      case 'goto':
        await recorder.goto(step.url, step.waitUntil ?? 'networkidle');
        break;
      case 'moveTo':
        await recorder.moveTo(step.x, step.y, step.ms ?? 450);
        break;
      case 'clickPoint':
        await recorder.clickPoint(step.x, step.y, step);
        break;
      case 'clickSelector':
        await recorder.clickSelector(step.selector, step);
        break;
      case 'clickText':
        await recorder.clickText(step.text, step);
        break;
      case 'scrollBy':
        await recorder.scrollBy(step.deltaY ?? 450, step.ms ?? 600);
        break;
      default:
        throw new Error(`Unsupported action type: ${step.type}`);
    }
  }

  const capture = await recorder.finish({ fps });

  const importArgs = [
    '--headless-import',
    '--video',
    capture.videoPath,
    '--pointers',
    capture.pointersPath,
    '--out-project',
    outProject,
    '--url',
    args.url,
    '--title',
    args.title || 'Chrome Auto Demo',
    '--frame-style',
    args['frame-style'] || 'browserDark',
    '--bg',
    args.bg || 'auroraFluid',
    '--cursor-style',
    args['cursor-style'] || 'glide',
    '--resolution',
    args.resolution || '1080p',
    '--fps',
    String(fps),
    '--zoom-scale',
    String(args['zoom-scale'] || 1.6),
    '--auto-zoom',
  ];
  if (args.audio) {
    importArgs.push('--audio', path.resolve(args.audio));
  }

  const imported = runDogSCHeadless(dogscBin, importArgs);
  const exported = runDogSCHeadless(dogscBin, [
    '--headless-export',
    '--project',
    imported.project,
    '--out',
    outMp4,
    '--resolution',
    args.resolution || '1080p',
    '--fps',
    String(fps),
    '--quality',
    args.quality || 'high',
  ]);

  console.log(
    JSON.stringify(
      {
        ok: true,
        capture: {
          eventCount: capture.eventCount,
          clickCount: capture.clickCount,
        },
        imported,
        exported,
      },
      null,
      2
    )
  );
}

main().catch((err) => {
  console.error(err);
  process.exit(1);
});
