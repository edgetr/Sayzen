#!/usr/bin/env node
// Delivers the current tree to the installed Sayzen through its own updater, without publishing anything:
// builds a signed test build numbered above the installed one (1.0.0 → 1.0.0.1 → 1.0.0.2…), signs the zip with the
// Sparkle key, writes a one-item appcast, serves it from 127.0.0.1, and points the installed app's updater at it.
// Then use Check for Updates… in Sayzen (menu bar or Settings › About) and install it the way users will.
//
//   node scripts/test-update.mjs           build, sign, serve, point the app at the test feed
//   node scripts/test-update.mjs --clean   stop serving, delete the test build, point the app back at the real feed
//
// Run --clean once the change has merged. The test feed lives in release/test-update/ (ignored by git).
import { execFileSync, spawn, spawnSync } from 'node:child_process'
import { existsSync, mkdirSync, readFileSync, rmSync, statSync, writeFileSync } from 'node:fs'
import { join } from 'node:path'

const DIR = 'release/test-update'
// Sayzen uses no other feed address from the defaults than this one (AppUpdater.testFeed): keep them the same.
const PORT = 8765
const FEED = `http://127.0.0.1:${PORT}/appcast.xml`
const SPARKLE_BIN = '.build/artifacts/sparkle/Sparkle/bin'
const INSTALLED = '/Applications/Sayzen.app'
const run = (command, args, options = {}) => execFileSync(command, args, { encoding: 'utf8', stdio: ['ignore', 'pipe', 'inherit'], ...options }).trim()
const plist = (file, key) => run('/usr/libexec/PlistBuddy', ['-c', `Print :${key}`, file])
const fail = (message) => { console.error(`test-update: ${message}`); process.exit(1) }

if (process.env.SAYZEN_WITH_DEV_BRIDGE || process.env.SAYZEN_WITH_DIAGNOSTICS) fail('Refusing to package a build with development bridges or diagnostics enabled')

const stopServer = () => {
  const pidFile = join(DIR, '.server.pid')
  if (!existsSync(pidFile)) return
  try { process.kill(Number(readFileSync(pidFile, 'utf8')), 'SIGTERM') } catch {}
  rmSync(pidFile, { force: true })
}

if (process.argv.includes('--clean')) {
  stopServer()
  rmSync(DIR, { recursive: true, force: true })
  spawnSync('defaults', ['delete', 'com.sayzen.mac', 'SUFeedURL'], { stdio: 'ignore' })
  console.log('Test feed removed; Sayzen checks the real feed again.')
  process.exit(0)
}

if (!existsSync(INSTALLED)) fail(`${INSTALLED} is not installed; install it once with scripts/install-app.sh.`)
const short = plist('Resources/Info.plist', 'CFBundleShortVersionString')
const installed = plist(`${INSTALLED}/Contents/Info.plist`, 'CFBundleVersion')
// Sparkle compares build numbers part by part, so the test build only has to sort above the installed one.
const parts = installed.split('.').map(Number)
const next = installed.startsWith(`${short}.`) && parts.length === 4 ? [...parts.slice(0, 3), parts[3] + 1].join('.') : `${short}.1`
console.log(`Installed ${installed}; building test update ${next}.`)

execFileSync('./scripts/build-app.sh', ['release'], { stdio: 'inherit', env: { ...process.env, SAYZEN_BUILD_VERSION: next } })
execFileSync('python3', ['scripts/verify-package.py'], { stdio: 'inherit' })
if (plist('dist/Sayzen.app/Contents/Info.plist', 'CFBundleVersion') !== next) fail('the build does not carry the test build number.')
if (spawnSync('codesign', ['--verify', '--deep', '--strict', 'dist/Sayzen.app']).status !== 0) fail('the build is not validly signed.')

stopServer()
rmSync(DIR, { recursive: true, force: true })
mkdirSync(DIR, { recursive: true })
const zipName = `Sayzen-${next}.zip`
const zip = join(DIR, zipName)
run('ditto', ['-c', '-k', '--sequesterRsrc', '--keepParent', 'dist/Sayzen.app', zip])
const signed = run(join(SPARKLE_BIN, 'sign_update'), ['--account', 'sayzen', zip])
const signature = signed.match(/sparkle:edSignature="([^"]+)"/)?.[1]
const length = signed.match(/length="(\d+)"/)?.[1]
if (!signature || Number(length) !== statSync(zip).size) fail('sign_update did not sign the zip.')

const commit = run('git', ['rev-parse', '--short', 'HEAD'])
const branch = run('git', ['rev-parse', '--abbrev-ref', 'HEAD'])
const dirty = run('git', ['status', '--porcelain']).length > 0
// The hover card on the sidebar's Update button shows what this build adds: the branch's commits since main.
const escapeHtml = (text) => text.replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;')
const changes = run('git', ['log', '--no-merges', '--format=%s', '-12', 'main..HEAD']).split('\n').filter(Boolean)
const notes = changes.length ? `<h3>In this build</h3><ul>${changes.map((line) => `<li>${escapeHtml(line)}</li>`).join('')}</ul>` : ''
writeFileSync(join(DIR, 'appcast.xml'), [
  '<?xml version="1.0" encoding="utf-8"?>',
  '<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">',
  '  <channel>',
  '    <title>Sayzen test updates</title>',
  '    <item>',
  `      <title>Sayzen ${short} (test ${next})</title>`,
  `      <pubDate>${new Date().toUTCString()}</pubDate>`,
  `      <sparkle:version>${next}</sparkle:version>`,
  `      <sparkle:shortVersionString>${short}</sparkle:shortVersionString>`,
  `      <sparkle:minimumSystemVersion>${plist('Resources/Info.plist', 'LSMinimumSystemVersion')}</sparkle:minimumSystemVersion>`,
  `      <description><![CDATA[<p>Test build ${next} from ${branch} at ${commit}${dirty ? ' with uncommitted changes' : ''}. Not published.</p>${notes}]]></description>`,
  `      <enclosure url="http://127.0.0.1:${PORT}/${zipName}" length="${length}" type="application/octet-stream" sparkle:edSignature="${signature}"/>`,
  '    </item>',
  '  </channel>',
  '</rss>',
  ''
].join('\n'))

// Serve the feed in the background, on this Mac only.
const server = spawn('python3', ['-m', 'http.server', String(PORT), '--bind', '127.0.0.1', '--directory', DIR], { detached: true, stdio: 'ignore' })
server.unref()
writeFileSync(join(DIR, '.server.pid'), String(server.pid))
run('defaults', ['write', 'com.sayzen.mac', 'SUFeedURL', FEED])
let ready = false
for (let attempt = 0; attempt < 20; attempt++) {
  const check = spawnSync('curl', ['--max-time', '1', '-sf', FEED], { encoding: 'utf8' })
  if (check.status === 0 && check.stdout.includes(next)) { ready = true; break }
  await new Promise((resolve) => setTimeout(resolve, 250))
}
if (!ready) fail(`the feed at ${FEED} is not answering.`)
console.log(`Serving test update ${next} at ${FEED}. In Sayzen choose Check for Updates… to install it.`)
console.log('After the change merges: node scripts/test-update.mjs --clean')
