function showStudioSplash({ image, accent, started, workspace }) {
  if (window !== window.top || document.getElementById('studio-startup')) return

  const host = document.createElement('div')
  host.id = 'studio-startup'
  const shadow = host.attachShadow({mode: 'open'})
  shadow.innerHTML = `
  <style>
    :host {
      all: initial; position: fixed; inset: 0; z-index: 2147483647;
      background: radial-gradient(ellipse at 78% 28%,#ab6683,transparent 44%), radial-gradient(ellipse at 30% 15%,#624d86,transparent 60%), #211420; color: #fff5fa; overflow: hidden;
      font: 16px "Microsoft YaHei UI","Segoe UI",sans-serif;
      user-select: none; transition: opacity .38s ease;
    }
    * { box-sizing: border-box }
    .art, .shade, .petals { position: absolute; inset: 0; pointer-events: none }
    .art { background: center 30% / cover no-repeat }
    .art:not([style])::after {
      content: ""; position:absolute; top:10%; right:14%;
      width: min(33vw,48vh); aspect-ratio:1; border-radius:50%;
      background:linear-gradient(160deg,#fff4d7,#ffc4d544);
      box-shadow:0 0 90px #ffd8da55,0 0 0 12px #ffdfed10,0 0 0 13px #ffdfed33;
    }
    .shade {
      background: linear-gradient(0deg, #110918f5, #190b1fc9 15%, #190b1f00 58%),
                  linear-gradient(55deg, #20122ad9, transparent 52%);
    }
    .petals i {
      position: absolute; width: 11px; height: 6px; opacity: 0;
      border-radius: 100% 8% 100% 20%; background: #ffd2e2;
      box-shadow: 0 0 10px #ff91b995; animation: fall linear infinite;
    }
    @keyframes fall {
      0% { transform: translate(0,-4vh) rotate(0); opacity: 0 }
      18%,75% { opacity: .84 }
      52% { transform: translate(-14vw,44vh) rotate(265deg) rotateX(55deg) }
      100% { transform: translate(-19vw,95vh) rotate(560deg); opacity: 0 }
    }
    main { position: absolute; bottom: 6.8vh; left: 6vw; right: 6vw; }
    h1 {
      display: inline-block; margin: 0 0 2.7vh; position: relative;
      font: 700 clamp(48px,5.3vw,90px)/1.05 "Segoe UI",sans-serif;
      letter-spacing: -.055em; text-shadow: 0 3px 26px #210f26aa;
    }
    em { color: #ffd2e6; font: italic 1.14em Georgia,serif; letter-spacing: -.065em }
    h1::after { content: "✦"; position: absolute; font-size: .38em; top: 0; right: -1em; color: var(--accent) }
    section {
      background: linear-gradient(110deg, #301c32bb, #180f1eb0);
      border: 1px solid #ffdaeb42; border-radius: 22px;
      backdrop-filter: blur(21px); box-shadow: 0 14px 40px #0a030c38;
      padding: clamp(22px,2vw,34px) clamp(26px,2.5vw,44px);
    }
    header, .clock { display: flex; align-items: center; gap: 14px }
    strong { font-size: clamp(18px,1.55vw,26px); font-weight: 600; letter-spacing: .04em }
    .light { width: 9px; height: 9px; background: var(--accent); border-radius: 50%;
             box-shadow: 0 0 15px var(--accent); animation: breathe 1.8s ease-in-out infinite alternate }
    @keyframes breathe { to { opacity: .48 } }
    .clock { margin-left: auto; color: #f0d4e5; font-size: 14px; gap: 10px }
    time { font: 20px Consolas,monospace; color: white }
    #detail { color: #e0c6d8; font-size: 14px; margin: 8px 0 0 23px; min-height: 21px }
    ol { display: flex; gap: 9px; margin: 24px 0 0; padding: 0; list-style: none }
    li { flex: 1; color: #c5afc2; font-size: 14px; letter-spacing: .045em }
    li::before { content: ""; display: block; height: 4px; margin-bottom: 11px;
                 border-radius: 3px; background: #ffdaed29 }
    .done { color: #fce9f4 }
    .done::before { background: var(--accent) }
    .active { color: #ffd6e8; font-weight: 600 }
    .active::before {
      background: linear-gradient(95deg, var(--accent) 15%, #fff3f8 50%, var(--accent) 85%);
      background-size: 250% 100%; animation: sweep 2s linear infinite;
      box-shadow: 0 0 12px #ff87ba80;
    }
    @keyframes sweep { to { background-position: -166.667% 0 } }
    button { border: 1px solid #ffcbe06b; color: #fff; background: #ffffff12;
             font: inherit; font-size: 14px; border-radius: 10px; padding: 7px 15px; cursor: pointer }
    button:hover { background: #ffffff28 }
    [hidden] { display:none }
    .failed .active::before, .failed .light { animation: none; background: #ff936e }
    @media (prefers-reduced-motion:reduce) {
      .petals {display:none} .light,.active::before {animation:none} :host {transition:none}
    }
  </style>
  <div class="art"></div><div class="shade"></div><div class="petals"></div>
  <main>
    <h1>Sakura <em>Studio</em></h1>
    <section>
      <header>
        <span class="light"></span><strong role="status"></strong>
        <button hidden>查看日志</button>
        <div class="clock">已用时 <time></time></div>
      </header>
      <div id="detail"></div>
      <ol><li>启动检查</li><li>推理环境</li><li>自定义节点</li><li>本地服务</li><li>工作流</li></ol>
    </section>
  </main>`
  const find = selector => shadow.querySelector(selector)
  host.style.setProperty('--accent', accent)
  if (image) find('.art').style.backgroundImage = 'url("' + image + '")'
  for (let i = 0; i < 18; i++) {
    const petal = document.createElement('i')
    petal.style.left = (i * 37 % 120) + '%'
    petal.style.animationDuration = (9 + i % 7) + 's'
    petal.style.animationDelay = -i * 3.7 + 's'
    find('.petals').append(petal)
  }

  const tick = () => {
    const elapsed = Math.max(0, Math.floor((Date.now() - started) / 1000))
    const pad = value => String(value).padStart(2,'0')
    find('time').textContent = pad(Math.floor(elapsed / 60)) + ':' + pad(elapsed % 60)
  }
  tick()
  const clock = setInterval(tick, 1000)
  const update = (stage, title, detail, failed = false, clientError = false) => {
    find('strong').textContent = title
    find('#detail').textContent = detail
    shadow.querySelectorAll('li').forEach((item,index) => {
      item.className = index < stage ? 'done' : index === stage ? 'active' : ''
      item.setAttribute('aria-current', index === stage ? 'step' : 'false')
    })
    find('section').classList.toggle('failed',failed)
    find('button').hidden = !failed && stage === 4
    find('button').onclick = () => window.pywebview?.api?.open_log_file(clientError)
    if (failed) clearInterval(clock)
  }
  document.documentElement.append(host)
  if (!workspace) {
    update(0, '正在初始化', '检查本地 ComfyUI 服务')
    find('button').hidden = true
    window.studioProgress = update
    return
  }

  update(4, '正在打开工作流', '加载界面与扩展')
  const finish = () => {
    clearInterval(clock)
    clearTimeout(limit)
    observer.disconnect()
    host.style.pointerEvents = 'none'
    host.style.opacity = '0'
    setTimeout(() => host.remove(), 400)
  }
  const observer = new MutationObserver(() => {
    const loader = document.getElementById('splash-loader')
    if (!loader || document.querySelector('[role="dialog"],dialog[open]')) finish()
  })
  // Let the original UI handle errors or a frontend with a different loader.
  const limit = setTimeout(finish, 30000)
  document.addEventListener('DOMContentLoaded', () => {
    if (!document.getElementById('splash-loader')) finish()
    else observer.observe(document.body, {childList:true, subtree:true})
  }, {once:true})
}
