// Publishes the version in Resources/Info.plist as a Sayzen release for the in-app updater.
//   node scripts/release.mjs [--dry-run]
//
// Builds the app as a release build, signed with the self-signed "Sayzen" identity and the hardened runtime
// (Sparkle installs an update only when it is signed with the same certificate as the running app, and only
// after checking its EdDSA signature against SUPublicEDKey). Zips it for the updater, puts the same signed app
// in Sayzen.dmg for downloads from the website, signs the zip with the Sparkle key in the login Keychain,
// writes appcast.xml (this release and the two before it), and creates the GitHub release in
// edgetr/sayzen-releases with the notes in docs/releases/<version>.md. The releases repository then keeps only
// the newest three releases, and the newest one with the Windows installer when none of those three has it.
// --dry-run stops before publishing and leaves the files in release/; it checks neither the branch nor origin.
import { execFileSync, spawnSync } from 'node:child_process'
import { copyFileSync, existsSync, mkdirSync, readFileSync, readdirSync, rmSync, statSync, symlinkSync, writeFileSync } from 'node:fs'
import { join } from 'node:path'

const REPO = 'edgetr/sayzen-releases'
// SHA-1 of the "Sayzen" certificate in the login Keychain; its root hash pins every release.
const IDENTITY = '3A5A9AAABB4F9D1720F898D4E8805C75A7424076'
const SPARKLE_ACCOUNT = 'sayzen'
const SPARKLE_BIN = '.build/artifacts/sparkle/Sparkle/bin'
const KEEP = 3
const dry = process.argv.includes('--dry-run')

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
if (!run('security', ['find-identity', '-p', 'codesigning']).includes(IDENTITY)) fail('the Sayzen signing identity is not in the Keychain.')
const publicKey = run(join(SPARKLE_BIN, 'generate_keys'), ['--account', SPARKLE_ACCOUNT, '-p'])
if (plistValue('Resources/Info.plist', 'SUPublicEDKey') !== publicKey) fail('SUPublicEDKey does not match the Sparkle key in the Keychain.')

run('./scripts/build-app.sh', ['release'], { stdio: 'inherit' })

// The app updates only if it is the version released, points at this repository and is signed by the pinned
// certificate with the hardened runtime and exactly the entitlements in Resources/Sayzen.entitlements.
const info = join(app, 'Contents/Info.plist')
if (plistValue(info, 'CFBundleShortVersionString') !== version) fail('the built app has another version.')
if (!plistValue(info, 'SUFeedURL').includes(`${REPO}/releases/latest/download/appcast.xml`)) fail('SUFeedURL does not point at the releases repository.')
if (plistValue(info, 'SUPublicEDKey') !== publicKey) fail('the built app carries another update key.')
run('codesign', ['--verify', '--deep', '--strict', app])
const requirement = execFileSync('codesign', ['-d', '-r-', app]).toString()
if (!requirement.toLowerCase().includes(`certificate root = h"${IDENTITY.toLowerCase()}"`)) fail('the app is not signed by the Sayzen certificate.')
const signature = spawnSync('codesign', ['-d', '-vvv', '--entitlements', '-', '--xml', app], { encoding: 'utf8' })
if (!/flags=0x10000\(runtime\)/.test(signature.stderr)) fail('the app is not signed with the hardened runtime.')
const entitlements = (text) => [...text.matchAll(/<key>([^<]+)<\/key>\s*<([a-z]+)/g)].map((m) => `${m[1]}=${m[2]}`).sort().join()
if (entitlements(signature.stdout) !== entitlements(readFileSync('Resources/Sayzen.entitlements', 'utf8')))
  fail('the app is signed with other entitlements than Resources/Sayzen.entitlements.')
run('python3', ['scripts/verify-package.py'], { stdio: 'inherit' })
// codesign -d writes what it finds to stderr; the CDHash line needs -vvv.
const cdhash = (path) => spawnSync('codesign', ['-d', '-vvv', path], { encoding: 'utf8' }).stderr.match(/^CDHash=([0-9a-f]+)$/m)?.[1]
// macOS remembers keychain access by the keychain helper's code hash (native/keychain/main.swift), so it must be
// the helper every earlier release shipped. It runs, and answers no one but Sayzen: this script is not Sayzen,
// and the shipped helper takes no options.
const helper = join(app, 'Contents/MacOS/sayzen-keychain')
if (!existsSync(helper) || cdhash(helper) !== readFileSync('build/keychain/cdhash', 'utf8').trim())
  fail('the keychain helper changed; every Mac would ask for keychain access again.')
if (spawnSync(helper, ['read']).status !== 3 || spawnSync(helper, ['read', '--no-ui']).status !== 64)
  fail('the keychain helper does not refuse other callers.')
// And it answers a hardened Sayzen: the same caller checks against parents signed with the Sayzen certificate,
// one as a release is and others not (Tests/SayzenTests/KeychainHelperTests.swift).
run('swift', ['test', '--filter', 'KeychainHelperTests'], { stdio: 'inherit', env: { ...process.env, SAYZEN_SIGNING_TESTS: '1' } })

mkdirSync('release', { recursive: true })
// The Windows installer's copy goes too: one left by an earlier release must not sit beside this release's files.
for (const file of [zip, dmg, feed, windowsDownload]) rmSync(file, { force: true })
run('ditto', ['-c', '-k', '--sequesterRsrc', '--keepParent', app, zip])

// The disk image holds the app signed above, untouched, next to a link to /Applications.
const staging = run('mktemp', ['-d', '/tmp/sayzen-dmg-XXXXXX'])
try {
  run('ditto', [app, join(staging, 'Sayzen.app')])
  symlinkSync('/Applications', join(staging, 'Applications'))
  run('hdiutil', ['create', '-volname', 'Sayzen', '-srcfolder', staging, '-format', 'UDZO', '-fs', 'HFS+', '-ov', dmg])
} finally {
  rmSync(staging, { recursive: true, force: true })
}
const mount = run('mktemp', ['-d', '/tmp/sayzen-mount-XXXXXX'])
let same = false
try {
  run('hdiutil', ['attach', dmg, '-readonly', '-nobrowse', '-mountpoint', mount])
  try {
    const inside = join(mount, 'Sayzen.app')
    run('codesign', ['--verify', '--deep', '--strict', inside])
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
if (dry) process.exit(0)
if (readFileSync(feed, 'utf8') !== appcast) fail(`${feed} changed after it was written.`)
// Asked again: the build above took minutes.
if (tagExists()) fail(`the tag ${tag} already exists here or on origin.`)

run('gh', ['release', 'create', tag, zip, dmg, feed, ...(windowsEnclosure.length ? [windows, windowsDownload] : []), '--repo', REPO, '--title', `Sayzen ${version}`, '--notes-file', notes])
run('git', ['tag', tag])
run('git', ['push', 'origin', tag])
console.log(`release: published ${tag}: https://github.com/${REPO}/releases/tag/${tag}`)

// The releases repository keeps the newest KEEP releases. Older ones go once this release is the one GitHub
// serves as latest; a failure here leaves them and never undoes the release. A release for the Mac only carries
// no Windows installer, so the newest release that has one also stays until a kept release has one: it is the
// file the website's Windows download fetches.
const order = (name) => (/^v(\d+)\.(\d+)\.(\d+)$/.exec(name) ?? []).slice(1).map(Number)
const newer = (a, b) => {
  const [x, y] = [order(a), order(b)]
  for (let i = 0; i < 3; i++) if (x[i] !== y[i]) return y[i] - x[i]
  return 0
}
try {
  let latest = ''
  for (let attempt = 0; attempt < 5 && latest !== tag; attempt++) {
    if (attempt) spawnSync('sleep', ['3'])
    latest = run('gh', ['api', `repos/${REPO}/releases/latest`, '--jq', '.tag_name'])
  }
  if (latest !== tag) throw new Error(`latest is ${latest}, not ${tag}`)
  // One line a release: its tag, whether it is a prerelease, and its assets' names.
  const listed = run('gh', ['api', '--paginate', `repos/${REPO}/releases?per_page=100`, '--jq',
    '.[] | select(.draft | not) | [.tag_name, (.prerelease | tostring), ([.assets[].name] | join("/"))] | join("\\t")'])
    .split('\n').map((line) => line.split('\t')).filter(([name]) => order(name ?? '').length === 3)
  const tags = listed.map(([name]) => name).sort(newer)
  if (tags[0] !== tag) throw new Error(`the newest release is ${tags[0]}, not ${tag}`)
  // The website skips prereleases, so one of those doesn't count as having the installer.
  const withInstaller = new Set(listed.filter(([, prerelease, assets]) => prerelease === 'false' && (assets ?? '').split('/').includes(WINDOWS_ASSET)).map(([name]) => name))
  let old = tags.slice(KEEP)
  const windowsRelease = tags.slice(0, KEEP).some((name) => withInstaller.has(name)) ? undefined : old.find((name) => withInstaller.has(name))
  if (windowsRelease) {
    old = old.filter((name) => name !== windowsRelease)
    console.log(`release: kept ${windowsRelease}: it is the newest release with ${WINDOWS_ASSET}, and the website's Windows download fetches it from there.`)
  }
  for (const stale of old) {
    try {
      run('gh', ['release', 'delete', stale, '--repo', REPO, '--yes', '--cleanup-tag'])
      console.log(`release: removed ${stale}`)
    } catch (error) {
      console.error(`release: couldn't fully remove ${stale} (${error.message}); check it by hand.`)
    }
  }
} catch (error) {
  console.error(`release: kept the older releases (${error.message}); remove them by hand.`)
}
