#!/usr/bin/env node
/**
 * EXPERIMENTAL DEVELOPER BENCHMARK SCRIPT (Not part of AGY-Pet runtime).
 *
 * AGY-Pet itself is 100% local-first with zero cloud API dependencies.
 * This standalone A/B harness is strictly for optional developer latency comparisons
 * between Gemini Live API (v1beta raw WebSocket) and local agy-petd.
 *
 * Requires Node.js 22+ (uses built-in WebSocket and fetch; zero npm dependencies).
 *
 * Key loading order (never prints or logs key values):
 *   1. GEMINI_API_KEY environment variable
 *   2. ~/.config/agy-pet/gemini.env (GEMINI_API_KEY=...)
 *
 * Usage examples:
 *   node scripts/experimental/test_gemini_live.mjs --check-key
 *   node scripts/experimental/test_gemini_live.mjs --list-voices --lang zh-CN --gender female --limit 20
 *   node scripts/experimental/test_gemini_live.mjs --prompt "你好呀，简单自我介绍一下" --play
 *   node scripts/experimental/test_gemini_live.mjs --prompt "帮我给 daemon 模块补个单测" --voice Kore
 *   node scripts/experimental/test_gemini_live.mjs --audio /tmp/sample.wav --compare --play
 */

import { spawn } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';

const DEFAULT_API_BASE = 'https://generativelanguage.googleapis.com';
const DEFAULT_WS_BASE = 'wss://generativelanguage.googleapis.com';
const DEFAULT_MODEL = 'gemini-4-live';
const DEFAULT_DAEMON_URL = 'http://127.0.0.1:17388';
const INPUT_RATE = 16000;
const OUTPUT_RATE = 24000;

const DEFAULT_SYSTEM_PROMPT = [
  '你是桌宠「大肥鱼」，性格元气软萌、简洁自然，说话像坐在桌边的熟人，禁止客服腔。',
  '普通闲聊直接用简短口语中文回答（1~2句）。',
  '如果对方要求改代码、修 Bug、跑测试或新开 IDE 任务，调用 dispatch_task 并同时口头简短确认。',
  '如果对方要求打开/关闭应用、查网页、发消息，调用 computer_control。',
  '如果对方要求演示所有表情/动作，调用 start_showcase。',
  '如果对方问电脑 CPU/内存/电量状态，调用 get_system_status。',
].join('\n');

const LIVE_TOOLS = [
  {
    functionDeclarations: [
      {
        name: 'dispatch_task',
        description: '把改代码、修 Bug、跑测试等开发任务派发给 IDE Agent 异步执行。',
        behavior: 'NON_BLOCKING',
        parameters: {
          type: 'OBJECT',
          properties: {
            prompt: { type: 'STRING', description: '清晰完整的任务指令' },
          },
          required: ['prompt'],
        },
      },
      {
        name: 'computer_control',
        description: '执行本机轻量操作（打开/关闭应用、关闭浏览器标签页、打开网页、搜索、发消息确认卡）。',
        behavior: 'NON_BLOCKING',
        parameters: {
          type: 'OBJECT',
          properties: {
            type: { type: 'STRING', description: 'open_app | close_app | close_tab | open_url | web_search | send_message' },
            app: { type: 'STRING' },
            tab: { type: 'STRING', description: 'close_tab 可选关键词（匹配标题或 URL）' },
            url: { type: 'STRING' },
            query: { type: 'STRING' },
            recipient: { type: 'STRING' },
            message: { type: 'STRING' },
          },
          required: ['type'],
        },
      },
      {
        name: 'start_showcase',
        description: '开始轮播演示桌面宠物全套表情与动作。',
        behavior: 'NON_BLOCKING',
        parameters: { type: 'OBJECT', properties: {} },
      },
      {
        name: 'get_system_status',
        description: '查询当前电脑 CPU、内存、Swap、电量与自身进程资源占用。',
        behavior: 'NON_BLOCKING',
        parameters: { type: 'OBJECT', properties: {} },
      },
    ],
  },
];

function parseArgs(argv) {
  const opts = {
    checkKey: false,
    listVoices: false,
    compare: false,
    play: false,
    useEphemeral: false,
    model: DEFAULT_MODEL,
    voice: '',
    thinking: '',
    lang: '',
    gender: '',
    pitch: '',
    search: '',
    limit: 30,
    prompt: '',
    audio: '',
    out: '/tmp/gemini-live-out.wav',
    system: DEFAULT_SYSTEM_PROMPT,
    daemon: DEFAULT_DAEMON_URL,
    apiBase: process.env.GEMINI_API_BASE || DEFAULT_API_BASE,
    wsBase: process.env.GEMINI_WS_BASE || DEFAULT_WS_BASE,
    timeoutMs: 30000,
    help: false,
  };

  for (let i = 0; i < argv.length; i++) {
    const a = argv[i];
    const next = () => {
      if (i + 1 >= argv.length) throw new Error(`Missing value for ${a}`);
      return argv[++i];
    };
    switch (a) {
      case '--help':
      case '-h':
        opts.help = true;
        break;
      case '--check-key':
        opts.checkKey = true;
        break;
      case '--list-voices':
        opts.listVoices = true;
        break;
      case '--compare':
        opts.compare = true;
        break;
      case '--play':
        opts.play = true;
        break;
      case '--ephemeral':
        opts.useEphemeral = true;
        break;
      case '--model':
        opts.model = next();
        break;
      case '--voice':
        opts.voice = next();
        break;
      case '--thinking':
        opts.thinking = next().toLowerCase();
        break;
      case '--lang':
        opts.lang = next();
        break;
      case '--gender':
        opts.gender = next();
        break;
      case '--pitch':
        opts.pitch = next();
        break;
      case '--search':
        opts.search = next();
        break;
      case '--limit':
        opts.limit = Number(next()) || 30;
        break;
      case '--prompt':
      case '-p':
        opts.prompt = next();
        break;
      case '--audio':
        opts.audio = next();
        break;
      case '--out':
        opts.out = next();
        break;
      case '--system':
        opts.system = next();
        break;
      case '--daemon':
        opts.daemon = next().replace(/\/+$/, '');
        break;
      case '--api-base':
        opts.apiBase = next().replace(/\/+$/, '');
        break;
      case '--ws-base':
        opts.wsBase = next().replace(/\/+$/, '');
        break;
      case '--timeout-ms':
        opts.timeoutMs = Number(next()) || 30000;
        break;
      default:
        throw new Error(`Unknown option: ${a}`);
    }
  }
  return opts;
}

function loadApiKey() {
  const fromEnv = (process.env.GEMINI_API_KEY || '').trim();
  if (fromEnv) return { key: fromEnv, source: 'env:GEMINI_API_KEY' };

  const envFile = path.join(os.homedir(), '.config', 'agy-pet', 'gemini.env');
  if (fs.existsSync(envFile)) {
    const content = fs.readFileSync(envFile, 'utf8');
    for (const rawLine of content.split(/\r?\n/)) {
      const line = rawLine.trim();
      if (!line || line.startsWith('#')) continue;
      const eq = line.indexOf('=');
      if (eq === -1) continue;
      const k = line.slice(0, eq).trim().replace(/^export\s+/, '');
      if (k !== 'GEMINI_API_KEY') continue;
      let v = line.slice(eq + 1).trim();
      if ((v.startsWith('"') && v.endsWith('"')) || (v.startsWith("'") && v.endsWith("'"))) {
        v = v.slice(1, -1);
      }
      if (v) return { key: v, source: envFile };
    }
  }
  return { key: '', source: '' };
}

function redact(text, secret) {
  let out = String(text || '');
  if (secret) out = out.split(secret).join('***');
  out = out.replace(/([?&](?:key|access_token)=)[^&\s]+/gi, '$1***');
  return out;
}

function encodeWavPCM16(pcmBuf, sampleRate) {
  const numChannels = 1;
  const bitsPerSample = 16;
  const byteRate = sampleRate * numChannels * (bitsPerSample / 8);
  const blockAlign = numChannels * (bitsPerSample / 8);
  const header = Buffer.alloc(44);
  header.write('RIFF', 0);
  header.writeUInt32LE(36 + pcmBuf.length, 4);
  header.write('WAVE', 8);
  header.write('fmt ', 12);
  header.writeUInt32LE(16, 16);
  header.writeUInt16LE(1, 20);
  header.writeUInt16LE(numChannels, 22);
  header.writeUInt32LE(sampleRate, 24);
  header.writeUInt32LE(byteRate, 28);
  header.writeUInt16LE(blockAlign, 32);
  header.writeUInt16LE(bitsPerSample, 34);
  header.write('data', 36);
  header.writeUInt32LE(pcmBuf.length, 40);
  return Buffer.concat([header, pcmBuf]);
}

function readWavAs16kMonoPCM16(filePath) {
  const buf = fs.readFileSync(filePath);
  if (buf.length < 44 || buf.toString('ascii', 0, 4) !== 'RIFF' || buf.toString('ascii', 8, 12) !== 'WAVE') {
    throw new Error(`Unsupported WAV file (expected RIFF/WAVE PCM16): ${filePath}`);
  }
  let pos = 12;
  let audioFormat = 0;
  let channels = 0;
  let sampleRate = 0;
  let bitsPerSample = 0;
  let dataStart = -1;
  let dataLen = 0;

  while (pos + 8 <= buf.length) {
    const chunkId = buf.toString('ascii', pos, pos + 4);
    const chunkSize = buf.readUInt32LE(pos + 4);
    const bodyStart = pos + 8;
    if (chunkId === 'fmt ' && chunkSize >= 16 && bodyStart + 16 <= buf.length) {
      audioFormat = buf.readUInt16LE(bodyStart);
      channels = buf.readUInt16LE(bodyStart + 2);
      sampleRate = buf.readUInt32LE(bodyStart + 4);
      bitsPerSample = buf.readUInt16LE(bodyStart + 14);
    } else if (chunkId === 'data') {
      dataStart = bodyStart;
      dataLen = Math.min(chunkSize, buf.length - bodyStart);
    }
    pos = bodyStart + chunkSize + (chunkSize % 2);
  }

  if (audioFormat !== 1 || bitsPerSample !== 16 || dataStart < 0 || channels < 1 || sampleRate <= 0) {
    throw new Error(
      `Only uncompressed 16-bit PCM WAV is supported (got format=${audioFormat}, bits=${bitsPerSample}, ch=${channels}, sr=${sampleRate}). Convert via: ffmpeg -i in.wav -ar 16000 -ac 1 -c:a pcm_s16le out.wav`
    );
  }

  const frameCount = Math.floor(dataLen / (2 * channels));
  const mono = new Float32Array(frameCount);
  for (let i = 0; i < frameCount; i++) {
    let sum = 0;
    for (let ch = 0; ch < channels; ch++) {
      sum += buf.readInt16LE(dataStart + (i * channels + ch) * 2) / 32768.0;
    }
    mono[i] = sum / channels;
  }

  if (sampleRate === INPUT_RATE) {
    const out = Buffer.alloc(frameCount * 2);
    for (let i = 0; i < frameCount; i++) {
      const clamped = Math.max(-1, Math.min(1, mono[i]));
      out.writeInt16LE(Math.round(clamped * 32767), i * 2);
    }
    return { pcm: out, rawWav: buf, durationSec: frameCount / INPUT_RATE };
  }

  const step = sampleRate / INPUT_RATE;
  const outFrames = Math.max(0, Math.floor(frameCount / step));
  const out = Buffer.alloc(outFrames * 2);
  for (let i = 0; i < outFrames; i++) {
    const p = i * step;
    const idx = Math.floor(p);
    const frac = p - idx;
    const s0 = mono[idx] ?? 0;
    const s1 = mono[idx + 1] ?? s0;
    const clamped = Math.max(-1, Math.min(1, s0 + (s1 - s0) * frac));
    out.writeInt16LE(Math.round(clamped * 32767), i * 2);
  }
  return { pcm: out, rawWav: buf, durationSec: outFrames / INPUT_RATE };
}

async function listVoices(opts, apiKey) {
  const url = new URL(`${opts.apiBase}/v1beta/voices`);
  url.searchParams.set('type', 'prebuilt');
  url.searchParams.set('page_size', String(Math.min(1000, Math.max(1, opts.limit))));
  if (opts.lang) url.searchParams.append('language_code', opts.lang);
  if (opts.gender) url.searchParams.append('gender', opts.gender);
  if (opts.pitch) url.searchParams.append('pitch', opts.pitch);
  if (opts.search) url.searchParams.set('search', opts.search);

  const t0 = performance.now();
  const resp = await fetch(url, {
    headers: { 'x-goog-api-key': apiKey },
  });
  const ms = Math.round(performance.now() - t0);
  const text = await resp.text();
  if (!resp.ok) {
    throw new Error(`GET /v1beta/voices failed (${resp.status}, ${ms}ms): ${redact(text.slice(0, 400), apiKey)}`);
  }
  const data = JSON.parse(text);
  return {
    voices: data.voices || [],
    ms,
    nextPageToken: data.next_page_token || data.nextPageToken || '',
  };
}

async function createEphemeralToken(opts, apiKey) {
  const now = Date.now();
  const body = {
    uses: 1,
    expireTime: new Date(now + 10 * 60 * 1000).toISOString(),
    newSessionExpireTime: new Date(now + 60 * 1000).toISOString(),
  };
  const t0 = performance.now();
  const resp = await fetch(`${opts.apiBase}/v1beta/auth_tokens`, {
    method: 'POST',
    headers: {
      'x-goog-api-key': apiKey,
      'Content-Type': 'application/json',
    },
    body: JSON.stringify(body),
  });
  const ms = Math.round(performance.now() - t0);
  const text = await resp.text();
  if (!resp.ok) {
    throw new Error(`POST /v1beta/auth_tokens failed (${resp.status}, ${ms}ms): ${redact(text.slice(0, 400), apiKey)}`);
  }
  const data = JSON.parse(text);
  if (!data.name) {
    throw new Error(`POST /v1beta/auth_tokens returned no token name (${ms}ms)`);
  }
  return { name: data.name, ms, expireTime: data.expireTime || '' };
}

function buildSetupMessage(opts) {
  const generationConfig = {
    responseModalities: ['AUDIO'],
  };
  if (opts.voice) {
    generationConfig.speechConfig = {
      voiceConfig: {
        prebuiltVoiceConfig: {
          voiceName: opts.voice,
        },
      },
    };
  }
  if (opts.thinking && opts.thinking !== 'minimal') {
    generationConfig.thinkingConfig = {
      thinkingLevel: opts.thinking.toUpperCase(),
    };
  }
  return {
    setup: {
      model: opts.model.startsWith('models/') ? opts.model : `models/${opts.model}`,
      generationConfig,
      systemInstruction: {
        parts: [{ text: opts.system }],
      },
      tools: LIVE_TOOLS,
      inputAudioTranscription: {},
      outputAudioTranscription: {},
    },
  };
}

function playWavMac(wavPath) {
  return new Promise((resolve) => {
    const child = spawn('afplay', [wavPath], { stdio: 'ignore' });
    child.on('exit', () => resolve());
    child.on('error', () => resolve());
  });
}

async function runGeminiLiveTurn(opts, apiKey, wavInfo) {
  let wsUrl;
  let tokenMs = 0;
  let authMode = 'api_key';
  if (opts.useEphemeral) {
    const tok = await createEphemeralToken(opts, apiKey);
    tokenMs = tok.ms;
    authMode = 'ephemeral_token';
    wsUrl = `${opts.wsBase}/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContentConstrained?access_token=${encodeURIComponent(tok.name)}`;
  } else {
    wsUrl = `${opts.wsBase}/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent?key=${encodeURIComponent(apiKey)}`;
  }

  const requireIdleStatus = Boolean(opts.thinking && opts.thinking !== 'minimal');
  const metrics = {
    authMode,
    tokenMs,
    connectMs: 0,
    setupMs: 0,
    ttfaMs: null,
    ttftMs: null,
    totalMs: 0,
    inputTranscript: '',
    outputTranscript: '',
    toolCalls: [],
    audioBytes: 0,
    audioDurationSec: 0,
    usageMetadata: null,
    closeCode: null,
    closeReason: '',
  };
  const pcmChunks = [];

  const tStart = performance.now();
  let tInputSent = null;

  await new Promise((resolve, reject) => {
    let settled = false;
    let setupDone = false;
    let awaitingToolFollowup = false;
    let toolFollowupTimer = null;
    const ws = new WebSocket(wsUrl);

    const timer = setTimeout(() => {
      if (!settled) {
        settled = true;
        if (toolFollowupTimer) clearTimeout(toolFollowupTimer);
        try { ws.close(); } catch {}
        reject(new Error(`Timed out after ${opts.timeoutMs}ms waiting for Gemini Live turn completion`));
      }
    }, opts.timeoutMs);

    const finish = (err) => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      if (toolFollowupTimer) clearTimeout(toolFollowupTimer);
      try { ws.close(1000, 'done'); } catch {}
      if (err) reject(err);
      else resolve();
    };

    const sendInputAfterSetup = async () => {
      tInputSent = performance.now();
      if (wavInfo) {
        // Stream 100ms chunks of 16kHz 16-bit LE mono PCM (3200 bytes/chunk)
        const chunkBytes = 3200;
        for (let offset = 0; offset < wavInfo.pcm.length; offset += chunkBytes) {
          if (settled || ws.readyState !== WebSocket.OPEN) return;
          const slice = wavInfo.pcm.subarray(offset, offset + chunkBytes);
          ws.send(JSON.stringify({
            realtimeInput: {
              audio: {
                data: slice.toString('base64'),
                mimeType: 'audio/pcm;rate=16000',
              },
            },
          }));
          // Pace lightly faster than real-time for deterministic WAV testing
          await new Promise((r) => setTimeout(r, 40));
        }
        if (settled || ws.readyState !== WebSocket.OPEN) return;
        ws.send(JSON.stringify({ realtimeInput: { audioStreamEnd: true } }));
      } else {
        ws.send(JSON.stringify({
          realtimeInput: { text: opts.prompt },
        }));
      }
    };

    ws.addEventListener('open', () => {
      metrics.connectMs = Math.round(performance.now() - tStart);
      ws.send(JSON.stringify(buildSetupMessage(opts)));
    });

    ws.addEventListener('message', async (event) => {
      try {
        let raw = event.data;
        if (raw instanceof Blob) raw = await raw.text();
        else if (raw instanceof ArrayBuffer) raw = Buffer.from(raw).toString('utf8');
        const msg = JSON.parse(String(raw));

        if (msg.setupComplete && !setupDone) {
          setupDone = true;
          metrics.setupMs = Math.round(performance.now() - tStart);
          void sendInputAfterSetup();
          return;
        }

        if (msg.usageMetadata) {
          metrics.usageMetadata = msg.usageMetadata;
        }

        if (msg.toolCall?.functionCalls?.length) {
          const responses = [];
          for (const fc of msg.toolCall.functionCalls) {
            metrics.toolCalls.push({ name: fc.name, args: fc.args || {}, id: fc.id || '' });
            let mockResult = { ok: true, note: 'mock result for A/B test' };
            if (fc.name === 'get_system_status') {
              mockResult = { cpuPercent: 24, memPercent: 61, batteryPercent: 86, pluggedIn: true };
            }
            responses.push({
              id: fc.id,
              name: fc.name,
              response: mockResult,
            });
          }
          if (ws.readyState === WebSocket.OPEN) {
            ws.send(JSON.stringify({ toolResponse: { functionResponses: responses } }));
            if (!requireIdleStatus) awaitingToolFollowup = true;
          }
        }

        const sc = msg.serverContent;
        if (!sc) return;

        let gotOutput = false;
        if (sc.modelTurn?.parts) {
          for (const part of sc.modelTurn.parts) {
            if (part.inlineData?.data) {
              gotOutput = true;
              if (metrics.ttfaMs === null && tInputSent !== null) {
                metrics.ttfaMs = Math.round(performance.now() - tInputSent);
              }
              const chunk = Buffer.from(part.inlineData.data, 'base64');
              pcmChunks.push(chunk);
              metrics.audioBytes += chunk.length;
            }
          }
        }

        if (sc.inputTranscription?.text) {
          metrics.inputTranscript += sc.inputTranscription.text;
        }
        if (sc.outputTranscription?.text) {
          gotOutput = true;
          if (metrics.ttftMs === null && tInputSent !== null) {
            metrics.ttftMs = Math.round(performance.now() - tInputSent);
          }
          metrics.outputTranscript += sc.outputTranscription.text;
        }

        if (gotOutput && toolFollowupTimer) {
          clearTimeout(toolFollowupTimer);
          toolFollowupTimer = null;
          awaitingToolFollowup = false;
        }

        const done = requireIdleStatus
          ? sc.interactionStatus === 'IDLE'
          : Boolean(sc.turnComplete || sc.interactionStatus === 'IDLE');

        if (done) {
          metrics.totalMs = tInputSent !== null ? Math.round(performance.now() - tInputSent) : 0;
          if (!requireIdleStatus && awaitingToolFollowup) {
            if (!toolFollowupTimer) {
              toolFollowupTimer = setTimeout(() => {
                toolFollowupTimer = null;
                finish();
              }, 1800);
            }
          } else {
            finish();
          }
        }
      } catch (err) {
        finish(err);
      }
    });

    ws.addEventListener('error', () => {
      if (!settled) {
        finish(new Error('WebSocket connection error (check network/proxy, API key restrictions, or model availability)'));
      }
    });

    ws.addEventListener('close', (event) => {
      metrics.closeCode = event.code;
      metrics.closeReason = redact(event.reason || '', apiKey);
      if (!settled) {
        if (event.code === 1000 && (pcmChunks.length > 0 || metrics.outputTranscript)) {
          metrics.totalMs = tInputSent !== null ? Math.round(performance.now() - tInputSent) : 0;
          finish();
        } else {
          finish(new Error(`WebSocket closed before completion (code=${event.code}, reason=${metrics.closeReason || 'none'})`));
        }
      }
    });
  });

  if (pcmChunks.length > 0) {
    const pcmAll = Buffer.concat(pcmChunks);
    metrics.audioDurationSec = Number((pcmAll.length / (OUTPUT_RATE * 2)).toFixed(2));
    const wavOut = encodeWavPCM16(pcmAll, OUTPUT_RATE);
    fs.writeFileSync(opts.out, wavOut);
  }
  return metrics;
}

async function runLocalDaemonTurn(opts, wavInfo) {
  const result = {
    sttMs: 0,
    inputText: opts.prompt,
    route: '',
    ttfaMs: null,
    totalMs: 0,
    outputTranscript: '',
    audioCount: 0,
  };

  const healthResp = await fetch(`${opts.daemon}/api/health`);
  if (!healthResp.ok) {
    throw new Error(`Local agy-petd unhealthy (${healthResp.status}) at ${opts.daemon}`);
  }
  const health = await healthResp.json();
  if (health.runtimeMode === 'minimal') {
    throw new Error('Local agy-petd is in minimal mode (voice disabled); switch to super mode to compare.');
  }

  if (wavInfo) {
    const tStt = performance.now();
    const sttResp = await fetch(`${opts.daemon}/api/voice/transcribe`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({
        audioBase64: wavInfo.rawWav.toString('base64'),
        language: 'auto',
      }),
    });
    result.sttMs = Math.round(performance.now() - tStt);
    if (!sttResp.ok) {
      throw new Error(`POST /api/voice/transcribe failed (${sttResp.status})`);
    }
    const sttData = await sttResp.json();
    result.inputText = (sttData.text || '').trim();
    if (!result.inputText) {
      throw new Error('Local STT returned empty transcript');
    }
  }

  const abortCtrl = new AbortController();
  const sseResp = await fetch(`${opts.daemon}/api/events`, {
    headers: { Accept: 'text/event-stream' },
    signal: abortCtrl.signal,
  });
  if (!sseResp.ok || !sseResp.body) {
    abortCtrl.abort();
    throw new Error(`SSE /api/events failed (${sseResp.status})`);
  }

  const tStart = performance.now();
  const ssePromise = (async () => {
    const reader = sseResp.body.getReader();
    const decoder = new TextDecoder();
    let buf = '';
    while (true) {
      const { value, done } = await reader.read();
      if (done) break;
      buf += decoder.decode(value, { stream: true });
      let idx;
      while ((idx = buf.indexOf('\n\n')) !== -1) {
        const block = buf.slice(0, idx);
        buf = buf.slice(idx + 2);
        let evName = 'message';
        const dataLines = [];
        for (const line of block.split(/\r?\n/)) {
          if (line.startsWith('event:')) evName = line.slice(6).trim();
          else if (line.startsWith('data:')) dataLines.push(line.slice(5).trimStart());
        }
        if (!dataLines.length) continue;
        const payload = JSON.parse(dataLines.join('\n'));
        if (evName === 'audio_play') {
          if (result.ttfaMs === null) {
            result.ttfaMs = result.sttMs + Math.round(performance.now() - tStart);
          }
          result.audioCount++;
          if (payload.text) result.outputTranscript += payload.text;
        } else if (evName === 'voice_turn_done') {
          result.totalMs = result.sttMs + Math.round(performance.now() - tStart);
          if (!result.route && payload.route) result.route = payload.route;
          abortCtrl.abort();
          return;
        }
      }
    }
  })();

  const inputResp = await fetch(`${opts.daemon}/api/voice/input`, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({
      text: result.inputText,
      mode: 'auto',
      target: 'app_sidebar',
    }),
  });
  if (!inputResp.ok) {
    abortCtrl.abort();
    throw new Error(`POST /api/voice/input failed (${inputResp.status})`);
  }
  const inputData = await inputResp.json();
  result.route = inputData.route || '';

  let timeoutId;
  const timeout = new Promise((_, rej) => {
    timeoutId = setTimeout(() => {
      abortCtrl.abort();
      rej(new Error(`Timed out after ${opts.timeoutMs}ms waiting for local agy-petd voice_turn_done`));
    }, opts.timeoutMs);
  });
  try {
    await Promise.race([ssePromise, timeout]);
  } catch (err) {
    if (err.name !== 'AbortError') throw err;
  } finally {
    clearTimeout(timeoutId);
  }
  return result;
}

function printUsage() {
  console.log(`Usage: node scripts/test_gemini_live.mjs [options]

Key source: GEMINI_API_KEY env var or ~/.config/agy-pet/gemini.env

Options:
  --check-key              Verify API key via GET /v1beta/voices & POST /v1beta/auth_tokens
  --list-voices            List prebuilt voices (supports --lang, --gender, --pitch, --search, --limit)
  --prompt, -p <text>      Send text input to Gemini Live session
  --audio <file.wav>       Stream PCM16 WAV (auto-resampled to 16kHz mono) to Gemini Live
  --model <name>           Model name (default: ${DEFAULT_MODEL})
  --voice <name>           Prebuilt voice name (e.g. Kore, Aoede, Puck)
  --thinking <level>       minimal (default, omitted) | low | medium | high
  --ephemeral              Authenticate WebSocket via POST /v1beta/auth_tokens (Constrained endpoint)
  --compare                Also send the same input to local agy-petd for side-by-side latency compare
  --daemon <url>           Local agy-petd URL (default: ${DEFAULT_DAEMON_URL})
  --out <file.wav>         Output WAV path (default: /tmp/gemini-live-out.wav)
  --play                   Auto-play output WAV with afplay on macOS
  --timeout-ms <ms>        Turn timeout in ms (default: 30000)`);
}

let loadedApiKey = '';

async function main() {
  const opts = parseArgs(process.argv.slice(2));
  if (opts.help || (!opts.checkKey && !opts.listVoices && !opts.prompt && !opts.audio)) {
    printUsage();
    process.exit(opts.help ? 0 : 1);
  }

  const { key, source } = loadApiKey();
  loadedApiKey = key;
  if (!key) {
    console.error('Error: GEMINI_API_KEY not found.');
    console.error('Set GEMINI_API_KEY env var or create ~/.config/agy-pet/gemini.env (chmod 600) with:');
    console.error('  GEMINI_API_KEY=your_ai_studio_auth_key');
    process.exit(1);
  }
  console.log(`Loaded API key from ${source} (redacted).`);

  if (opts.checkKey) {
    const vRes = await listVoices({ ...opts, limit: 5 }, key);
    console.log(`[PASS] GET /v1beta/voices?type=prebuilt -> ${vRes.voices.length} sample voices (${vRes.ms}ms)`);
    const tRes = await createEphemeralToken(opts, key);
    console.log(`[PASS] POST /v1beta/auth_tokens -> ephemeral token issued (${tRes.ms}ms, expireTime=${tRes.expireTime})`);
    if (!opts.listVoices && !opts.prompt && !opts.audio) return;
  }

  if (opts.listVoices) {
    const vRes = await listVoices(opts, key);
    console.log(`Prebuilt voices (${vRes.voices.length}, ${vRes.ms}ms):`);
    for (const v of vRes.voices) {
      const langs = Array.isArray(v.language_codes)
        ? v.language_codes.join(',')
        : Array.isArray(v.languageCodes)
          ? v.languageCodes.join(',')
          : (v.language_code || v.languageCode || '');
      const displayName = v.display_name || v.displayName || '';
      console.log(`  - ${v.id || v.name} | ${displayName} | lang=${langs} | gender=${v.gender || ''} | pitch=${v.pitch || ''} | ${v.persona || v.description || ''}`);
    }
    if (vRes.nextPageToken) console.log(`  ... (more available, page_token present)`);
    if (!opts.prompt && !opts.audio) return;
  }

  const wavInfo = opts.audio ? readWavAs16kMonoPCM16(opts.audio) : null;
  if (wavInfo) {
    console.log(`Loaded input audio: ${opts.audio} (${wavInfo.durationSec.toFixed(2)}s @ 16kHz mono PCM16)`);
  }

  console.log(`\n=== Gemini Live (${opts.model}, auth=${opts.useEphemeral ? 'ephemeral_token' : 'api_key'}, voice=${opts.voice || 'default'}, thinking=${opts.thinking || 'minimal'}) ===`);
  const g = await runGeminiLiveTurn(opts, key, wavInfo);
  console.log(`  connect / setup : ${g.connectMs}ms / ${g.setupMs}ms${g.tokenMs ? ` (token=${g.tokenMs}ms)` : ''}`);
  console.log(`  TTFA (1st audio): ${g.ttfaMs ?? 'n/a'}ms`);
  console.log(`  TTFT (1st text) : ${g.ttftMs ?? 'n/a'}ms`);
  console.log(`  total turn      : ${g.totalMs}ms (output audio=${g.audioDurationSec}s, ${g.audioBytes}B)`);
  if (g.inputTranscript) console.log(`  inputTranscript : ${g.inputTranscript.trim()}`);
  console.log(`  outputTranscript: ${(g.outputTranscript || '').trim() || '(empty)'}`);
  if (g.toolCalls.length) console.log(`  toolCalls       : ${JSON.stringify(g.toolCalls)}`);
  if (g.usageMetadata) console.log(`  usageMetadata   : ${JSON.stringify(g.usageMetadata)}`);
  if (g.audioBytes > 0) console.log(`  saved audio     : ${opts.out}`);

  if (opts.compare) {
    console.log(`\n=== Local agy-petd (${opts.daemon}) ===`);
    try {
      const l = await runLocalDaemonTurn(opts, wavInfo);
      if (wavInfo) console.log(`  local STT       : ${l.sttMs}ms -> "${l.inputText}"`);
      console.log(`  route           : ${l.route || '(none)'}`);
      console.log(`  TTFA (1st audio): ${l.ttfaMs ?? 'n/a'}ms`);
      console.log(`  total turn      : ${l.totalMs}ms (clips=${l.audioCount})`);
      console.log(`  outputTranscript: ${(l.outputTranscript || '').trim() || '(empty)'}`);

      console.log('\n=== A/B Summary ===');
      console.log(`  Engine       | TTFA (ms) | Total (ms) | Notes`);
      console.log(`  -------------+-----------+------------+--------------------------`);
      console.log(`  Gemini Live  | ${String(g.ttfaMs ?? 'n/a').padStart(9)} | ${String(g.totalMs).padStart(10)} | tools=${g.toolCalls.length}, audio=${g.audioDurationSec}s`);
      console.log(`  Local daemon | ${String(l.ttfaMs ?? 'n/a').padStart(9)} | ${String(l.totalMs).padStart(10)} | route=${l.route}, stt=${l.sttMs}ms`);
    } catch (err) {
      console.error(`  [WARN] Local comparison skipped: ${err.message}`);
    }
  }

  if (opts.play && g.audioBytes > 0 && process.platform === 'darwin') {
    await playWavMac(opts.out);
  }
}

main().catch((err) => {
  console.error(`Error: ${redact(err.message, loadedApiKey || process.env.GEMINI_API_KEY || '')}`);
  process.exit(1);
});
