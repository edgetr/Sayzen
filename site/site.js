// Shared by every page: appearance popover and controls, safe scroll reveals,
// hero OLED notch stage, dictation cleanup sample, workflow tabs, FAQ and section rail.
;(() => {
  const root = document.documentElement
  const still = matchMedia('(prefers-reduced-motion: reduce)').matches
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
      if (button.getAttribute('role') === 'menuitemradio') button.setAttribute('aria-checked', String(active))
      else button.setAttribute('aria-pressed', String(active))
    }
    for (const trigger of document.querySelectorAll('[data-accent-trigger]')) {
      trigger.setAttribute('aria-label', `Accent colour: ${label}`)
    }
    for (const button of document.querySelectorAll('[data-set-theme]'))
      button.setAttribute('aria-pressed', String(button.dataset.setTheme === root.dataset.theme))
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
        if (menu.hidden) openAccentMenu(picker, false)
        else closeAccentMenus(false)
      }
      return
    }

    const control = el.closest('[data-set-accent], [data-set-theme], [data-toggle-theme]')
    if (control) {
      if (control.dataset.setAccent) {
        const fromMenu = Boolean(control.closest('.accent-menu'))
        setAccent(control.dataset.setAccent)
        if (fromMenu) closeAccentMenus(event.detail === 0)
      } else if (control.dataset.setTheme) {
        setTheme(control.dataset.setTheme)
      } else {
        setTheme(root.dataset.theme === 'dark' ? 'light' : 'dark')
      }
      return
    }

    if (!el.closest('[data-accent-picker]')) closeAccentMenus(false)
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

  // Safe scroll reveals: only elements strictly below the fold on initial load animate in,
  // and fast scrolls, anchor jumps, focus or find-in-page always reveal immediately.
  const reveals = [...document.querySelectorAll('[data-reveal]')]
  if (!still && reveals.length && 'IntersectionObserver' in window) {
    const pending = new Set()
    const revealElement = (element, instant = false) => {
      if (instant) element.classList.add('reveal-instant')
      element.classList.remove('reveal-pending')
      pending.delete(element)
      observer.unobserve(element)
    }
    const revealVisibleOrPassed = (instant = false) => {
      const limit = window.innerHeight + 120
      for (const element of [...pending]) {
        if (element.getBoundingClientRect().top <= limit) revealElement(element, instant)
      }
    }
    const revealUpToTarget = (hash) => {
      if (!hash || hash.length < 2) return
      const target = document.getElementById(decodeURIComponent(hash.slice(1)))
      if (!target) return
      const targetBottom = target.getBoundingClientRect().bottom + window.scrollY + window.innerHeight
      for (const element of [...pending]) {
        const elTop = element.getBoundingClientRect().top + window.scrollY
        if (elTop <= targetBottom || target.contains(element)) revealElement(element, true)
      }
    }
    const observer = new IntersectionObserver(
      (entries) => {
        for (const entry of entries) {
          if (!entry.isIntersecting) continue
          revealElement(entry.target)
        }
      },
      { rootMargin: '120px 0px 120px 0px', threshold: 0 }
    )
    const fold = window.innerHeight * 0.96
    for (const element of reveals) {
      if (element.getBoundingClientRect().top > fold) {
        element.classList.add('reveal-pending')
        pending.add(element)
        observer.observe(element)
      }
    }
    if (location.hash) revealUpToTarget(location.hash)
    let revealFrame = 0
    const scheduleRevealCheck = () => {
      if (!pending.size || revealFrame) return
      revealFrame = requestAnimationFrame(() => {
        revealFrame = 0
        revealVisibleOrPassed()
      })
    }
    document.addEventListener('scroll', scheduleRevealCheck, { passive: true })
    document.addEventListener('scrollend', () => revealVisibleOrPassed(true), { passive: true })
    window.addEventListener('resize', scheduleRevealCheck, { passive: true })
    window.addEventListener('hashchange', () => {
      revealUpToTarget(location.hash)
      revealVisibleOrPassed(true)
    })
    document.addEventListener('click', (event) => {
      const anchor = event.target instanceof Element ? event.target.closest('a[href^="#"]') : null
      if (anchor) revealUpToTarget(anchor.getAttribute('href'))
    })
    document.addEventListener('focusin', (event) => {
      const host = event.target instanceof Element ? event.target.closest('[data-reveal].reveal-pending') : null
      if (host) revealElement(host, true)
    })
    document.addEventListener('beforematch', (event) => {
      const host = event.target instanceof Element ? event.target.closest('[data-reveal].reveal-pending') : null
      if (host) revealElement(host, true)
    })
  }

  // Interactive workflow tabs (accessible tablist with Arrow/Home/End support).
  for (const container of document.querySelectorAll('[data-tabs]')) {
    const tabs = [...container.querySelectorAll('[role="tab"][data-tab]')]
    const panels = [...container.querySelectorAll('[role="tabpanel"][data-tab-panel]')]
    if (!tabs.length) continue
    const activate = (name, focusTab = false) => {
      for (const tab of tabs) {
        const selected = tab.dataset.tab === name
        tab.setAttribute('aria-selected', String(selected))
        tab.tabIndex = selected ? 0 : -1
        if (selected && focusTab) tab.focus()
      }
      for (const panel of panels) {
        panel.hidden = panel.dataset.tabPanel !== name
      }
    }
    container.addEventListener('click', (event) => {
      const tab = event.target instanceof Element ? event.target.closest('[role="tab"][data-tab]') : null
      if (!tab || !container.contains(tab)) return
      activate(tab.dataset.tab, false)
    })
    container.addEventListener('keydown', (event) => {
      const tab = event.target instanceof Element ? event.target.closest('[role="tab"][data-tab]') : null
      if (!tab || !container.contains(tab)) return
      const index = tabs.indexOf(tab)
      if (index === -1) return
      if (event.key === 'ArrowRight') {
        event.preventDefault()
        activate(tabs[(index + 1) % tabs.length].dataset.tab, true)
      } else if (event.key === 'ArrowLeft') {
        event.preventDefault()
        activate(tabs[(index - 1 + tabs.length) % tabs.length].dataset.tab, true)
      } else if (event.key === 'Home') {
        event.preventDefault()
        activate(tabs[0].dataset.tab, true)
      } else if (event.key === 'End') {
        event.preventDefault()
        activate(tabs[tabs.length - 1].dataset.tab, true)
      }
    })
  }

  // "You said" turns into "Sayzen wrote" on hover, focus, click or tap.
  const cleanup = document.querySelector('.cleanup')
  if (cleanup) {
    const tokens = [...cleanup.querySelectorAll('.cleanup-text .t')]
    tokens.forEach((token, index) => {
      const from = document.createElement('span')
      from.className = 'from'
      from.textContent = token.textContent
      const to = document.createElement('span')
      to.className = 'to'
      to.textContent = token.dataset.to
      token.replaceChildren(from, to)
      token.style.setProperty('--d', `${index * 30}ms`)
    })
    const measure = () =>
      tokens.forEach((token) => {
        token.style.setProperty('--a', `${token.firstChild.offsetWidth}px`)
        token.style.setProperty('--b', `${token.lastChild.offsetWidth}px`)
      })
    measure()
    document.fonts?.ready.then(measure)
    addEventListener('resize', measure)
    let pinned = still
    const set = (clean) => {
      cleanup.classList.toggle('clean', clean)
      cleanup.setAttribute('aria-pressed', String(clean))
    }
    if (still) set(true)
    cleanup.addEventListener('pointerenter', (event) => {
      if (event.pointerType === 'mouse' && !pinned) set(true)
    })
    cleanup.addEventListener('pointerleave', (event) => {
      if (event.pointerType === 'mouse' && !pinned) set(false)
    })
    cleanup.addEventListener('click', () => {
      pinned = !pinned
      set(pinned)
    })
    cleanup.addEventListener('keydown', (event) => {
      if (event.key === 'Enter' || event.key === ' ') {
        event.preventDefault()
        pinned = !pinned
        set(pinned)
      }
    })
    cleanup.addEventListener('focus', () => {
      if (!pinned) set(true)
    })
    cleanup.addEventListener('blur', () => {
      if (!pinned) set(false)
    })
  }

  // Hero OLED notch island + live acoustic waveform stage:
  // fast, immediate proof above the fold (voice -> notch -> clean answer within ~2s).
  const ease = 'cubic-bezier(0.22, 0.8, 0.28, 1)'
  const shapeOf = (body) => [body.offsetWidth, body.offsetHeight, getComputedStyle(body).borderRadius]
  const notchOf = (element) => {
    const notch = element.parentElement.querySelector(':scope > .notch')
    if (notch) return [notch.offsetWidth, notch.offsetHeight, '0px 0px 12px 12px']
    const style = getComputedStyle(element)
    return [parseFloat(style.getPropertyValue('--notch-w')) || 164, parseFloat(style.getPropertyValue('--notch-h')) || 30, '0px 0px 12px 12px']
  }
  const frame = ([width, height, radius]) => ({ width: `${width}px`, height: `${height}px`, borderRadius: radius })
  const island = {
    show(element, from) {
      const body = element.querySelector('.island-body')
      body.getAnimations().forEach((animation) => animation.cancel())
      element.classList.remove('closing')
      element.classList.add('on')
      if (still) return
      body.animate([frame(from || notchOf(element)), frame(shapeOf(body))], { duration: 640, easing: ease })
    },
    hide(element) {
      if (!element.classList.contains('on')) return Promise.resolve()
      const body = element.querySelector('.island-body')
      if (still) return Promise.resolve(element.classList.remove('on'))
      element.classList.add('closing')
      const fold = body.animate([frame(shapeOf(body)), frame(notchOf(element))], { duration: 580, easing: 'cubic-bezier(0.4, 0, 0.2, 1)', fill: 'forwards' })
      return fold.finished.then(() => {
        element.classList.remove('on', 'closing')
        fold.cancel()
      }, () => {})
    },
    morph(from, to) {
      const shape = from.classList.contains('on') ? shapeOf(from.querySelector('.island-body')) : null
      from.querySelector('.island-body').getAnimations().forEach((animation) => animation.cancel())
      from.classList.remove('on', 'closing')
      island.show(to, shape)
    },
    reset(element, on = false) {
      element.querySelector('.island-body').getAnimations().forEach((animation) => animation.cancel())
      element.classList.remove('closing')
      element.classList.toggle('on', on)
    }
  }
  const liveWords = (box, max) => {
    const track = document.createElement('span')
    track.className = 'track'
    box.classList.add('live')
    box.replaceChildren(track)
    let total = 0
    const pad = () => parseFloat(getComputedStyle(track).paddingLeft) * 2
    const fit = () => {
      const want = total + pad()
      box.style.width = `${Math.min(want, max())}px`
    }
    return {
      add(word) {
        const span = document.createElement('span')
        span.textContent = word
        track.append(span)
        const width = span.offsetWidth
        const gap = parseFloat(getComputedStyle(span).marginLeft) || 0
        total += width + gap
        box.classList.add('on')
        fit()
        if (!still)
          span.animate(
            [{ maxWidth: '0px', marginLeft: '0px', opacity: 0, filter: 'blur(4px)' }, { maxWidth: `${width}px`, marginLeft: `${gap}px`, opacity: 1, filter: 'blur(0)' }],
            { duration: 380, easing: 'cubic-bezier(0.22, 0.8, 0.28, 1)' }
          )
        while (track.children.length > 40) track.firstElementChild.remove()
      },
      end(into) {
        if (into && !still && box.classList.contains('on')) {
          const from = box.getBoundingClientRect()
          const to = into.getBoundingClientRect()
          const drop = `translateY(${to.top + to.height / 2 - (from.top + from.height / 2)}px)`
          const end = { width: `${to.width}px`, height: `${to.height}px`, transform: drop }
          box.animate(
            [{ width: `${from.width}px`, height: `${from.height}px`, transform: 'translateY(0)', opacity: 1 }, { ...end, opacity: 1, offset: 0.72 }, { ...end, opacity: 0 }],
            { duration: 540, easing: 'cubic-bezier(0.4, 0, 0.2, 1)' }
          )
          track.animate([{ opacity: 1, filter: 'blur(0)' }, { opacity: 0, filter: 'blur(5px)' }], { duration: 160, easing: 'ease-out', fill: 'forwards' })
        }
        box.classList.remove('on')
        box.style.width = '0px'
      },
      clear() {
        track.getAnimations().forEach((animation) => animation.cancel())
        track.replaceChildren()
        total = 0
        box.classList.remove('on')
        box.style.width = '0px'
      }
    }
  }

  const stage = document.getElementById('ask')
  if (stage) {
    const said = document.getElementById('ask-said')
    const pill = document.getElementById('ask-pill')
    const answer = document.getElementById('ask-answer')
    const compact = document.getElementById('ask-compact')
    const thinking = document.getElementById('ask-thinking')
    const stream = document.getElementById('ask-stream')
    const actions = document.getElementById('ask-actions')
    const elapsed = document.getElementById('ask-elapsed')
    const bars = [...pill.querySelectorAll('.bars i')]
    const bubble = liveWords(said, () => Math.min(400, stage.clientWidth * 0.9))
    const question = 'what time is it in Tokyo'
    const reply = 'It’s 4:24 PM on Tuesday in Tokyo, six hours ahead of Istanbul.'
    const wait = (ms) => new Promise((resolve) => setTimeout(resolve, ms))
    const clock = (seconds) => `${Math.floor(seconds / 60)}:${String(seconds % 60).padStart(2, '0')}`
    const restWave = [0.3, 0.45, 0.62, 0.8, 0.94, 0.72, 0.96, 0.78, 0.6, 0.48, 0.36, 0.28]
    let voiceTimer = 0
    const levels = bars.map(() => 0.35)
    const voice = (on) => {
      clearInterval(voiceTimer)
      if (!on) {
        bars.forEach((bar) => bar.style.removeProperty('--v'))
        return
      }
      const shape = [0.45, 0.6, 0.75, 0.9, 1, 0.95, 1, 0.9, 0.8, 0.65, 0.55, 0.45]
      voiceTimer = setInterval(() => {
        bars.forEach((bar, index) => {
          const target = 0.32 + 0.48 * shape[index] * (0.72 + Math.random() * 0.28)
          levels[index] += (target - levels[index]) * 0.32
          bar.style.setProperty('--v', levels[index].toFixed(2))
        })
      }, 85)
    }
    const reset = () => {
      voice(false)
      bubble.clear()
      pill.className = 'pill'
      thinking.hidden = false
      stream.replaceChildren()
      actions.classList.remove('on')
      elapsed.textContent = '0:00'
      island.reset(answer)
      island.reset(compact)
    }
    if (still) {
      reset()
      thinking.hidden = true
      stream.textContent = reply
      actions.classList.add('on')
      island.reset(answer, true)
      pill.classList.add('on')
      bars.forEach((bar, index) => bar.style.setProperty('--v', restWave[index].toFixed(2)))
    } else {
      let visible = false
      let running = false
      let generation = 0
      const play = async () => {
        const id = ++generation
        running = true
        const alive = () => id === generation && visible && !document.hidden
        while (alive()) {
          reset()
          await wait(160)
          if (!alive()) break
          voice(true)
          pill.classList.add('on')
          for (const word of question.split(' ')) {
            bubble.add(word)
            await wait(120 + word.length * 20)
            if (!alive()) break
          }
          if (!alive()) break
          await wait(240)
          if (!alive()) break
          voice(false)
          bubble.end(pill)
          pill.classList.add('busy')
          await wait(440)
          if (!alive()) break
          pill.className = 'pill'
          island.show(answer)
          await wait(360)
          if (!alive()) break
          thinking.hidden = true
          for (const word of reply.split(' ')) {
            const span = document.createElement('span')
            span.textContent = `${word} `
            stream.append(span)
            await wait(45 + word.length * 7)
            if (!alive()) break
          }
          if (!alive()) break
          await wait(180)
          actions.classList.add('on')
          await wait(2600)
          if (!alive()) break
          island.morph(answer, compact)
          for (let seconds = 0; seconds <= 2; seconds += 1) {
            elapsed.textContent = clock(seconds)
            await wait(550)
            if (!alive()) break
          }
          if (!alive()) break
          await island.hide(compact)
          await wait(500)
        }
        running = false
        if (visible && !document.hidden && id === generation) play()
      }
      new IntersectionObserver(([entry]) => {
        visible = entry.isIntersecting
        if (visible && !running) play()
        else if (!visible) {
          generation += 1
          reset()
        }
      }).observe(stage)
      document.addEventListener('visibilitychange', () => {
        if (document.hidden) {
          generation += 1
          reset()
        } else if (visible && !running) play()
      })
    }
  }

  // FAQ opens with height and opacity, 280ms out and 180ms back.
  const faqEase = 'cubic-bezier(0.2, 0, 0, 1)'
  for (const details of document.querySelectorAll('.faq details')) {
    const summary = details.querySelector('summary')
    const panel = details.querySelector('.faq-panel')
    const inner = details.querySelector('.faq-panel-in')
    if (!summary || !panel || !inner) continue
    let running = null
    const clear = () => {
      if (running && running.playState !== 'finished') running.cancel()
      running = null
      panel.style.height = ''
      panel.style.opacity = ''
      panel.style.overflow = ''
      inner.getAnimations().forEach((animation) => animation.cancel())
      inner.style.transform = ''
      inner.style.filter = ''
    }
    const open = () => {
      clear()
      details.open = true
      details.classList.add('is-open')
      if (still) return
      panel.style.overflow = 'hidden'
      panel.style.height = '0px'
      panel.style.opacity = '0'
      const target = inner.offsetHeight
      running = panel.animate(
        [{ height: '0px', opacity: 0 }, { height: `${target}px`, opacity: 1 }],
        { duration: 280, easing: faqEase, fill: 'forwards' }
      )
      inner.animate(
        [
          { transform: 'translateY(-6px)', filter: 'blur(3px)' },
          { transform: 'translateY(0px)', filter: 'blur(0px)' }
        ],
        { duration: 280, easing: faqEase, fill: 'forwards' }
      )
      running.onfinish = () => clear()
    }
    const close = () => {
      details.classList.remove('is-open')
      if (still) {
        details.open = false
        clear()
        return
      }
      const height = panel.getBoundingClientRect().height
      clear()
      panel.style.overflow = 'hidden'
      running = panel.animate(
        [{ height: `${height}px`, opacity: 1 }, { height: '0px', opacity: 0 }],
        { duration: 180, easing: faqEase, fill: 'forwards' }
      )
      running.onfinish = () => {
        details.open = false
        clear()
      }
    }
    summary.addEventListener('click', (event) => {
      event.preventDefault()
      if (details.classList.contains('is-open')) close()
      else open()
    })
  }

  for (const rail of document.querySelectorAll('.rail')) {
    const links = [...rail.querySelectorAll('a[href^="#"]')]
    const sections = links.map((link) => document.getElementById(link.getAttribute('href').slice(1))).filter(Boolean)
    if (!sections.length) continue
    const mark = (id) => {
      for (const link of links) link.setAttribute('aria-current', link.getAttribute('href') === `#${id}` ? 'location' : 'false')
    }
    let frame = 0
    const spy = () => {
      frame = 0
      const atBottom = window.scrollY + window.innerHeight >= document.documentElement.scrollHeight - 24
      if (atBottom) {
        mark(sections[sections.length - 1].id)
        return
      }
      const line = window.innerHeight * 0.34
      let current = sections[0]
      for (const section of sections) {
        if (section.getBoundingClientRect().top <= line) current = section
      }
      mark(current.id)
    }
    const onScroll = () => {
      if (!frame) frame = requestAnimationFrame(spy)
    }
    spy()
    document.addEventListener('scroll', onScroll, { passive: true })
    window.addEventListener('resize', onScroll)
  }
})()
