import { launch } from './session.mjs';
import { configuredProvider } from './assistant.mjs';

const args = process.argv.slice(2);
if (args.some(arg => !['--live','--ai'].includes(arg))) {
  console.error('Use npm run meet [-- --live] [--ai]');
  process.exitCode = 1;
} else {
  const demo = !args.includes('--live');
  let provider;
  if (!demo || args.includes('--ai')) {
    try { provider = await configuredProvider(); }
    catch {
      console.error('AI unavailable. Build with SAYZEN_MEET_LAB=1 scripts/build-app.sh debug and check your Sayzen Assistant settings. Opening local notes only.');
    }
  }
  try {
    await launch({demo, provider});
  } catch {
    console.error('Could not open the local notebook. Check Chrome and the web dependencies.');
    process.exitCode = 1;
  }
}
