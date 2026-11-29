import { build } from 'esbuild';
import { cp, mkdir, rm, writeFile, readdir, readFile } from 'node:fs/promises';
import { fileURLToPath } from 'node:url';
import path from 'node:path';
const directory = path.dirname(fileURLToPath(import.meta.url));
const outdir = process.env.DIFF_VIEWER_OUTPUT ?? path.join(directory, 'dist');
await rm(outdir, { recursive: true, force: true });
await mkdir(outdir, { recursive: true });
await build({
  absWorkingDir: directory, entryPoints: { viewer: 'src/viewer.ts' }, outdir,
  bundle: true, splitting: true, format: 'esm', platform: 'browser', target: 'safari17',
  minify: true, legalComments: 'external', chunkNames: 'chunks/[name]-[hash]',
  loader: { '.wasm': 'file' }, define: { 'process.env.NODE_ENV': '"production"' },
});
await cp(path.join(directory, 'src/index.html'), path.join(outdir, 'index.html'));
await cp(path.join(directory, 'node_modules/@pierre/diffs/LICENSE.md'), path.join(outdir, 'LICENSE-pierre-diffs.txt'));

const notices = [];
async function collect(directory) {
  for (const entry of await readdir(directory, { withFileTypes: true })) {
    if (!entry.isDirectory() || entry.name.startsWith('.')) continue;
    const packageDirectory = path.join(directory, entry.name);
    if (entry.name.startsWith('@')) { await collect(packageDirectory); continue; }
    const names = await readdir(packageDirectory);
    const licenses = names.filter(name => /^(license|licence|copying)(\.|$)/i.test(name));
    if (!licenses.length) continue;
    const info = JSON.parse(await readFile(path.join(packageDirectory, 'package.json'), 'utf8'));
    for (const license of licenses) {
      notices.push(`${info.name} ${info.version}\n${await readFile(path.join(packageDirectory, license), 'utf8')}`);
    }
  }
}
await collect(path.join(directory, 'node_modules'));
await writeFile(path.join(outdir, 'THIRD-PARTY-NOTICES.txt'), notices.join('\n\n---\n\n'));
