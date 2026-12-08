// Appearance, as in the app's Settings › Appearance: light or dark, and one of five accents (Graphite unless chosen).
// Runs in <head> before anything is drawn, so a returning visitor never sees the wrong colours.
// A choice made on the page is remembered; until then the theme follows the system.
;(() => {
  const root = document.documentElement
  const accents = ['graphite', 'ultramarine', 'clay', 'iris', 'rose']
  const read = (key) => {
    try {
      return localStorage.getItem(key)
    } catch {
      return null
    }
  }
  const system = matchMedia('(prefers-color-scheme: dark)')
  const storedAccent = read('sayzen-accent')
  const storedTheme = read('sayzen-theme')
  root.dataset.accent = accents.includes(storedAccent) ? storedAccent : 'graphite'
  root.dataset.theme = storedTheme === 'dark' || storedTheme === 'light' ? storedTheme : system.matches ? 'dark' : 'light'
  root.classList.remove('no-js')
  root.classList.add('js')
  system.addEventListener('change', (event) => {
    if (!read('sayzen-theme')) root.dataset.theme = event.matches ? 'dark' : 'light'
  })
})()
