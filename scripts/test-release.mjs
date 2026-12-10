// Isolated release runs: fake build outputs and ephemeral Ed25519 TEST keys only. Every child process is
// intercepted, so nothing is built, signed with a real key, fetched or published: the dry runs check the feed,
// and the runs without --dry-run check what release.mjs asks git and gh to do, against releases made up here.
import assert from 'node:assert/strict'
import { generateKeyPairSync, sign, verify } from 'node:crypto'
import { mkdtempSync, mkdirSync, writeFileSync, readFileSync, rmSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join, resolve } from 'node:path'
import { spawnSync } from 'node:child_process'
const script = resolve(import.meta.dirname, 'release.mjs')
const normalize = xml => xml.replace(/sparkle:edSignature="[^"]+"/g, 'sparkle:edSignature="TEST_SIGNATURE"')
const fixture = process.argv.includes('--fixture')
const output = fixture ? resolve(process.argv[process.argv.indexOf('--fixture') + 1]) : null
const root = mkdtempSync(join(tmpdir(), 'sayzen-release-test-'))
try {
  const { privateKey, publicKey } = generateKeyPairSync('ed25519')
  const key = publicKey.export({ type: 'spki', format: 'der' }).subarray(-32).toString('base64')
  const bytes = Buffer.from('Sayzen fake Windows installer: TEST ONLY\n')
  for (const dir of ['Resources', 'docs/releases', 'dist/windows']) mkdirSync(join(root, dir), { recursive: true })
  writeFileSync(join(root, 'Resources/Sayzen.entitlements'), '<key>com.apple.security.device.audio-input</key><true/>')
  writeFileSync(join(root, 'docs/releases/9.8.7.md'), 'Test release')
  // The preload intercepts ALL child processes. Unknown commands fail closed.
  const preload = `
const cp = require('node:child_process');
const fs = require('node:fs');
const crypto = require('node:crypto');
const privateKey = crypto.createPrivateKey({ key: Buffer.from(process.env.SAYZEN_TEST_KEY, 'base64'), type: 'pkcs8', format: 'der' });
const key = ${JSON.stringify(key)};
Date.prototype.toUTCString = () => 'Sat, 31 Oct 2026 00:00:00 GMT';
// What the made-up repository and releases look like, and what release.mjs asked for.
const scenario = JSON.parse(process.env.SAYZEN_TEST_SCENARIO || '{}');
const asked = line => fs.appendFileSync(process.env.SAYZEN_TEST_ASKED, line + String.fromCharCode(10));
const TAB = String.fromCharCode(9);
const values = { CFBundleShortVersionString: '9.8.7', CFBundleVersion: '9.8.7', SUPublicEDKey: key, SUFeedURL: 'https://github.com/edgetr/Sayzen/releases/latest/download/appcast.xml', LSMinimumSystemVersion: '14.0' };
cp.execFileSync = (cmd, args) => {
 cmd = cmd.replaceAll(String.fromCharCode(92), '/');
 let result = '';
 if (cmd === '/usr/libexec/PlistBuddy') result = values[args[1].slice(7)];
 else if (cmd === 'git') {
  if (args[0] === 'status') result = '';
  else if (args[0] === 'rev-parse') result = args.includes('--abbrev-ref') ? 'main' : args[1] === 'HEAD' ? (scenario.head || 'c0ffee') : args[1] === 'origin/main' ? (scenario.origin || 'c0ffee') : (() => { throw new Error('Forbidden test git rev-parse: ' + args.join(' ')) })();
  else if (args[0] === 'ls-remote') result = scenario.remoteTag ? 'c0ffee' + TAB + 'refs/tags/v9.8.7' : '';
  else if (['fetch', 'tag', 'push'].includes(args[0]) && scenario.publish) asked('git ' + args.join(' '));
  else throw new Error('Forbidden test git: ' + args.join(' '));
 }
 // gh answers only a run that is meant to publish, and only to create its release: every release stays, so
 // deleting one is refused.
 else if (cmd === 'gh' && scenario.publish) {
  if (args[0] === 'release' && args[1] === 'create') asked('gh release create ' + args[2] + ' ' + args.slice(3, args.indexOf('--repo')).map(file => file.split('/').pop()).join(' '));
  else throw new Error('Forbidden test gh: ' + args.join(' '));
 }
 else if (cmd === 'security') result = scenario.noDevID ? '  1) 88BE81C26C31A025957F63E7049ED75B0C4BB27D "Apple Development: test@example.com (TEST123456)"\\n     1 valid identities found' : '  1) AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA "Developer ID Application: Test Developer (TEST123456)"\\n     1 valid identities found';
 else if (cmd.endsWith('/generate_keys')) result = key;
 else if (cmd.endsWith('/sign_update')) { const b = fs.readFileSync(args.at(-1)); asked('sign_update ' + args.at(-1).split('/').pop()); result = 'sparkle:edSignature="' + crypto.sign(null,b,privateKey).toString('base64') + '" length="' + b.length + '"'; }
 else if (cmd === './scripts/build-app.sh') { asked('build'); fs.mkdirSync('dist/Sayzen.app/Contents/MacOS', {recursive:true}); }
 else if (cmd === 'codesign') {
  if (args.includes('-r-')) result = 'designated => anchor apple generic and identifier "com.sayzen.mac" and certificate leaf[subject.OU] = TEST123456';
  else if (args.includes('--sign')) asked('codesign ' + args.at(-1).split('/').pop());
 }
 else if (cmd === 'xcrun') asked('xcrun ' + args.slice(0, 2).join(' ') + ' ' + args.at(-1).split('/').pop());
 else if (cmd === 'spctl') asked('spctl ' + args[args.indexOf('--type') + 1] + ' ' + args.at(-1).split('/').pop());
 else if (cmd === 'python3') {}
 else if (cmd === 'mktemp') result = fs.mkdtempSync(require('node:path').join(process.cwd(), 'mock-'));
 else if (cmd === 'ditto') { if (args.includes('-k')) fs.writeFileSync(args.at(-1), 'test Mac zip'); }
 else if (cmd === 'hdiutil') { if (args[0] === 'create') fs.writeFileSync(args.at(-1), 'test Mac dmg'); }
 else throw new Error('Forbidden test command: ' + cmd);
 return Buffer.from(result);
};
cp.spawnSync = (cmd,args) => {
 cmd = cmd.replaceAll(String.fromCharCode(92), '/');
 if(cmd === 'gh') return {status:1,stdout:'',stderr:''};
 if(cmd === 'git' && args[0] === 'rev-parse' && args.includes('--verify')) return {status: scenario.localTag ? 0 : 1};
 if(cmd === 'codesign') {
  const ent = scenario.disableLibVal
    ? '<key>com.apple.security.device.audio-input</key><true/><key>com.apple.security.cs.disable-library-validation</key><true/>'
    : '<key>com.apple.security.device.audio-input</key><true/>';
  return {status:0,stdout:ent,stderr:'flags=0x10000(runtime)\\nAuthority=Developer ID Application: Test Developer (TEST123456)\\nTeamIdentifier=TEST123456\\nTimestamp=10 Dec 2026 at 10:00:00\\nCDHash=abcdef\\n'};
 }
 if(cmd === 'xcrun' && args[0] === 'notarytool') {
  asked('notarytool ' + args[1] + (args[1] === 'submit' ? ' ' + args[2].split('/').pop() : ''));
  if(args[1] === 'history') return {status: scenario.noNotaryProfile ? 1 : 0, stdout:'', stderr:''};
  if(args[1] === 'submit') return {status: scenario.notaryReject ? 0 : 0, stdout: JSON.stringify({id:'sub-123', status: scenario.notaryReject ? 'Invalid' : 'Accepted'}), stderr:''};
  if(args[1] === 'log') return {status:0, stdout:'{}', stderr:''};
 }
 if(cmd === 'hdiutil' || cmd === 'rmdir') return {status:0};
 throw new Error('Forbidden test spawn: '+cmd);
};
// The fake DMG builder does not need a privileged Windows symlink.
fs.symlinkSync = (target, destination) => {
 if (target !== '/Applications') throw new Error('Unexpected test symlink: ' + target);
 fs.mkdirSync(destination);
};
require('node:module').syncBuiltinESMExports();
`
  writeFileSync(join(root, 'preload.cjs'), preload)
  const askedFile = join(root, 'asked.txt')
  const start = (args, scenario = {}, env = {}) => {
    writeFileSync(askedFile, '')
    const r = spawnSync(process.execPath, ['--require', join(root, 'preload.cjs'), script, ...args], {
      cwd: root, encoding: 'utf8', env: { ...process.env, ...env, SAYZEN_TEST_KEY: privateKey.export({ type: 'pkcs8', format: 'der' }).toString('base64'), SAYZEN_TEST_SCENARIO: JSON.stringify(scenario), SAYZEN_TEST_ASKED: askedFile }
    })
    return { ...r, asked: readFileSync(askedFile, 'utf8').split('\n').filter(Boolean) }
  }
  const run = () => {
    const r = start(['--dry-run'])
    assert.equal(r.status, 0, r.stderr + r.stdout)
    return readFileSync(join(root, 'release/appcast.xml'), 'utf8')
  }
  for (const flag of ['SAYZEN_WITH_DEV_BRIDGE', 'SAYZEN_WITH_DIAGNOSTICS']) {
    const refused = start(['--dry-run'], {}, { [flag]: '1' })
    assert.equal(refused.status, 1)
    assert.ok(refused.stderr.includes('development bridges or diagnostics'))
    assert.deepEqual(refused.asked, [])
    const update = spawnSync(process.execPath, [resolve(import.meta.dirname, 'test-update.mjs')], {
      cwd: root, encoding: 'utf8', env: { ...process.env, [flag]: '1' }
    })
    assert.equal(update.status, 1)
    assert.ok(update.stderr.includes('development bridges or diagnostics'))
  }
  const mac = run()
  assert.equal(normalize(mac), readFileSync(resolve(import.meta.dirname, 'fixtures/mac-appcast.xml'), 'utf8').replaceAll('\r\n', '\n'), 'Mac appcast changed')

  // Missing Developer ID cert, missing notary profile, disable-library-validation, or rejected notarization refuse cleanly.
  const noDevID = start(['--dry-run'], { noDevID: true })
  assert.equal(noDevID.status, 1)
  assert.ok(noDevID.stderr.includes('Developer ID Application'), noDevID.stderr)
  assert.deepEqual(noDevID.asked, [])

  const badEnt = start(['--dry-run'], { disableLibVal: true })
  assert.equal(badEnt.status, 1)
  assert.ok(badEnt.stderr.includes('disable-library-validation'), badEnt.stderr)

  const noProfile = start(['--dry-run', '--notarize'], { noNotaryProfile: true })
  assert.equal(noProfile.status, 1)
  assert.ok(noProfile.stderr.includes('notarytool profile'), noProfile.stderr)
  assert.deepEqual(noProfile.asked, ['notarytool history'])

  const rejected = start(['--dry-run', '--notarize'], { notaryReject: true })
  assert.equal(rejected.status, 1)
  assert.ok(rejected.stderr.includes('notarization failed'), rejected.stderr)
  assert.ok(rejected.asked.includes('notarytool log'), rejected.asked.join(', '))

  // Without --dry-run. A main that is not origin's, or a tag that already exists, stops before anything is built.
  for (const [scenario, said] of [[{ head: 'aaaaaa', origin: 'bbbbbb' }, 'origin/main'], [{ remoteTag: true }, 'already exists'], [{ localTag: true }, 'already exists']]) {
    const refused = start([], { publish: true, ...scenario })
    assert.equal(refused.status, 1, refused.stderr + refused.stdout)
    assert.ok(refused.stderr.includes(said), refused.stderr)
    assert.deepEqual(refused.asked.filter(line => !line.startsWith('git fetch')), [], 'a refused release went on')
  }
  // A release for the Mac notarizes, staples and assesses both app and DMG, signs the zip after stapling, publishes and tags.
  const macOnly = start([], { publish: true })
  assert.equal(macOnly.status, 0, macOnly.stderr + macOnly.stdout)
  assert.deepEqual(macOnly.asked, [
    'git fetch origin +refs/heads/main:refs/remotes/origin/main',
    'notarytool history',
    'build',
    'notarytool submit Sayzen-9.8.7.zip',
    'xcrun stapler staple Sayzen.app',
    'xcrun stapler validate Sayzen.app',
    'spctl execute Sayzen.app',
    'codesign Sayzen.dmg',
    'notarytool submit Sayzen.dmg',
    'xcrun stapler staple Sayzen.dmg',
    'xcrun stapler validate Sayzen.dmg',
    'spctl open Sayzen.dmg',
    'xcrun stapler validate Sayzen.app',
    'spctl execute Sayzen.app',
    'sign_update Sayzen-9.8.7.zip',
    'gh release create v9.8.7 Sayzen-9.8.7.zip Sayzen.dmg appcast.xml',
    'git tag v9.8.7',
    'git push origin v9.8.7'
  ])

  writeFileSync(join(root, 'dist/windows/Sayzen-9.8.7-setup.exe'), bytes)
  // A release that carries the Windows installer attaches it under both names.
  const both = start([], { publish: true })
  assert.equal(both.status, 0, both.stderr + both.stdout)
  assert.deepEqual(both.asked.slice(-3), ['gh release create v9.8.7 Sayzen-9.8.7.zip Sayzen.dmg appcast.xml Sayzen-9.8.7-setup.exe Sayzen-Setup.exe', 'git tag v9.8.7', 'git push origin v9.8.7'])
  const xml = run()
  const enc = xml.match(/<enclosure[^>]*sparkle:os="windows"[^>]*\/>/)?.[0]
  assert.ok(enc, 'Windows enclosure missing')
  const signature = enc.match(/sparkle:edSignature="([^"]+)"/)[1]
  assert.ok(verify(null, bytes, publicKey, Buffer.from(signature, 'base64')))
  assert.equal(xml.replace(/      <enclosure[^>]*sparkle:os="windows"[^>]*\/>\n/, ''), mac)
  if (output) {
    mkdirSync(output, { recursive: true })
    writeFileSync(join(output, 'appcast.xml'), xml)
    writeFileSync(join(output, 'installer.exe'), bytes)
    writeFileSync(join(output, 'public-key.txt'), key)
  }
  console.log('Release tests passed: unchanged Mac feed; test-signed Windows enclosure; origin and tag checks; nothing is deleted')
} finally { rmSync(root, { recursive: true, force: true }) }
