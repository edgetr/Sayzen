// Docs navigation and appearance controls on the docs, download and not-found pages.
;(() => {
  const root = document.documentElement
  // Keep the same links and current page at every width. Without JS they remain visible.
  const topics = document.querySelector('.docs .side')
  if (topics) {
    const toggle = document.createElement('button')
    toggle.type = 'button'
    toggle.className = 'topics-toggle'
    toggle.textContent = 'Browse docs'
    topics.id = 'docs-topics'
    toggle.setAttribute('aria-controls', topics.id)
    toggle.setAttribute('aria-expanded', 'false')
    topics.before(toggle)
    toggle.addEventListener('click', () => {
      toggle.setAttribute('aria-expanded', String(toggle.getAttribute('aria-expanded') !== 'true'))
    })
    // A touch in WebKit can leave focus on the body, outside the topics panel.
    document.addEventListener('keydown', event => {
      if (event.key !== 'Escape' || !toggle.getClientRects().length) return
      if (toggle.getAttribute('aria-expanded') !== 'true' || document.querySelector('.accent-menu:not([hidden])')) return
      event.preventDefault()
      toggle.setAttribute('aria-expanded', 'false')
      toggle.focus()
    })
  }

  const accentNames = {
    graphite: 'Graphite',
    ultramarine: 'Ultramarine',
    clay: 'Clay',
    iris: 'Iris',
    rose: 'Rose'
  }
  const save = (key, value) => {
    try {
      localStorage.setItem(key, value)
    } catch {}
  }

  const closeAccentMenus = (returnFocus = false) => {
    for (const picker of document.querySelectorAll('[data-accent-picker]')) {
      const trigger = picker.querySelector('[data-accent-trigger]')
      const menu = picker.querySelector('.accent-menu')
      if (!trigger || !menu || menu.hidden) continue
      menu.hidden = true
      trigger.setAttribute('aria-expanded', 'false')
      if (returnFocus) trigger.focus()
    }
  }

  const openAccentMenu = (picker, focusCurrent = false) => {
    closeAccentMenus(false)
    const trigger = picker.querySelector('[data-accent-trigger]')
    const menu = picker.querySelector('.accent-menu')
    if (!trigger || !menu) return
    menu.hidden = false
    trigger.setAttribute('aria-expanded', 'true')
    if (focusCurrent) {
      const active = menu.querySelector('[aria-checked="true"]') || menu.querySelector('[data-set-accent]')
      active?.focus()
    }
  }

  const sync = () => {
    const activeAccent = root.dataset.accent || 'graphite'
    const label = accentNames[activeAccent] || 'Graphite'
    for (const button of document.querySelectorAll('[data-set-accent]')) {
      const active = button.dataset.setAccent === activeAccent
      button.setAttribute('aria-checked', String(active))
    }
    for (const trigger of document.querySelectorAll('[data-accent-trigger]')) {
      trigger.setAttribute('aria-label', `Accent colour: ${label}`)
    }
    for (const button of document.querySelectorAll('[data-toggle-theme]')) {
      const dark = root.dataset.theme === 'dark'
      button.setAttribute('aria-pressed', String(dark))
      button.setAttribute('aria-label', dark ? 'Switch to light appearance' : 'Switch to dark appearance')
    }
    requestAnimationFrame(() => {
      const paper = getComputedStyle(document.body).backgroundColor
      for (const meta of document.querySelectorAll('meta[name="theme-color"]')) meta.content = paper
    })
  }

  const setAccent = (accent) => {
    root.dataset.accent = accent
    save('sayzen-accent', accent)
    sync()
  }

  const setTheme = (theme) => {
    root.dataset.theme = theme
    save('sayzen-theme', theme)
    sync()
  }

  document.addEventListener('click', (event) => {
    const el = event.target instanceof Element ? event.target : null
    if (!el) return

    const trigger = el.closest('[data-accent-trigger]')
    if (trigger) {
      const picker = trigger.closest('[data-accent-picker]')
      const menu = picker?.querySelector('.accent-menu')
      if (picker && menu) {
        if (menu.hidden) openAccentMenu(picker, event.detail === 0)
        else closeAccentMenus(false)
      }
      return
    }

    const control = el.closest('[data-set-accent], [data-toggle-theme]')
    if (control) {
      if (control.dataset.setAccent) {
        setAccent(control.dataset.setAccent)
        closeAccentMenus(event.detail === 0)
      } else {
        closeAccentMenus()
        setTheme(root.dataset.theme === 'dark' ? 'light' : 'dark')
      }
      return
    }

    if (!el.closest('[data-accent-picker]')) closeAccentMenus(false)
  })

  document.addEventListener('focusin', event => {
    if (!event.target.closest('[data-accent-picker]')) closeAccentMenus()
  })

  document.addEventListener('keydown', (event) => {
    const active = document.activeElement instanceof Element ? document.activeElement : null
    if (event.key === 'Escape') {
      const openMenu = document.querySelector('.accent-menu:not([hidden])')
      if (openMenu) {
        event.preventDefault()
        closeAccentMenus(true)
      }
      return
    }
    if (!active) return
    const trigger = active.closest('[data-accent-trigger]')
    if (trigger && (event.key === 'ArrowDown' || event.key === 'ArrowUp')) {
      event.preventDefault()
      const picker = trigger.closest('[data-accent-picker]')
      if (picker) openAccentMenu(picker, true)
      return
    }
    const menu = active.closest('.accent-menu')
    if (menu && !menu.hidden) {
      const items = [...menu.querySelectorAll('[data-set-accent]')]
      const index = items.indexOf(active.closest('[data-set-accent]'))
      if (index === -1) return
      if (event.key === 'ArrowDown') {
        event.preventDefault()
        items[(index + 1) % items.length].focus()
      } else if (event.key === 'ArrowUp') {
        event.preventDefault()
        items[(index - 1 + items.length) % items.length].focus()
      } else if (event.key === 'Home') {
        event.preventDefault()
        items[0].focus()
      } else if (event.key === 'End') {
        event.preventDefault()
        items[items.length - 1].focus()
      } else if (event.key === 'Tab') {
        closeAccentMenus(false)
      }
    }
  })

  new MutationObserver(sync).observe(root, { attributes: true, attributeFilter: ['data-theme', 'data-accent'] })
  sync()
  root.classList.replace('no-js', 'js')
})()
