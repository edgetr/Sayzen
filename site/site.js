// Shared by every page: appearance controls, scroll reveals, and the dictation cleanup sample.
;(() => {
  const root = document.documentElement
  const still = matchMedia('(prefers-reduced-motion: reduce)').matches
  const save = (key, value) => {
    try {
      localStorage.setItem(key, value)
    } catch {}
  }

  const sync = () => {
    for (const button of document.querySelectorAll('[data-set-accent]'))
      button.setAttribute('aria-pressed', String(button.dataset.setAccent === root.dataset.accent))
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
    const target = event.target instanceof Element ? event.target.closest('[data-set-accent], [data-set-theme], [data-toggle-theme]') : null
    if (!target) return
    if (target.dataset.setAccent) setAccent(target.dataset.setAccent)
    else if (target.dataset.setTheme) setTheme(target.dataset.setTheme)
    else setTheme(root.dataset.theme === 'dark' ? 'light' : 'dark')
  })
  new MutationObserver(sync).observe(root, { attributes: true, attributeFilter: ['data-theme'] })
  sync()

  const reveals = document.querySelectorAll('[data-reveal]')
  if (still || !('IntersectionObserver' in window)) reveals.forEach((element) => element.classList.add('in'))
  else {
    const observer = new IntersectionObserver(
      (entries) => {
        for (const entry of entries) {
          if (!entry.isIntersecting) continue
          entry.target.classList.add('in')
          observer.unobserve(entry.target)
        }
      },
      { rootMargin: '0px 0px -8% 0px', threshold: 0.12 }
    )
    reveals.forEach((element) => observer.observe(element))
  }

  // "You said" turns into "Sayzen wrote" on hover, focus or a tap.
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
      token.style.setProperty('--d', `${index * 35}ms`)
    })
    const measure = () =>
      tokens.forEach((token) => {
        token.style.setProperty('--a', `${token.firstChild.offsetWidth}px`)
        token.style.setProperty('--b', `${token.lastChild.offsetWidth}px`)
      })
    measure()
    document.fonts?.ready.then(measure)
    addEventListener('resize', measure)
    const set = (clean) => cleanup.classList.toggle('clean', clean)
    let pointer = 'mouse'
    cleanup.addEventListener('pointerdown', (event) => (pointer = event.pointerType))
    cleanup.addEventListener('pointerenter', (event) => event.pointerType === 'mouse' && set(true))
    cleanup.addEventListener('pointerleave', (event) => event.pointerType === 'mouse' && set(false))
    cleanup.addEventListener('click', () => pointer !== 'mouse' && set(!cleanup.classList.contains('clean')))
    cleanup.addEventListener('focus', () => set(true))
    cleanup.addEventListener('blur', () => set(false))
  }

  // The notch island and the live words, as they were on the homepage demo: the island grows out of
  // the notch, morphs from one shape to the next, and folds back. The words fold down into the pill.
  const ease = 'cubic-bezier(0.22, 0.8, 0.28, 1)'
  const shapeOf = (body) => [body.offsetWidth, body.offsetHeight, getComputedStyle(body).borderRadius]
  const notchOf = (element) => {
    const notch = element.parentElement.querySelector(':scope > .notch')
    if (notch) return [notch.offsetWidth, notch.offsetHeight, '0px 0px 12px 12px']
    const style = getComputedStyle(element)
    return [parseFloat(style.getPropertyValue('--notch-w')) || 168, parseFloat(style.getPropertyValue('--notch-h')) || 32, '0px 0px 12px 12px']
  }
  const frame = ([width, height, radius]) => ({ width: `${width}px`, height: `${height}px`, borderRadius: radius })
  const island = {
    show(element, from) {
      const body = element.querySelector('.island-body')
      body.getAnimations().forEach((animation) => animation.cancel())
      element.classList.remove('closing')
      element.classList.add('on')
      if (still) return
      body.animate([frame(from || notchOf(element)), frame(shapeOf(body))], { duration: 860, easing: ease })
    },
    hide(element) {
      if (!element.classList.contains('on')) return Promise.resolve()
      const body = element.querySelector('.island-body')
      if (still) return Promise.resolve(element.classList.remove('on'))
      element.classList.add('closing')
      const fold = body.animate([frame(shapeOf(body)), frame(notchOf(element))], { duration: 720, easing: 'cubic-bezier(0.4, 0, 0.2, 1)', fill: 'forwards' })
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
            { duration: 520, easing: 'cubic-bezier(0.22, 0.8, 0.28, 1)' }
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
            { duration: 860, easing: 'cubic-bezier(0.4, 0, 0.2, 1)' }
          )
          track.animate([{ opacity: 1, filter: 'blur(0)' }, { opacity: 0, filter: 'blur(6px)' }], { duration: 200, easing: 'ease-out', fill: 'forwards' })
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
    const bubble = liveWords(said, () => Math.min(440, stage.clientWidth * 0.92))
    const question = 'what time is it in Tokyo'
    const reply = 'It’s 4:24 PM on Tuesday in Tokyo, six hours ahead of Istanbul.'
    const wait = (ms) => new Promise((resolve) => setTimeout(resolve, ms))
    const clock = (seconds) => `${Math.floor(seconds / 60)}:${String(seconds % 60).padStart(2, '0')}`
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
          const target = 0.32 + 0.4 * shape[index] * (0.75 + Math.random() * 0.25)
          levels[index] += (target - levels[index]) * 0.28
          bar.style.setProperty('--v', levels[index].toFixed(2))
        })
      }, 90)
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
          await wait(500)
          if (!alive()) break
          voice(true)
          pill.classList.add('on')
          for (const word of question.split(' ')) {
            bubble.add(word)
            await wait(240 + word.length * 42)
            if (!alive()) break
          }
          if (!alive()) break
          await wait(700)
          if (!alive()) break
          voice(false)
          bubble.end(pill)
          pill.classList.add('busy')
          await wait(1100)
          if (!alive()) break
          pill.className = 'pill'
          island.show(answer)
          await wait(1500)
          if (!alive()) break
          thinking.hidden = true
          for (const word of reply.split(' ')) {
            const span = document.createElement('span')
            span.textContent = `${word} `
            stream.append(span)
            await wait(70 + word.length * 10)
            if (!alive()) break
          }
          if (!alive()) break
          await wait(300)
          actions.classList.add('on')
          await wait(1600)
          if (!alive()) break
          island.morph(answer, compact)
          for (let seconds = 0; seconds <= 2; seconds += 1) {
            elapsed.textContent = clock(seconds)
            await wait(700)
            if (!alive()) break
          }
          if (!alive()) break
          await island.hide(compact)
          await wait(700)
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

  // FAQ opens the way FitLink's does: height and opacity, 280ms out and 180ms back,
  // easing cubic-bezier(0.2, 0, 0, 1). The answer also rises 6px out of a 3px blur.
  // The plus turns 45 degrees. Reduced motion skips the animation.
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
