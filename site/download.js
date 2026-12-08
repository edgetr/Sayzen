document.addEventListener('DOMContentLoaded', () => {
  // Every download link fetches the newest release's disk image directly (releases/latest/download/Sayzen.dmg;
  // every release names it the same). When a release can be read, its version is shown and the links name that
  // exact release; when it can't (offline, rate limited), nothing changes and the label stays empty.
  const show = (release) => {
    if (!release) return
    const version = /^v?(\d+\.\d+\.\d+)$/.exec(release.tag ?? '')?.[1]
    if (version)
      for (const element of document.querySelectorAll('[data-version]')) element.textContent = `Version ${version}`
    if (release.dmg && /^https:\/\/github\.com\//.test(release.dmg))
      for (const link of document.querySelectorAll('a[data-download="mac"]')) link.href = release.dmg
  }
  // GitHub allows few anonymous requests, so a found release is kept for an hour. "No release yet" is kept
  // only five minutes, so the links reach the files soon after the first release is published.
  let cached = null
  try {
    cached = JSON.parse(localStorage.getItem('sayzen-release-4') ?? 'null')
  } catch {}
  if (cached && Date.now() - cached.at < (cached.release ? 3600000 : 300000)) show(cached.release)
  else
    fetch('https://api.github.com/repos/edgetr/Sayzen/releases?per_page=10', {
      headers: { Accept: 'application/vnd.github+json' }
    })
      .then((response) => (response.ok ? response.json() : null))
      .then((releases) => {
        if (!Array.isArray(releases)) return
        const diskImage = (item) => (item.assets ?? []).find((asset) => /\.dmg$/i.test(asset.name ?? ''))
        // The newest published release that carries the disk image.
        const found = releases.find((item) => !item.draft && !item.prerelease && diskImage(item))
        const release = found ? { tag: found.tag_name, dmg: diskImage(found).browser_download_url } : null
        try {
          localStorage.setItem('sayzen-release-4', JSON.stringify({ at: Date.now(), release }))
        } catch {}
        show(release)
      })
      .catch(() => {})
})
