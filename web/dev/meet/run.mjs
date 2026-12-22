import { launch } from './session.mjs';

const args = process.argv.slice(2);
if (args.length && (args.length !== 1 || args[0] !== '--live')) {
  console.error('Use npm run meet or npm run meet -- --live');
  process.exitCode = 1;
} else {
  try {
    await launch({ demo:!args.length });
  } catch {
    console.error('Could not open the local notebook. Check Chrome and the web dependencies.');
    process.exitCode = 1;
  }
}
