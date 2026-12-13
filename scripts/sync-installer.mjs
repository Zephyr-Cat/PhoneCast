import { readFileSync, writeFileSync } from 'node:fs';

const installer = new URL('./install.sh', import.meta.url);
const original = readFileSync(installer, 'utf8');
let output = original.replaceAll('\r\n', '\n');
for (const [marker, file] of [
  ['PACKAGE_JSON', 'package.json'],
  ['PACKAGE_LOCK', 'package-lock.json'],
  ['SERVER_JS', 'server.js'],
  ['INDEX_HTML', 'public/index.html'],
]) {
  const delimiter = 'PHONECAST_' + marker + '_EOF';
  const header = output.indexOf("cat <<'" + delimiter + "'");
  const start = output.indexOf('\n', header) + 1;
  const end = output.indexOf('\n' + delimiter + '\n', start);
  const content = readFileSync(new URL('../server/' + file, import.meta.url), 'utf8')
    .replaceAll('\r\n', '\n').trimEnd();
  if (header < 0 || end < 0 || content.split('\n').includes(delimiter)) {
    throw new Error('Invalid installer marker for ' + file);
  }
  output = output.slice(0, start) + content + output.slice(end);
}

if (output !== original) {
  if (process.argv.includes('--check')) throw new Error('Run node scripts/sync-installer.mjs');
  writeFileSync(installer, output);
}
