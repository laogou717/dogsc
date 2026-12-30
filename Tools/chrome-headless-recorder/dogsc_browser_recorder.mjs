import fs from 'fs';
import path from 'path';
import { execFileSync, spawn } from 'child_process';
import { createRequire } from 'module';

const require = createRequire(import.meta.url);

function loadPlaywright() {
  const candidates = [
    process.env.PLAYWRIGHT_MODULE_PATH,
    'playwright-core',
    'playwright',
  ].filter(Boolean);
  for (const mod of candidates) {
    try {
      return require(mod);
    } catch {
      // Try next candidate
    }
  }
  throw new Error(
    'Could not load playwright-core or playwright. Install playwright-core or set PLAYWRIGHT_MODULE_PATH.'
  );
}

function defaultChromeExecutable() {
  const macChrome = '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome';
  if (fs.existsSync(macChrome)) return macChrome;
  return undefined;
}

function easeOutCubic(t) {
  return 1 - Math.pow(1 - t, 3);
}

/**
 * Non-disruptive headless Chrome recorder that outputs:
 *  1) 1080p H.264 VideoToolbox .mov
 *  2) DogSC native PointerEventRecord JSONL (60 Hz cursor glide + exact clicks)
 *
 * Runs completely in the background without stealing macOS focus or moving the
 * user's physical mouse.
 */
export class DogSCBrowserRecorder {
  constructor(options = {}) {
    this.width = options.width ?? 1920;
    this.height = options.height ?? 1080;
    this.locale = options.locale ?? 'zh-CN';
    this.executablePath = options.executablePath ?? defaultChromeExecutable();
    this.userDataDir = options.userDataDir ?? null;
    this.storageState = options.storageState ?? null;
    this.workDir = options.workDir ?? fs.mkdtempSync(path.join(process.env.TMPDIR || '/tmp', 'dogsc-chrome-'));
    this.browser = null;
    this.context = null;
    this.page = null;
    this.startedAtMs = 0;
    this.cursorX = this.width * 0.5;
    this.cursorY = this.height * 0.5;
    this.events = [];
    this.videoDir = path.join(this.workDir, 'raw_video');
    fs.mkdirSync(this.videoDir, { recursive: true });
  }

  nowSeconds() {
    if (!this.startedAtMs) return 0;
    return Math.max(0, (performance.now() - this.startedAtMs) / 1000);
  }

  recordEvent(kind, x, y, cursorAssetID = 'system.arrow') {
    const nx = Math.min(Math.max(x / this.width, 0), 1);
    const ny = Math.min(Math.max(y / this.height, 0), 1);
    this.events.push({
      time: Number(this.nowSeconds().toFixed(4)),
      location: { x: Number(nx.toFixed(5)), y: Number(ny.toFixed(5)) },
      kind,
      modifiers: [],
      cursorAssetID,
    });
  }

  async launch() {
    const { chromium } = loadPlaywright();
    const launchOpts = {
      headless: true,
      executablePath: this.executablePath,
      args: [
        '--no-sandbox',
        '--disable-gpu-sandbox',
        `--window-size=${this.width},${this.height}`,
        '--hide-scrollbars',
      ],
    };

    const contextOpts = {
      viewport: { width: this.width, height: this.height },
      deviceScaleFactor: 1,
      locale: this.locale,
      recordVideo: {
        dir: this.videoDir,
        size: { width: this.width, height: this.height },
      },
    };
    if (this.storageState && fs.existsSync(this.storageState)) {
      contextOpts.storageState = this.storageState;
    }

    if (this.userDataDir) {
      this.context = await chromium.launchPersistentContext(this.userDataDir, {
        ...launchOpts,
        ...contextOpts,
      });
      this.page = this.context.pages()[0] || (await this.context.newPage());
    } else {
      this.browser = await chromium.launch(launchOpts);
      this.context = await this.browser.newContext(contextOpts);
      this.page = await this.context.newPage();
    }

    // Mark t=0 right when the recorded page is alive.
    this.startedAtMs = performance.now();
    this.recordEvent('move', this.cursorX, this.cursorY, 'system.arrow');
    return this.page;
  }

  async goto(url, waitUntil = 'networkidle') {
    await this.page.goto(url, { waitUntil, timeout: 30000 });
    await this.wait(450);
  }

  async wait(ms) {
    await this.page.waitForTimeout(ms);
  }

  async moveTo(targetX, targetY, durationMs = 420, cursorAssetID = 'system.arrow') {
    const startX = this.cursorX;
    const startY = this.cursorY;
    const steps = Math.max(8, Math.round(durationMs / 16.6));
    const stepDelay = durationMs / steps;
    for (let i = 1; i <= steps; i++) {
      const t = easeOutCubic(i / steps);
      const x = startX + (targetX - startX) * t;
      const y = startY + (targetY - startY) * t;
      await this.page.mouse.move(x, y);
      this.cursorX = x;
      this.cursorY = y;
      this.recordEvent('move', x, y, i === steps ? cursorAssetID : 'system.arrow');
      await this.page.waitForTimeout(stepDelay);
    }
  }

  async clickPoint(x, y, options = {}) {
    const moveMs = options.moveMs ?? 480;
    const holdAfterMs = options.holdAfterMs ?? 900;
    const button = options.button ?? 'left';
    await this.moveTo(x, y, moveMs, 'system.pointing-hand');
    await this.page.waitForTimeout(70);
    await this.page.mouse.click(x, y, { button });
    this.recordEvent(
      button === 'right' ? 'rightClick' : 'leftClick',
      x,
      y,
      'system.pointing-hand'
    );
    if (holdAfterMs > 0) {
      await this.page.waitForTimeout(holdAfterMs);
    }
  }

  async clickLocator(locator, options = {}) {
    await locator.scrollIntoViewIfNeeded({ timeout: 10000 });
    await this.page.waitForTimeout(160);
    const box = await locator.boundingBox();
    if (!box) {
      throw new Error('Target element has no visible bounding box.');
    }
    const cx = box.x + box.width * (options.offsetX ?? 0.5);
    const cy = box.y + box.height * (options.offsetY ?? 0.5);
    await this.clickPoint(cx, cy, options);
  }

  async clickSelector(selector, options = {}) {
    const loc = this.page.locator(selector).first();
    await loc.waitFor({ state: 'visible', timeout: 15000 });
    await this.clickLocator(loc, options);
  }

  async clickText(text, options = {}) {
    const loc = this.page.getByText(text, { exact: Boolean(options.exact) }).first();
    await loc.waitFor({ state: 'visible', timeout: 15000 });
    await this.clickLocator(loc, options);
  }

  async scrollBy(deltaY, durationMs = 600) {
    const steps = Math.max(6, Math.round(durationMs / 33));
    const perStep = deltaY / steps;
    for (let i = 0; i < steps; i++) {
      await this.page.mouse.wheel(0, perStep);
      this.recordEvent('move', this.cursorX, this.cursorY, 'system.arrow');
      await this.page.waitForTimeout(durationMs / steps);
    }
  }

  async finish({ fps = 30 } = {}) {
    // End cursor anchor so DogSC keeps cursor visible through the final frame.
    this.recordEvent('move', this.cursorX, this.cursorY, 'system.arrow');
    const video = this.page.video();
    await this.context.close();
    if (this.browser) await this.browser.close();

    const rawWebm = await video.path();
    const movPath = path.join(this.workDir, 'chrome_capture.mov');
    const pointersPath = path.join(this.workDir, 'pointer.jsonl');

    // Transcode WebM to CFR H.264 VideoToolbox MOV for zero-drift AVFoundation ingestion.
    execFileSync(
      'ffmpeg',
      [
        '-y',
        '-i',
        rawWebm,
        '-r',
        String(fps),
        '-c:v',
        'h264_videotoolbox',
        '-b:v',
        '12M',
        '-pix_fmt',
        'yuv420p',
        '-movflags',
        '+faststart',
        movPath,
      ],
      { stdio: 'pipe' }
    );

    // Ensure monotonically sorted timestamps and write native JSONL.
    this.events.sort((a, b) => a.time - b.time);
    const jsonl = this.events.map((e) => JSON.stringify(e)).join('\n') + '\n';
    fs.writeFileSync(pointersPath, jsonl, 'utf8');

    return {
      workDir: this.workDir,
      rawWebm,
      videoPath: movPath,
      pointersPath,
      eventCount: this.events.length,
      clickCount: this.events.filter((e) => e.kind === 'leftClick' || e.kind === 'rightClick').length,
    };
  }
}

export function runDogSCHeadless(dogscBinary, args) {
  const out = execFileSync(dogscBinary, args, {
    encoding: 'utf8',
    maxBuffer: 20 * 1024 * 1024,
  });
  const lines = out.trim().split('\n').filter(Boolean);
  const last = lines[lines.length - 1] || '{}';
  return JSON.parse(last);
}

export function spawnDogSCDaemon(dogscBinary, projectPath, extraArgs = []) {
  return new Promise((resolve, reject) => {
    const child = spawn(
      dogscBinary,
      ['--headless-daemon', '--project', projectPath, ...extraArgs],
      { stdio: ['ignore', 'pipe', 'pipe'] }
    );
    let buf = '';
    let settled = false;
    child.stdout.on('data', (chunk) => {
      buf += chunk.toString('utf8');
      const nl = buf.indexOf('\n');
      if (!settled && nl !== -1) {
        settled = true;
        try {
          const info = JSON.parse(buf.slice(0, nl).trim());
          resolve({ child, info });
        } catch (err) {
          child.kill('SIGTERM');
          reject(err);
        }
      }
    });
    child.on('error', (err) => {
      if (!settled) {
        settled = true;
        reject(err);
      }
    });
    child.on('exit', (code) => {
      if (!settled) {
        settled = true;
        reject(new Error(`DogSC headless daemon exited early with code ${code}`));
      }
    });
  });
}

export async function callDogSCRPC(endpoint, method, params = {}) {
  const res = await fetch(`http://127.0.0.1:${endpoint.port}/rpc`, {
    method: 'POST',
    headers: {
      'Content-Type': 'application/json',
      Authorization: `Bearer ${endpoint.token}`,
    },
    body: JSON.stringify({ method, params }),
  });
  const json = await res.json();
  if (json.error) throw new Error(`DogSC RPC ${method} failed: ${json.error}`);
  return json.result;
}
