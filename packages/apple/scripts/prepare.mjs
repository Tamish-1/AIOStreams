// prepare.mjs [--skip-web] [--skip-natives] : puts the web app, the renderer and the native library in build/, for the
// Xcode project XcodeGen makes.
import { spawnSync } from 'node:child_process';
import { cpSync, existsSync, mkdirSync, rmSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { fetchRenderer } from '../../../scripts/fetch-renderer.mjs';

const root = fileURLToPath(new URL('..', import.meta.url));
const build = join(root, 'build');
const repository = join(root, '../..');
const hybridPatch = join(root, 'patches/web/hybrid-tvos-search-top-shelf.patch');

function run(command, args, env = {}, cwd = process.cwd()) {
  const { status, error } = spawnSync(command, args, {
    cwd,
    stdio: 'inherit',
    env: { ...process.env, ...env },
  });
  if (error) throw error;
  if (status !== 0) throw new Error(`${command} ${args.join(' ')} exited with ${status ?? 'a signal'}`);
}

function buildWeb() {
  if (!existsSync(hybridPatch)) throw new Error(`Missing hybrid web patch: ${hybridPatch}`);
  run('git', ['apply', '--check', hybridPatch], {}, repository);
  run('git', ['apply', hybridPatch], {}, repository);
  try {
    run('pnpm', ['-F', '@aiostreams/web', 'build:standalone'], {
      LEAVE_OUT: 'webgpu-player,wasm',
    }, repository);
  } finally {
    // Keep the source checkout clean: build/dist products are the only persistent web changes.
    run('git', ['apply', '-R', hybridPatch], {}, repository);
  }
}

if (!process.argv.includes('--skip-web')) buildWeb();
if (!process.argv.includes('--skip-natives'))
  run('bash', [join(root, 'scripts/build-natives.sh')]);

function replace(from, name) {
  const to = join(build, name);
  rmSync(to, { recursive: true, force: true });
  cpSync(from, to, { recursive: true });
}

mkdirSync(build, { recursive: true });
replace(join(root, '../web/dist-standalone'), 'web');
const renderer = process.env.RENDERER_LIBS || (await fetchRenderer(root));
replace(join(renderer, 'Renderer.xcframework'), 'Renderer.xcframework');
const licences = join(renderer, 'licenses.json');
if (existsSync(licences)) replace(licences, 'renderer-licenses.json');
else
  writeFileSync(
    join(build, 'renderer-licenses.json'),
    JSON.stringify({ texts: [], libraries: [] })
  );
