const $ = selector => document.querySelector(selector)
const menu = $('#toggle')
function showMenu(open) {
  menu.setAttribute('aria-expanded', String(open))
  $('header').classList.toggle('open', open)
}
menu.addEventListener('click', () => showMenu(menu.getAttribute('aria-expanded') !== 'true'))
$('header').addEventListener('keydown', e => {
  if (menu.getAttribute('aria-expanded') !== 'true' || e.altKey || e.ctrlKey || e.metaKey) return
  const links = [...document.querySelectorAll('#menu a')]
  const index = links.indexOf(e.target)
  if (e.target !== menu && index < 0) return
  // WebKit can skip links in the Tab order. Keep the open menu reachable there too.
  if (e.key === 'ArrowDown' || (e.target === menu && e.key === 'Tab' && !e.shiftKey)) {
    e.preventDefault()
    links[(index + 1) % links.length].focus()
  } else if (e.key === 'ArrowUp') {
    e.preventDefault()
    links[index > 0 ? index - 1 : links.length - 1].focus()
  }
})
document.addEventListener('click', e => {
  if (!menu.contains(e.target)) showMenu(false)
})
document.addEventListener('keydown', e => {
  if (e.key === 'Escape' && menu.getAttribute('aria-expanded') === 'true') {
    showMenu(false)
    menu.focus()
  }
})
$('header').addEventListener('focusout', e => {
  if (!$('header').contains(e.relatedTarget)) showMenu(false)
})

$('header').classList.add('menu-ready')

if ($('.sample')) {
  const samples = [
    ['Messages', 'running um five minutes late grab us a table outside', 'Running five minutes late. Grab us a table outside?', 4],
    ['Mail', 'hi Selin um let’s move the review to three I’ll send the updated deck before lunch', 'Hi Selin, let’s move the review to 3. I’ll send the updated deck before lunch.', 7],
    ['Notes', 'landing page note um shorter sentences real examples less explaining', 'Landing page note — shorter sentences, real examples, less explaining.', 6]
  ]
  const reduced = matchMedia('(prefers-reduced-motion: reduce)')
  const chimes = ['start','stop'].map(name => new Audio('assets/recording-' + name + '.wav'))
  const chime = i => {
    chimes[i].currentTime = 0
    chimes[i].volume = .3
    chimes[i].play().catch(() => {})
  }
  for (const h of [5,8,15,10,18,24,14,9,5,13,21,31,23,10,17,26,15,8,5,8,12,16,21,14,8,5]) {
    const bar = document.createElement('i')
    bar.style.setProperty('--h', h + 'px')
    bar.style.setProperty('--d', -Math.random() + 's')
    $('.wave').append(bar)
  }
  const demo = $('#demo')
  const voice = $('.voice')
  let current = 0, timer
  function setPlaying(playing) {
    $('.sample').classList.toggle('playing', playing)
    $('#demo use').setAttribute('href', playing ? '#pause' : '#play')
    $('#demo span').textContent = playing ? 'End demo' : 'Play demo'
  }
  function setTime(seconds) {
    const label = '0:0' + seconds
    $('.timer').textContent = label
    voice.setAttribute('aria-label', (timer ? 'Finish' : 'Play') + ' dictation example, ' + label)
  }
  function showResult() {
    clearInterval(timer)
    timer = null
    setPlaying(false)
    $('#phrase').textContent = samples[current][2]
    $('#announcement').textContent = samples[current][0] + '. ' + samples[current][2]
    setTime(samples[current][3])
  }
  function play() {
    if (timer) {
      showResult()
      chime(1)
      return
    }
    const words = samples[current][1].split(' ')
    const began = performance.now()
    const duration = samples[current][3] * 1000
    setPlaying(true)
    chime(0)
    function update() {
      const elapsed = performance.now() - began
      const count = reduced.matches ? words.length : 1 + Math.floor(elapsed * words.length / (duration - 600))
      $('#phrase').textContent = words.slice(0, count).join(' ')
      setTime(Math.floor(elapsed / 1000))
      if (elapsed >= duration) {
        showResult()
        if (!document.hidden) chime(1)
      }
    }
    timer = setInterval(update, 100)
    update()
  }
  function switchApp(direction) {
    const resume = Boolean(timer)
    current = (current + direction + samples.length) % samples.length
    $('.app span').textContent = samples[current][0]
    $('.app-icon').className = 'app-icon ' + samples[current][0].toLowerCase()
    showResult()
    if (resume) play()
  }
  $('#prev').onclick = () => switchApp(-1)
  $('#forward').onclick = () => switchApp(1)
  demo.onclick = voice.onclick = play
  const examples = {
    dictate: {
      title: 'Dictation', options: ['Polished','Casual','Lowercase'],
      content: i => '<small>You said</small><p class="heard">“oh um the boat leaves at six I’ll bring the tickets”</p><small>Sayzen types</small><p>' + ['Oh, the boat leaves at six. I’ll bring the tickets.', 'Oh, the boat leaves at six. I’ll bring the tickets', 'oh the boat leaves at six i’ll bring the tickets'][i] + '</p>'
    },
    assistant: {
      title: 'Assistant', options: ['Calendar','Reminders','Mail'],
      content: i => '<p>“' + ['Did anything move on my afternoon calendar?', 'Remind me to buy ferry tickets after lunch.', 'Did the crew confirm the departure time?'][i] + '”</p><p class="response">' + ['Design review moved to 3 pm with Selin. Your 4:30 slot is open now.', 'I’ll remind you to buy ferry tickets at 2 pm today.', 'Yes. The captain confirmed a 6 pm departure from Pier 4.'][i] + '</p>'
    },
    notes: {
      title: 'Meeting notes', options: ['Summary','Next steps','Transcript'],
      content: i => '<h3>Photo shoot by the lake</h3><small>Studio call</small><p>' + ['We picked the east shore for the morning light. Everyone will take the last ferry home.', '• Book the 6 pm ferry.\n• Pack two camera batteries.\n• Check the weather on Friday.', 'You  “Can we get the sunrise from there?”\nThem  “Yes, the east shore has the best light.”'][i] + '</p>'
    },
    agents: {
      title: 'Annotate', options: ['Mark up','Review brief'],
      content: i => i ? '<h3>Brief for Codex</h3><p class="response">Move the booking button above the photo gallery so it’s visible when the page opens.</p>' : '<h3>Sunrise ferry</h3><div class="selection">Book a spot ↗</div><p class="response">“Let’s move this above the photos so people see it right away.”</p>'
    }
  }
  function render(mode, selected = 0) {
    const example = examples[mode]
    $('.window').innerHTML = '<div class="win-head">' + example.title + '</div>' + example.content(selected)
    $('.desktop-actions').replaceChildren(...example.options.map((option, i) => {
      const button = document.createElement('button')
      button.textContent = option
      button.setAttribute('aria-pressed', String(i === selected))
      button.onclick = () => {
        render(mode, i)
        $('.desktop-actions').children[i].focus({preventScroll:true})
      }
      return button
    }))
  }
  const choices = [...document.querySelectorAll('.choices h3')].map(heading => {
    const button = document.createElement('button')
    button.dataset.mode = heading.dataset.mode
    button.setAttribute('aria-expanded', String(button.dataset.mode === 'dictate'))
    button.setAttribute('aria-controls', 'specimen')
    button.append(...heading.childNodes)
    heading.replaceWith(button)
    return button
  })
  for (const choice of choices) {
    choice.onclick = () => {
      for (const item of choices) item.setAttribute('aria-expanded', String(item === choice))
      render(choice.dataset.mode)
    }
  }
  render('dictate')
  document.body.classList.add('examples-ready')
}
