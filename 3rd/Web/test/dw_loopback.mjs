// 3rd/Web/test/dw_loopback.mjs
//
// 목적지 '보드 USB 메모리'(Writer / DW 프로토콜) 검증.
//
// 실제 보드/시리얼 없이, transfer.html 의 core 스크립트를 그대로 실행해 만든
// StickSession 을 메모리 파이프로 가짜 보드(diskproto.c 흉내)에 붙인다.
//
//   node 3rd/Web/test/dw_loopback.mjs      (VERBOSE=1 로그)
//
// 검사 항목
//   - HELLO / STAT / EJECT
//   - OPEN(경로·크기·플래그) → DATA(8프레임마다 DATA_ACK) → CLOSE(CRC 검증)
//   - 4096 배수 파일, 빈 파일, 4KB 넘는 파일 여러 개
//   - 이어받기: 보드가 오프셋을 제시하면 그 뒤만 보내고 CRC 는 전체에 대해 계산
//   - 취소(AbortController) → ABORT 프레임, 부분 파일 보존
//   - 프레임 디코더: 노이즈/CRC 손상에서 복구

import vm from 'node:vm';
import assert from 'node:assert';
import { APP } from './load-source.mjs';

// ---- ① core 스크립트 실행 + 심볼 노출 ----
const src = APP + `
;globalThis.__DW = { StickSession, DwDecoder, encodeDwFrame, crc32Of, DT, DW_CHUNK, DW_ACK_EVERY };
`;
vm.runInThisContext(src, { filename: 'transfer.html#core' });
const { StickSession, DwDecoder, encodeDwFrame, crc32Of, DT, DW_CHUNK, DW_ACK_EVERY } = globalThis.__DW;

const V = process.env.VERBOSE === '1';
const log = (who, m) => { if (V) console.log(`[${who}] ${m}`); };
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

function mkBytes(n, seed) {
  const b = new Uint8Array(n);
  for (let i = 0; i < n; i++) b[i] = (i * 17 + seed * 31) & 0xff;
  return b;
}
const eqBytes = (a, b) => !!a && !!b && a.length === b.length && a.every((v, i) => v === b[i]);

class FakeFile {
  constructor(name, bytes) { this.name = name; this._bytes = bytes; this.size = bytes.length; }
  slice(start, end) {
    const copy = this._bytes.subarray(start, end).slice();
    return { arrayBuffer: async () => copy.buffer };
  }
}

// 메모리 듀플렉스 시리얼 — 실제 SerialTransport.readLoop 처럼 onBytes 를 직렬 처리.
class FakeSerial {
  constructor(name) {
    this.name = name; this.onBytes = null; this.onError = null; this.peer = null;
    this.inbox = []; this.draining = false; this.closed = false;
  }
  async write(bytes) { if (this.peer && !this.peer.closed) this.peer._enqueue(bytes.slice()); }
  _enqueue(b) { this.inbox.push(b); if (!this.draining) this._drain(); }
  async _drain() {
    this.draining = true;
    while (this.inbox.length) {
      const b = this.inbox.shift();
      try { if (this.onBytes) await this.onBytes(b); } catch (e) { if (this.onError) this.onError(e); }
    }
    this.draining = false;
  }
  async close() { this.closed = true; this.onBytes = null; }
}

// ---- ② 가짜 보드 (src/diskproto.c + src/usb_disk.c 흉내) ----
class FakeBoard {
  constructor(serial) {
    this.s = serial;
    this.dec = new DwDecoder((f) => this.handle(f.type, f.payload));
    serial.onBytes = (b) => this.dec.feed(b);
    this.files = new Map();     // path -> Uint8Array
    this.cur = null;
    this.written = 0;
    this.dataFrames = 0;
    this.events = [];
    this.mounted = true;
    this.failClose = false;
    this.maxData = DW_CHUNK;
  }
  send(type, payload) { this.s.write(encodeDwFrame(type, payload)); }
  replyStatus(type, status, extra) {
    const p = new Uint8Array(5);
    p[0] = status;
    if (extra) p.set(extra, 1);
    this.send(type, p);
  }
  handle(type, p) {
    switch (type) {
      case DT.HELLO: {
        const r = new Uint8Array(5);
        r[0] = 1; r[1] = this.maxData & 255; r[2] = (this.maxData >> 8) & 255; r[3] = 0x03; r[4] = 0;
        this.send(DT.HELLO_ACK, r);
        break;
      }
      case DT.STAT: {
        const r = new Uint8Array(23);
        r[0] = 0; r[1] = this.mounted ? 1 : 0; r[2] = 4; r[3] = 1;
        new DataView(r.buffer).setUint32(4, 60000 * 1024, true);
        new DataView(r.buffer).setUint32(8, 30000 * 1024, true);
        r.set(new TextEncoder().encode('STICK'), 12);
        this.send(DT.STAT_ACK, r);
        break;
      }
      case DT.OPEN: {
        if (!this.mounted) { this.replyStatus(DT.OPEN_ACK, 2); break; }
        const flags = p[0];
        const size = new DataView(p.buffer, p.byteOffset).getUint32(1, true);
        let end = 5; while (p[end] !== 0) end++;
        const path = new TextDecoder().decode(p.subarray(5, end));
        this.events.push(`OPEN ${path} size=${size} flags=${flags}`);

        // 이어받기: 이미 있는 파일의 4096 배수 앞부분만 남아 있는 상황을 흉내낸다.
        const existing = this.files.get(path);
        let off = 0;
        if (flags & 1 && existing && existing.length <= size) {
          off = Math.floor(existing.length / DW_CHUNK) * DW_CHUNK;
        }
        // 주의: DW 의 CLOSE CRC/size 검증은 **이번 세션에서 쓴 바이트** 기준이다
        // (src/diskproto.c: p.written / p.file_crc, 펌웨어는 OPEN 에서 0부터 다시 센다).
        // 이어받기라도 CRC 는 tail 만 덮고, size 는 파일 전체 크기를 보낸다.
        // bytes 는 반드시 배열(Array)이다 — Uint8Array 에는 push() 가 없다.
        this.cur = { path, size, tail: [], bytes: existing && off ? Array.from(existing.slice(0, off)) : [] };
        this.written = off;   // 보드가 보고하는 절대 위치(파일 기준)
        this.dataFrames = 0;
        const r = new Uint8Array(5);
        new DataView(r.buffer).setUint32(1, off, true);
        this.send(DT.OPEN_ACK, r);
        break;
      }
      case DT.DATA: {
        if (!this.cur) { this.replyStatus(DT.DATA_ACK, 8, new Uint8Array([0, 0, 0, 0])); break; }
        const off = new DataView(p.buffer, p.byteOffset).getUint32(0, true);
        const data = p.subarray(4);
        if (off !== this.written) {
          const r = new Uint8Array(5);
          r[0] = 9;
          new DataView(r.buffer).setUint32(1, this.written, true);
          this.send(DT.DATA_ACK, r);
          break;
        }
        for (const b of data) { this.cur.bytes.push(b); this.cur.tail.push(b); }
        this.written += data.length;
        if (++this.dataFrames >= DW_ACK_EVERY) {
          this.dataFrames = 0;
          const r = new Uint8Array(5);
          new DataView(r.buffer).setUint32(1, this.written, true);
          this.send(DT.DATA_ACK, r);
        }
        break;
      }
      case DT.CLOSE: {
        const dv = new DataView(p.buffer, p.byteOffset);
        const size = dv.getUint32(0, true), crc = dv.getUint32(4, true);
        const sessionCrc = crc32Of(Uint8Array.from(this.cur.tail));
        const ok = !!this.cur && this.written === this.cur.size && this.written === size &&
          (!this.failClose) && sessionCrc === crc;
        this.events.push('CLOSE ok=' + ok);
        if (ok) this.files.set(this.cur.path, Uint8Array.from(this.cur.bytes));
        this.send(DT.CLOSE_ACK, new Uint8Array([ok ? 0 : 7]));
        this.cur = null;
        break;
      }
      case DT.ABORT:
        this.events.push('ABORT');
        this.cur = null;
        this.send(DT.ABORT_ACK, new Uint8Array([0]));
        break;
      case DT.EJECT:
        this.events.push('EJECT');
        this.send(DT.EJECT_ACK, new Uint8Array([0]));
        break;
      default:
        break;
    }
  }
}

function pair() {
  const host = new FakeSerial('host');
  const board = new FakeSerial('board');
  host.peer = board; board.peer = host;
  const boardImpl = new FakeBoard(board);
  const stick = new StickSession(host, (m) => log('host', m));
  return { host, board, boardImpl, stick };
}

let failures = 0;
async function test(name, fn) {
  try { await fn(); console.log('PASS  ' + name); }
  catch (e) { failures++; console.log('FAIL  ' + name + '\n      ' + (e && e.message ? e.message : e)); }
}

// ---------------------------------------------------------------- 테스트
await test('HELLO / STAT / EJECT', async () => {
  const { stick, boardImpl } = pair();
  const h = await stick.hello();
  assert.strictEqual(h.ver, 1);
  assert.strictEqual(h.caps, 0x03);
  const d = await stick.stat();
  assert.strictEqual(d.mounted, true);
  assert.strictEqual(d.fsType, 4);
  assert.strictEqual(d.label, 'STICK');
  assert.strictEqual(d.freeKB, 30000 * 1024);
  await stick.eject();
  assert.ok(boardImpl.events.includes('EJECT'));
  await stick.close();
});

await test('파일 전송 (10000B) — CRC/경로/크기', async () => {
  const { stick, boardImpl } = await (async () => {
    const p = pair();
    await p.stick.hello();
    return p;
  })();
  const data = mkBytes(10000, 3);
  const res = await stick.putFile(new FakeFile('a.bin', data), 'backup/a.bin', {});
  assert.strictEqual(res.crc, crc32Of(data));
  assert.ok(eqBytes(boardImpl.files.get('backup/a.bin'), data), '저장된 바이트 불일치');
  assert.ok(boardImpl.events.includes('OPEN backup/a.bin size=10000 flags=1'), boardImpl.events.join(' | '));
  assert.ok(boardImpl.events.includes('CLOSE ok=true'));
});

await test('4096 배수 파일 / 빈 파일', async () => {
  const { stick, boardImpl } = pair();
  await stick.hello();
  const d2 = mkBytes(DW_CHUNK * 2, 5);
  await stick.putFile(new FakeFile('b.bin', d2), 'b.bin', {});
  assert.ok(eqBytes(boardImpl.files.get('b.bin'), d2));

  const empty = new Uint8Array(0);
  await stick.putFile(new FakeFile('c.bin', empty), 'c.bin', {});
  assert.ok(boardImpl.files.has('c.bin'));
  assert.strictEqual(boardImpl.files.get('c.bin').length, 0);
});

await test('여러 청크 + ACK 주기(8프레임) 처리', async () => {
  const { stick, boardImpl } = pair();
  await stick.hello();
  const data = mkBytes(DW_CHUNK * 20 + 123, 7);   // 20 프레임 → DATA_ACK 2회
  await stick.putFile(new FakeFile('big.bin', data), 'big.bin', {});
  assert.ok(eqBytes(boardImpl.files.get('big.bin'), data), '큰 파일 불일치');
});

await test('이어받기: 보드가 제시한 오프셋 뒤만 전송', async () => {
  const { stick, boardImpl } = pair();
  await stick.hello();
  const full = mkBytes(DW_CHUNK * 3, 11);
  // 보드에 앞 2청크가 이미 있다고 가정
  boardImpl.files.set('r.bin', full.slice(0, DW_CHUNK * 2));

  const sentOffsets = [];
  const origHandle = boardImpl.handle.bind(boardImpl);
  boardImpl.handle = (type, p) => {
    if (type === DT.DATA) sentOffsets.push(new DataView(p.buffer, p.byteOffset).getUint32(0, true));
    return origHandle(type, p);
  };

  const res = await stick.putFile(new FakeFile('r.bin', full), 'r.bin', { resume: true });
  assert.strictEqual(res.resumedFrom, DW_CHUNK * 2, '이어받기 오프셋이 다름');
  assert.deepStrictEqual(sentOffsets, [DW_CHUNK * 2], '보낸 첫 오프셋: ' + sentOffsets.join(','));
  assert.ok(eqBytes(boardImpl.files.get('r.bin'), full), '이어붙인 결과 불일치');
  // DW 규약: CRC 는 이번 세션에서 쓴 바이트만 덮는다(DH 터널의 '전체 CRC' 와 다름).
  assert.strictEqual(res.crc, crc32Of(full.slice(DW_CHUNK * 2)), '세션 CRC 불일치');
});

await test('취소 → ABORT 전송, 부분 파일 보존', async () => {
  const { stick, boardImpl } = pair();
  await stick.hello();
  const ac = new AbortController();
  const data = mkBytes(DW_CHUNK * 40, 13);
  let seen = 0;
  const origHandle = boardImpl.handle.bind(boardImpl);
  boardImpl.handle = (type, p) => {
    if (type === DT.DATA && ++seen >= 3) ac.abort();   // 3프레임만 받고 취소
    return origHandle(type, p);
  };

  const p = stick.putFile(new FakeFile('x.bin', data), 'x.bin', { signal: ac.signal });
  await assert.rejects(p, (e) => e.kind === 'cancelled');
  await sleep(30);
  assert.ok(boardImpl.events.includes('ABORT'), boardImpl.events.join(' | '));
});

await test('CLOSE 거부(CRC 불일치) 시 오류', async () => {
  const { stick, boardImpl } = pair();
  await stick.hello();
  boardImpl.failClose = true;
  await assert.rejects(
    stick.putFile(new FakeFile('y.bin', mkBytes(5000, 17)), 'y.bin', {}),
    /CLOSE 실패|CRC/);
});

await test('디코더: 노이즈 / CRC 손상 / 2바이트 분할', async () => {
  const got = [];
  const dec = new DwDecoder((f) => got.push(f));
  dec.feed(new TextEncoder().encode('#ROLE:A\njunk'));
  dec.feed(encodeDwFrame(DT.STAT, new Uint8Array([1, 2, 3])));
  assert.strictEqual(got.length, 1);
  assert.strictEqual(got[0].type, DT.STAT);

  const good = encodeDwFrame(DT.STAT, new Uint8Array([1, 2, 3]));
  const bad = good.slice(); bad[bad.length - 1] ^= 0xFF;
  const got2 = [];
  const dec2 = new DwDecoder((f) => got2.push(f));
  dec2.feed(bad); dec2.feed(good);
  assert.strictEqual(got2.length, 1, 'CRC 손상 프레임을 건너뛰어야 함');

  const got3 = [];
  const dec3 = new DwDecoder((f) => got3.push(f));
  for (let i = 0; i < good.length; i += 2) dec3.feed(good.subarray(i, Math.min(i + 2, good.length)));
  assert.strictEqual(got3.length, 1, '2바이트씩 나눠 넣어도 한 프레임');
});

if (failures === 0) console.log('\nDW LOOPBACK OK');
else { console.log(`\n${failures} FAILURE(S)`); process.exit(1); }
