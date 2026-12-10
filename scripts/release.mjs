// Publishes the version in Resources/Info.plist as a Sayzen release for the in-app updater.
//   node scripts/release.mjs [--dry-run [--notarize]]
//
// Builds the app as a release build, signed with a valid Apple "Developer ID Application" certificate, a secure
// timestamp and the hardened runtime (full library validation enabled; Sparkle installs an update only when it
// carries the same Apple Team ID as the running app and passes its EdDSA signature check against SUPublicEDKey).
// Submits the app for Apple notarization, staples the ticket onto Sayzen.app, zips the stapled app for Sparkle,
// wraps the same stapled app in a signed, notarized and stapled Sayzen.dmg for website downloads, signs the zip
// with the Sparkle key in the login Keychain, writes appcast.xml (this release and the two before it), and creates
// the GitHub release in edgetr/Sayzen, tagged at the commit it was built from, with the notes in
// docs/releases/<version>.md. Every release stays.
//
// --dry-run stops before publishing and leaves the files in release/; it checks neither the branch nor origin, and
// skips Apple notarization unless --notarize is also passed. Real releases always notarize and staple.
// Override signing/notarization selection with SAYZEN_SIGN_IDENTITY, SAYZEN_TEAM_ID and SAYZEN_NOTARY_PROFILE.
import { execFileSync, spawnSync } from 'node:child_process'
import { copyFileSync, existsSync, mkdirSync, readFileSync, readdirSync, rmSync, statSync, symlinkSync, writeFileSync } from 'node:fs'
import { join } from 'node:path'

const REPO = 'edgetr/Sayzen'
const SPARKLE_ACCOUNT = 'sayzen'
const SPARKLE_BIN = '.build/artifacts/sparkle/Sparkle/bin'
const NOTARY_PROFILE = process.env.SAYZEN_NOTARY_PROFILE || 'sayzen-notary'
const KEEP = 3
const dry = process.argv.includes('--dry-run')
const shouldNotarize = !dry || process.argv.includes('--notarize')

const run = (command, args, options = {}) =>
  (execFileSync(command, args, { stdio: ['ignore', 'pipe', 'inherit'], ...options }) ?? '').toString().trim()
const fail = (message) => {
  console.error(`release: ${message}`)
  process.exit(1)
}
if (process.env.SAYZEN_WITH_DEV_BRIDGE || process.env.SAYZEN_WITH_DIAGNOSTICS) fail('Refusing to package a build with development bridges or diagnostics enabled')

const plistValue = (file, key) => run('/usr/libexec/PlistBuddy', ['-c', `Print :${key}`, file])

const version = plistValue('Resources/Info.plist', 'CFBundleShortVersionString')
const tag = `v${version}`
const app = 'dist/Sayzen.app'
const zip = `release/Sayzen-${version}.zip`
// One name in every release, so the website can link to releases/latest/download/Sayzen.dmg.
const dmg = 'release/Sayzen.dmg'
const feed = 'release/appcast.xml'
const windows = `dist/windows/Sayzen-${version}-setup.exe`
// The same installer under one name in every release, so the website can link to releases/latest/download/Sayzen-Setup.exe.
const WINDOWS_ASSET = 'Sayzen-Setup.exe'
const windowsDownload = `release/${WINDOWS_ASSET}`
const notes = `docs/releases/${version}.md`
// A tag of this version, here or on origin, means the version was released (or its release half failed): the
// tag is pushed after the GitHub release is made, so finding it late would leave a release without its tag.
const tagExists = () =>
  spawnSync('git', ['rev-parse', '--quiet', '--verify', `refs/tags/${tag}`], { stdio: 'ignore' }).status === 0 ||
  run('git', ['ls-remote', '--tags', 'origin', `refs/tags/${tag}`]) !== ''

// A release is built from a clean main that is exactly origin's, once per version, with its notes written.
if (!/^\d+\.\d+\.\d+$/.test(version)) fail(`${version} is not a version like 1.2.3.`)
if (plistValue('Resources/Info.plist', 'CFBundleVersion') !== version) fail('CFBundleVersion and CFBundleShortVersionString differ.')
if (run('git', ['rev-parse', '--abbrev-ref', 'HEAD']) !== 'main' && !dry) fail('release from main.')
if (run('git', ['status', '--porcelain', '--untracked-files=no']) && !dry) fail('commit or stash changes first.')
if (!dry) {
  // The branch's name says nothing about what it holds: a local main that is behind, ahead or diverged would
  // publish something other than what was merged.
  run('git', ['fetch', 'origin', '+refs/heads/main:refs/remotes/origin/main'])
  if (run('git', ['rev-parse', 'HEAD']) !== run('git', ['rev-parse', 'origin/main'])) fail('main is not at origin/main; pull or push first.')
  if (tagExists()) fail(`the tag ${tag} already exists here or on origin.`)
}
if (!existsSync(notes)) fail(`write ${notes} first.`)
if (spawnSync('gh', ['release', 'view', tag, '--repo', REPO], { stdio: 'ignore' }).status === 0) fail(`${tag} is already released.`)
const resolveDeveloperID = () => {
  const output = run('security', ['find-identity', '-v', '-p', 'codesigning'])
  const requested = process.env.SAYZEN_SIGN_IDENTITY?.trim()
  const teamFilter = process.env.SAYZEN_TEAM_ID?.trim()
  const matches = [...output.matchAll(/^\s*\d+\)\s+([0-9A-F]{40})\s+"(Developer ID Application:[^"]+)"/gm)]
    .map((m) => ({ sha1: m[1], name: m[2], teamId: /\(([A-Z0-9]{10})\)$/.exec(m[2])?.[1] ?? null }))
    .filter((item) => !requested || item.sha1.toLowerCase() === requested.toLowerCase() || item.name === requested)
    .filter((item) => !teamFilter || item.teamId === teamFilter)
  if (matches.length === 0) {
    fail(requested
      ? `Developer ID Application identity "${requested}" is not in the Keychain.`
      : 'no valid "Developer ID Application" signing identity is in the Keychain.')
  }
  if (matches.length > 1) {
    fail(`multiple Developer ID Application identities found (${matches.map((m) => m.name).join(', ')}); set SAYZEN_SIGN_IDENTITY or SAYZEN_TEAM_ID.`)
  }
  return matches[0]
}
const signing = resolveDeveloperID()
const publicKey = run(join(SPARKLE_BIN, 'generate_keys'), ['--account', SPARKLE_ACCOUNT, '-p'])
if (plistValue('Resources/Info.plist', 'SUPublicEDKey') !== publicKey) fail('SUPublicEDKey does not match the Sparkle key in the Keychain.')
if (shouldNotarize) {
  const notaryCheck = spawnSync('xcrun', ['notarytool', 'history', '--keychain-profile', NOTARY_PROFILE], { encoding: 'utf8' })
  if (notaryCheck.status !== 0) {
    fail(`notarytool profile "${NOTARY_PROFILE}" is not configured or unavailable. Run: xcrun notarytool store-credentials ${NOTARY_PROFILE} --apple-id <email> --team-id ${signing.teamId ?? '<TEAM_ID>'} --password <app-specific-password>`)
  }
}

run('./scripts/build-app.sh', ['release'], { stdio: 'inherit', env: { ...process.env, SAYZEN_SIGN_IDENTITY: signing.sha1 } })

// The app updates only if it is the version released, points at this repository and is signed by our Developer ID
// certificate with a secure timestamp, the hardened runtime (full library validation), and exactly the entitlements
// in Resources/Sayzen.entitlements.
const info = join(app, 'Contents/Info.plist')
if (plistValue(info, 'CFBundleShortVersionString') !== version) fail('the built app has another version.')
if (!plistValue(info, 'SUFeedURL').includes(`${REPO}/releases/latest/download/appcast.xml`)) fail('SUFeedURL does not point at this repository\'s releases.')
if (plistValue(info, 'SUPublicEDKey') !== publicKey) fail('the built app carries another update key.')
run('codesign', ['--verify', '--deep', '--strict', app])
const requirement = execFileSync('codesign', ['-d', '-r-', app]).toString()
if (!requirement.includes('identifier "com.sayzen.mac"') || !requirement.includes('anchor apple generic')) {
  fail('the app designated requirement is not an Apple-signed com.sayzen.mac identity.')
}
if (signing.teamId && !new RegExp(`certificate leaf\\[subject\\.OU\\] = "?${signing.teamId}"?`).test(requirement)) {
  fail(`the app designated requirement does not pin Team ID ${signing.teamId}.`)
}
const signature = spawnSync('codesign', ['-d', '-vvv', '--entitlements', '-', '--xml', app], { encoding: 'utf8' })
if (!/flags=0x10000\(runtime\)/.test(signature.stderr)) fail('the app is not signed with the hardened runtime.')
if (!/^Authority=Developer ID Application:/m.test(signature.stderr)) fail('the app is not signed with a Developer ID Application certificate.')
const signedTeam = signature.stderr.match(/^TeamIdentifier=([A-Z0-9]{10})$/m)?.[1]
if (!signedTeam || (signing.teamId && signedTeam !== signing.teamId)) fail('the app signature does not carry the expected Team ID.')
if (!/^Timestamp=/m.test(signature.stderr)) fail('the app signature has no secure timestamp.')
const entitlements = (text) => [...text.matchAll(/<key>([^<]+)<\/key>\s*<([a-z]+)/g)].map((m) => `${m[1]}=${m[2]}`).sort().join()
if (signature.stdout.includes('com.apple.security.cs.disable-library-validation')) {
  fail('the app must not carry disable-library-validation.')
}
if (entitlements(signature.stdout) !== entitlements(readFileSync('Resources/Sayzen.entitlements', 'utf8')))
  fail('the app is signed with other entitlements than Resources/Sayzen.entitlements.')
run('python3', ['scripts/verify-package.py'], { stdio: 'inherit' })
// codesign -d writes what it finds to stderr; the CDHash line needs -vvv.
const cdhash = (path) => spawnSync('codesign', ['-d', '-vvv', path], { encoding: 'utf8' }).stderr.match(/^CDHash=([0-9a-f]+)$/m)?.[1]

const notarize = (target) => {
  console.log(`release: submitting ${target} to Apple notarization…`)
  const res = spawnSync('xcrun', ['notarytool', 'submit', target, '--keychain-profile', NOTARY_PROFILE, '--wait', '--output-format', 'json'], { encoding: 'utf8' })
  let parsed = null
  try { parsed = JSON.parse(res.stdout || '{}') } catch {}
  if (res.status !== 0 || parsed?.status !== 'Accepted') {
    if (parsed?.id) {
      spawnSync('xcrun', ['notarytool', 'log', parsed.id, '--keychain-profile', NOTARY_PROFILE], { stdio: 'inherit' })
    }
    fail(`notarization failed for ${target} (${parsed?.status || `exit ${res.status}`}).`)
  }
  console.log(`release: notarized ${target} (${parsed.id}).`)
}

mkdirSync('release', { recursive: true })
// The Windows installer's copy goes too: one left by an earlier release must not sit beside this release's files.
for (const file of [zip, dmg, feed, windowsDownload]) rmSync(file, { force: true })
run('ditto', ['-c', '-k', '--sequesterRsrc', '--keepParent', app, zip])
if (shouldNotarize) {
  // Notarize Sayzen.app, staple the ticket onto the bundle, verify Gatekeeper acceptance, and re-zip the stapled
  // bundle so Sparkle updates deliver an app that carries its notarization ticket offline as well.
  notarize(zip)
  run('xcrun', ['stapler', 'staple', app], { stdio: 'inherit' })
  run('xcrun', ['stapler', 'validate', app], { stdio: 'inherit' })
  run('spctl', ['--assess', '--type', 'execute', '--verbose=4', app], { stdio: 'inherit' })
  rmSync(zip, { force: true })
  run('ditto', ['-c', '-k', '--sequesterRsrc', '--keepParent', app, zip])
}

// The disk image holds the signed (and stapled) app above, untouched, next to a link to /Applications.
const staging = run('mktemp', ['-d', '/tmp/sayzen-dmg-XXXXXX'])
try {
  run('ditto', [app, join(staging, 'Sayzen.app')])
  symlinkSync('/Applications', join(staging, 'Applications'))
  run('hdiutil', ['create', '-volname', 'Sayzen', '-srcfolder', staging, '-format', 'UDZO', '-fs', 'HFS+', '-ov', dmg])
} finally {
  rmSync(staging, { recursive: true, force: true })
}
run('codesign', ['--force', '--sign', signing.sha1, '--timestamp', dmg])
run('codesign', ['--verify', '--verbose=2', dmg])
if (shouldNotarize) {
  notarize(dmg)
  run('xcrun', ['stapler', 'staple', dmg], { stdio: 'inherit' })
  run('xcrun', ['stapler', 'validate', dmg], { stdio: 'inherit' })
  run('spctl', ['--assess', '--type', 'open', '--context', 'context:primary-signature', '--verbose=4', dmg], { stdio: 'inherit' })
}
const mount = run('mktemp', ['-d', '/tmp/sayzen-mount-XXXXXX'])
let same = false
try {
  run('hdiutil', ['attach', dmg, '-readonly', '-nobrowse', '-mountpoint', mount])
  try {
    const inside = join(mount, 'Sayzen.app')
    run('codesign', ['--verify', '--deep', '--strict', inside])
    if (shouldNotarize) {
      run('xcrun', ['stapler', 'validate', inside], { stdio: 'inherit' })
      run('spctl', ['--assess', '--type', 'execute', '--verbose=4', inside], { stdio: 'inherit' })
    }
    same = !!cdhash(app) && cdhash(inside) === cdhash(app)
  } finally {
    for (let attempt = 0; attempt < 4; attempt++) {
      if (spawnSync('hdiutil', ['detach', mount, '-quiet', ...(attempt === 3 ? ['-force'] : [])]).status === 0) break
      spawnSync('sleep', ['1'])
    }
  }
} finally {
  spawnSync('rmdir', [mount])
}
if (!same) fail('the disk image holds another app.')

// The update: Sparkle's EdDSA signature of the zip, then the feed with this release and the two before it.
const signed = run(join(SPARKLE_BIN, 'sign_update'), ['--account', SPARKLE_ACCOUNT, zip])
const edSignature = signed.match(/sparkle:edSignature="([^"]+)"/)?.[1]
const length = signed.match(/length="(\d+)"/)?.[1]
if (!edSignature || Number(length) !== statSync(zip).size) fail('sign_update did not sign the zip.')

// Optional Windows installer: sign the exact packaged bytes with Sparkle's existing mechanism.
let windowsEnclosure = []
if (existsSync(windows)) {
  const signedWindows = run(join(SPARKLE_BIN, 'sign_update'), ['--account', SPARKLE_ACCOUNT, windows])
  const signature = signedWindows.match(/sparkle:edSignature="([^"]+)"/)?.[1]
  const size = signedWindows.match(/length="(\d+)"/)?.[1]
  if (!signature || Number(size) !== statSync(windows).size || Number(size) === 0) fail('sign_update did not sign the Windows installer.')
  windowsEnclosure = [`      <enclosure url="https://github.com/${REPO}/releases/download/${tag}/${windows.split('/').pop()}" length="${size}" type="application/octet-stream" sparkle:edSignature="${signature}" sparkle:os="windows"/>`]
  copyFileSync(windows, windowsDownload)
}

const escape = (text) => text.replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;')
// Release notes as simple HTML, read line by line: "## " headings, "- " items and paragraphs.
const html = (markdown) => {
  const out = []
  let list = [], paragraph = []
  const flush = () => {
    if (list.length) out.push(`<ul>${list.map((item) => `<li>${escape(item)}</li>`).join('')}</ul>`)
    if (paragraph.length) out.push(`<p>${escape(paragraph.join(' '))}</p>`)
    list = []; paragraph = []
  }
  for (const line of markdown.trim().split('\n').map((text) => text.trim())) {
    if (!line) flush()
    else if (/^#{1,6} /.test(line)) { flush(); out.push(`<h3>${escape(line.replace(/^#+ /, ''))}</h3>`) }
    else if (/^[-*] /.test(line)) { if (paragraph.length) flush(); list.push(line.slice(2)) }
    else { if (list.length) flush(); paragraph.push(line) }
  }
  flush()
  return out.join('\n')
}
// Someone who skipped releases sees what each brought: this release's notes, then the ones before it, each under
// its version (<h2>Sayzen x.y.z</h2>). Sayzen shows only the versions newer than the one installed (ReleaseNotes).
const SHOWN_RELEASES = 8
const parts = (text) => text.split('.').map(Number)
const isNewer = (a, b) => { const [x, y] = [parts(a), parts(b)]; for (let i = 0; i < Math.max(x.length, y.length); i++) if ((x[i] ?? 0) !== (y[i] ?? 0)) return (x[i] ?? 0) > (y[i] ?? 0); return false }
const released = readdirSync('docs/releases').map((file) => /^(\d+\.\d+\.\d+)\.md$/.exec(file)?.[1]).filter(Boolean)
  .filter((other) => !isNewer(other, version)).sort((a, b) => (isNewer(a, b) ? -1 : 1)).slice(0, SHOWN_RELEASES)
const description = released.map((other) => `<h2>Sayzen ${other}</h2>\n${html(readFileSync(`docs/releases/${other}.md`, 'utf8'))}`).join('\n')
const minimum = plistValue(info, 'LSMinimumSystemVersion')
const item = [
  '    <item>',
  `      <title>Sayzen ${version}</title>`,
  `      <pubDate>${new Date().toUTCString()}</pubDate>`,
  `      <sparkle:version>${version}</sparkle:version>`,
  `      <sparkle:shortVersionString>${version}</sparkle:shortVersionString>`,
  `      <sparkle:minimumSystemVersion>${minimum}</sparkle:minimumSystemVersion>`,
  `      <description><![CDATA[${description}]]></description>`,
  `      <enclosure url="https://github.com/${REPO}/releases/download/${tag}/${zip.split('/').pop()}" length="${length}" type="application/octet-stream" sparkle:edSignature="${edSignature}"/>`,
  ...windowsEnclosure,
  '    </item>'
].join('\n')
// Earlier releases' items come from the feed of the current latest release, if there is one.
let earlier = []
const previous = spawnSync('gh', ['release', 'download', '--repo', REPO, '--pattern', 'appcast.xml', '--output', '-'], { encoding: 'utf8' })
if (previous.status === 0) earlier = (previous.stdout.match(/ {4}<item>[\s\S]*?<\/item>/g) ?? []).slice(0, KEEP - 1)
const appcast = [
  '<?xml version="1.0" encoding="utf-8"?>',
  '<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">',
  '  <channel>',
  '    <title>Sayzen</title>',
  `    <link>https://github.com/${REPO}</link>`,
  item,
  ...earlier,
  '  </channel>',
  '</rss>',
  ''
].join('\n')
writeFileSync(feed, appcast)

console.log(`release: ${zip} (${Math.round(statSync(zip).size / 1048576)} MB), ${dmg} and ${feed} are ready.`)
if (dry && !shouldNotarize) console.log('release: notarization skipped in --dry-run (pass --notarize to submit to Apple).')
if (dry) process.exit(0)
if (readFileSync(feed, 'utf8') !== appcast) fail(`${feed} changed after it was written.`)
// Asked again: the build above took minutes.
if (tagExists()) fail(`the tag ${tag} already exists here or on origin.`)

run('gh', ['release', 'create', tag, zip, dmg, feed, ...(windowsEnclosure.length ? [windows, windowsDownload] : []), '--repo', REPO, '--target', run('git', ['rev-parse', 'HEAD']), '--title', `Sayzen ${version}`, '--notes-file', notes])
run('git', ['tag', tag])
run('git', ['push', 'origin', tag])
console.log(`release: published ${tag}: https://github.com/${REPO}/releases/tag/${tag}`)
