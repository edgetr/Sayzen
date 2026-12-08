// Runs in <head>, so the visitor's system is known before anything is drawn. html[data-os] is 'windows' on
// Windows, 'other' where Sayzen doesn't run (Linux, ChromeOS, phones), which shows the Mac download with a short
// note, and 'mac' otherwise. Elements with data-for="mac" or data-for="windows" show for that system only.
;(() => {
  const agent = navigator.userAgent
  const platform = `${navigator.userAgentData?.platform ?? ''} ${navigator.platform ?? ''}`
  let os = 'mac'
  if (/android|iphone|ipod/i.test(agent)) os = 'other'
  else if (/win/i.test(platform) || /windows/i.test(agent)) os = 'windows'
  else if (/linux|cros|x11/i.test(`${platform} ${agent}`)) os = 'other'
  document.documentElement.dataset.os = os
})()

document.addEventListener('DOMContentLoaded', () => {
  // Every download link fetches the newest release's file directly (releases/latest/download/Sayzen.dmg or
  // Sayzen-Setup.exe; every release names them the same). When a release can be read, its version is shown and
  // the links name that exact release; when it can't (offline, rate limited), nothing changes and the label
  // stays empty. The Windows installer can come from an older release than the Mac's, so a Windows visitor
  // sees the version of the release their installer is in.
  const show = (release) => {
    if (!release) return
    const tag = document.documentElement.dataset.os === 'windows' ? release.exeTag : release.tag
    const version = /^v?(\d+\.\d+\.\d+)$/.exec(tag ?? '')?.[1]
    if (version)
      for (const element of document.querySelectorAll('[data-version]')) element.textContent = `Version ${version}`
    for (const os of ['mac', 'windows']) {
      const url = os === 'mac' ? release.dmg : release.exe
      if (url && /^https:\/\/github\.com\//.test(url))
        for (const link of document.querySelectorAll(`a[data-download="${os}"]`)) link.href = url
    }
  }
  // GitHub allows few anonymous requests, so a found release is kept for an hour. "No release yet" is kept
  // only five minutes, so the links reach the files soon after the first release is published.
  let cached = null
  try {
    cached = JSON.parse(localStorage.getItem('sayzen-release-3') ?? 'null')
  } catch {}
  if (cached && Date.now() - cached.at < (cached.release ? 3600000 : 300000)) show(cached.release)
  else
    fetch('https://api.github.com/repos/edgetr/sayzen-releases/releases?per_page=10', {
      headers: { Accept: 'application/vnd.github+json' }
    })
      .then((response) => (response.ok ? response.json() : null))
      .then((releases) => {
        if (!Array.isArray(releases)) return
        const published = releases.filter((item) => !item.draft && !item.prerelease)
        const found = published[0]
        const installer = (item) => (item.assets ?? []).find((asset) => asset.name === 'Sayzen-Setup.exe')
        // A release without a Windows installer leaves Windows on the newest one that has it.
        const windows = published.find(installer)
        const release = found
          ? {
              tag: found.tag_name,
              dmg: (found.assets ?? []).find((asset) => /\.dmg$/i.test(asset.name ?? ''))?.browser_download_url,
              exe: windows && installer(windows).browser_download_url,
              exeTag: windows?.tag_name
            }
          : null
        try {
          localStorage.setItem('sayzen-release-3', JSON.stringify({ at: Date.now(), release }))
        } catch {}
        show(release)
      })
      .catch(() => {})
})
