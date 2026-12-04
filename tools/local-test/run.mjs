// 不装 App 也能验证 STEP 解析：在 Node 里跑同一份 step-convert.js
//
//   cd tools/local-test
//   npm install opencascade.js@1.1.1
//   node run.mjs /path/to/model.stp [safe|normal]
//
// 输出的 ok / triangles / parts / skipped / 耗时 就是手机上会看到的结果。
// 内存超限、精度档位是否合适，本地先跑一遍能省很多次装包。

import fs from 'fs';
import path from 'path';
import { execSync } from 'child_process';

const file = process.argv[2];
const mode = process.argv[3] || 'normal';
if (!file) {
  console.error('用法：node run.mjs <model.stp> [safe|normal]');
  process.exit(1);
}

const here = path.dirname(new URL(import.meta.url).pathname);
const root = path.resolve(here, '../..');
const pkg = path.resolve(here, 'node_modules/opencascade.js/dist');
if (!fs.existsSync(path.join(pkg, 'opencascade.wasm.wasm'))) {
  console.error('缺内核，先执行：npm install opencascade.js@1.1.1');
  process.exit(1);
}

const wasm = fs.readFileSync(path.join(pkg, 'opencascade.wasm.wasm'));
const glue = fs.readFileSync(path.join(pkg, 'opencascade.wasm.js'), 'utf8')
  .replace(/^export default opencascade;$/m, 'globalThis.OCCT = opencascade;');

globalThis.window = globalThis;
globalThis.fetch = async () => ({
  ok: true,
  arrayBuffer: async () => wasm.buffer.slice(wasm.byteOffset, wasm.byteOffset + wasm.byteLength)
});
globalThis.addEventListener = function () {};

new Function('require', 'module', 'exports', 'stdout', '__dirname', '__filename', glue)(
  () => ({}), {}, {}, () => {}, pkg, path.join(pkg, 'opencascade.wasm.js')
);
new Function(fs.readFileSync(path.join(root, 'Web/step-convert.js'), 'utf8'))();

const data = fs.readFileSync(file);
console.log(`文件 ${(data.length / 1048576).toFixed(1)}MB，模式 ${mode}`);

const b64 = data.toString('base64');
const chunk = 262144;
let pieces = 0;
for (let o = 0; o < b64.length; o += chunk) {
  window.mayoPush(b64.slice(o, o + chunk));
  pieces++;
}
console.log(`分片 ${pieces} 次过桥`);

const t0 = Date.now();
const meta = JSON.parse(await window.mayoBeginBuffer(0, mode));
const seconds = ((Date.now() - t0) / 1000).toFixed(1);

const parts = meta.parts || [];
console.log(JSON.stringify({
  ok: meta.ok,
  error: meta.error,
  faces: meta.faces,
  triangles: meta.triangles,
  parts: parts.length,
  edgeSegments: meta.edgeCount,
  skipped: meta.skipped,
  tolerance: meta.tolerance,
  angularDeg: meta.angular ? +(meta.angular * 180 / Math.PI).toFixed(1) : null,
  note: meta.note,
  seconds
}, null, 2));
