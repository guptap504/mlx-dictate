/* ==========================================================================
   MLX Dictate — Interactive macOS Tahoe HUD & Live Waveform Simulation
   Mirrors Overlay.swift + DictationModel.swift + AppDelegate.swift
   ========================================================================== */

(() => {
  'use strict';

  // Exact 16-bar profile from Sources/Dictate/Overlay.swift (LiveWaveform)
  const WAVEFORM_PROFILE = [
    0.35, 0.62, 0.46, 0.86, 0.58, 1.0, 0.7, 0.42,
    0.78, 0.5, 0.9, 0.6, 0.38, 0.72, 0.52, 0.82
  ];

  const SCENARIOS = [
    {
      id: 'review',
      appTitle: 'Cursor — WhisperSession.swift',
      contextBefore: '// PR #14 review comment — line 261',
      contextPrefix: '> ',
      utterance: [
        'Slicing directly from the lock-free mono ring buffer',
        'keeps the real-time audio tap completely free of actor hops,',
        'so live Whisper previews never drop a single sample.'
      ]
    },
    {
      id: 'swift',
      appTitle: 'Xcode — Overlay.swift',
      contextBefore: '/// Non-activating floating dictation panel',
      contextPrefix: '/// ',
      utterance: [
        'Because OverlayPanel returns false for canBecomeKey,',
        'your frontmost editor keeps keyboard focus the entire time —',
        'just press Command V when the checkmark appears.'
      ]
    },
    {
      id: 'terminal',
      appTitle: 'Ghostty — ~/Software/mlx-dictate',
      contextBefore: '$ git commit -m "',
      contextPrefix: '',
      contextSuffix: '"',
      utterance: [
        'feat: add one-click MLX Whisper GPU setup under ~/.mlx-dictate',
        'with static ffmpeg and automatic Hugging Face model caching'
      ]
    }
  ];

  // Elements
  const canvas = document.getElementById('hud-waveform');
  const hudEl = document.getElementById('dictate-hud');
  const hudStatusEl = document.getElementById('hud-status');
  const hudTimerEl = document.getElementById('hud-timer');
  const hudTranscriptEl = document.getElementById('hud-transcript');
  const hudCancelBtn = document.getElementById('hud-cancel-btn');
  const hudDoneBtn = document.getElementById('hud-done-btn');

  const statusItemBtn = document.getElementById('statusitem-btn');
  const statusItemLabel = document.getElementById('statusitem-label');
  const dropdownEl = document.getElementById('macos-dropdown');
  const menuToggleBtn = document.getElementById('menu-toggle-dictation');
  const menuCancelBtn = document.getElementById('menu-cancel-dictation');
  const menuEngineApple = document.getElementById('menu-engine-apple');
  const menuEngineMlx = document.getElementById('menu-engine-mlx');
  const checkApple = document.getElementById('check-apple');
  const checkMlx = document.getElementById('check-mlx');

  const menubarAppName = document.getElementById('menubar-app-name');
  const editorWindowTitle = document.getElementById('editor-window-title');
  const editorContextLine = document.getElementById('editor-context-line');
  const editorPrefixEl = document.getElementById('editor-prefix');
  const editorSuffixEl = document.getElementById('editor-suffix');
  const editorPastedTarget = document.getElementById('editor-pasted-target');
  const clipboardStatusEl = document.getElementById('clipboard-status');
  const pasteNowBtn = document.getElementById('paste-now-btn');
  const triggerChordBtn = document.getElementById('trigger-chord-btn');
  const micToggleBtn = document.getElementById('mic-toggle-btn');
  const clockEl = document.getElementById('menubar-clock');

  // Simulation state
  let currentScenario = SCENARIOS[0];
  let engine = 'appleSpeech'; // 'appleSpeech' | 'mlxWhisper'
  let phase = 'idle'; // 'idle' | 'listening' | 'finalizing' | 'pasted' | 'cancelled'
  let finalizedText = '';
  let volatileText = '';
  let clipboardText = '';
  let elapsedSeconds = 0;
  let audioLevel = 0;
  let targetSimLevel = 0;

  let wordTimer = null;
  let clockInterval = null;
  let settleTimeout = null;

  // Optional Real WebAudio Mic State
  let micActive = false;
  let audioCtx = null;
  let analyser = null;
  let micStream = null;
  let pcmBuffer = null;

  // Update macOS menu bar clock
  function updateClock() {
    if (!clockEl) return;
    const now = new Date();
    const days = ['Sun', 'Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat'];
    const hrs = now.getHours();
    const mins = String(now.getMinutes()).padStart(2, '0');
    const h12 = hrs % 12 || 12;
    const ampm = hrs >= 12 ? 'PM' : 'AM';
    clockEl.textContent = `${days[now.getDay()]} ${h12}:${mins} ${ampm}`;
  }
  updateClock();
  setInterval(updateClock, 15000);

  // Canvas LiveWaveform renderer (60fps smoothly damped)
  function renderWaveform(ts) {
    if (canvas) {
      const dpr = window.devicePixelRatio || 1;
      const cssW = 84;
      const cssH = 22;
      if (canvas.width !== Math.round(cssW * dpr)) {
        canvas.width = Math.round(cssW * dpr);
        canvas.height = Math.round(cssH * dpr);
      }
      const ctx = canvas.getContext('2d');
      ctx.save();
      ctx.scale(dpr, dpr);
      ctx.clearRect(0, 0, cssW, cssH);

      // Update audioLevel (real mic OR natural speech envelope)
      let rawNormalized = 0;
      if (micActive && analyser && pcmBuffer) {
        analyser.getFloatTimeDomainData(pcmBuffer);
        let sum = 0;
        for (let i = 0; i < pcmBuffer.length; i++) {
          sum += pcmBuffer[i] * pcmBuffer[i];
        }
        const rms = Math.sqrt(sum / pcmBuffer.length);
        const floor = 0.004;
        const ceiling = 0.085;
        rawNormalized = Math.min(Math.max((rms - floor) / (ceiling - floor), 0), 1);
      } else if (phase === 'listening') {
        const syllabic =
          0.42 +
          0.32 * Math.sin(ts * 0.0085) +
          0.22 * Math.sin(ts * 0.021 + 1.3) +
          0.12 * Math.cos(ts * 0.037);
        rawNormalized = Math.max(0.08, Math.min(1, syllabic * targetSimLevel));
      }

      // Exact smoothing constants from DictationModel.updateAudioLevel
      audioLevel = audioLevel * 0.62 + rawNormalized * 0.38;

      const count = WAVEFORM_PROFILE.length;
      const gap = 2;
      const barW = Math.max(1, (cssW - gap * (count - 1)) / count);
      const centerY = cssH / 2;
      const isActive = phase === 'listening' || micActive;

      for (let i = 0; i < count; i++) {
        const jitter = isActive ? 0.92 + 0.14 * Math.sin(ts * 0.013 + i * 0.9) : 1;
        const quiet = 0.2 + WAVEFORM_PROFILE[i] * 0.12;
        const voice = isActive ? audioLevel * WAVEFORM_PROFILE[i] * 1.15 * jitter : 0;
        const h = Math.min(cssH, Math.max(3, cssH * (quiet + voice)));
        const x = i * (barW + gap);
        const y = centerY - h / 2;
        const radius = barW / 2;

        ctx.fillStyle = i % 2 === 0
          ? `rgba(103, 232, 249, ${isActive ? 0.92 : 0.35})`
          : `rgba(110, 231, 183, ${isActive ? 0.92 : 0.35})`;

        ctx.beginPath();
        ctx.roundRect(x, y, barW, h, radius);
        ctx.fill();
      }
      ctx.restore();
    }
    requestAnimationFrame(renderWaveform);
  }
  requestAnimationFrame(renderWaveform);

  // Sync HUD & Menu Bar DOM
  function syncUI() {
    if (!hudEl) return;
    hudEl.dataset.phase = phase;

    if (phase === 'listening') {
      hudStatusEl.textContent = engine === 'mlxWhisper'
        ? 'Listening…  MLX Whisper live ring'
        : 'Listening…  speak naturally';
    } else if (phase === 'finalizing') {
      hudStatusEl.textContent = engine === 'mlxWhisper'
        ? 'Transcribing with MLX Whisper…'
        : 'Finishing transcription…';
    } else if (phase === 'pasted') {
      hudStatusEl.textContent = 'Copied ✓  — press ⌘V to paste';
    } else if (phase === 'cancelled') {
      hudStatusEl.textContent = 'Cancelled';
    } else {
      hudStatusEl.textContent = 'Press ⌃⌥D or click Start to dictate';
    }

    hudTimerEl.textContent = `${elapsedSeconds.toFixed(1)}s`;

    // Transcript rendering (finalized bold + volatile muted)
    hudTranscriptEl.innerHTML = '';
    if (!finalizedText && !volatileText) {
      const placeholder = document.createElement('span');
      placeholder.className = 'hud-placeholder';
      placeholder.textContent = phase === 'listening' ? 'Speak now…' : 'Ready — audio never leaves your Mac.';
      hudTranscriptEl.appendChild(placeholder);
    } else {
      if (finalizedText) {
        const fin = document.createElement('span');
        fin.className = 'hud-finalized';
        fin.textContent = finalizedText;
        hudTranscriptEl.appendChild(fin);
      }
      if (volatileText) {
        const vol = document.createElement('span');
        vol.className = 'hud-volatile';
        vol.textContent = (finalizedText ? ' ' : '') + volatileText;
        hudTranscriptEl.appendChild(vol);
      }
    }

    const isRec = phase === 'listening';
    hudCancelBtn.disabled = !isRec;
    hudDoneBtn.textContent = isRec ? 'Done' : 'Start ⌃⌥D';
    hudDoneBtn.disabled = phase === 'finalizing';

    // Menu bar button & dropdown state
    statusItemBtn.classList.toggle('recording', isRec);
    statusItemLabel.textContent = isRec ? 'Recording' : 'MLX Dictate';

    if (menuToggleBtn) {
      const labelSpan = menuToggleBtn.querySelector('.menu-toggle-text');
      if (labelSpan) {
        labelSpan.textContent = isRec ? 'Stop (copies to clipboard)' : 'Start Dictation';
      }
    }
    if (menuCancelBtn) {
      menuCancelBtn.disabled = !isRec;
    }
    if (checkApple && checkMlx) {
      checkApple.textContent = engine === 'appleSpeech' ? '✓' : '';
      checkMlx.textContent = engine === 'mlxWhisper' ? '✓' : '';
    }

    // Paste button availability
    if (pasteNowBtn) {
      pasteNowBtn.disabled = !clipboardText;
    }
  }

  function clearTimers() {
    if (wordTimer) {
      clearInterval(wordTimer);
      wordTimer = null;
    }
    if (clockInterval) {
      clearInterval(clockInterval);
      clockInterval = null;
    }
    if (settleTimeout) {
      clearTimeout(settleTimeout);
      settleTimeout = null;
    }
  }

  function startSimulation() {
    clearTimers();
    phase = 'listening';
    finalizedText = '';
    volatileText = '';
    elapsedSeconds = 0;
    targetSimLevel = 0.85;
    syncUI();

    // Tokenize scenario phrases so words stream progressively and lock per clause
    const clauses = currentScenario.utterance;
    const steps = [];
    clauses.forEach((clause) => {
      const words = clause.split(' ');
      for (let i = 1; i <= words.length; i++) {
        steps.push({
          partial: words.slice(0, i).join(' '),
          isClauseEnd: i === words.length
        });
      }
    });

    let idx = 0;
    clockInterval = setInterval(() => {
      if (phase === 'listening') {
        elapsedSeconds += 0.25;
        hudTimerEl.textContent = `${elapsedSeconds.toFixed(1)}s`;
      }
    }, 250);

    wordTimer = setInterval(() => {
      if (idx >= steps.length) {
        finishSimulation(true);
        return;
      }
      const step = steps[idx++];
      // Modulate simulated voice energy naturally between words/clauses
      targetSimLevel = step.isClauseEnd ? 0.28 : 0.65 + Math.random() * 0.35;

      if (step.isClauseEnd) {
        finalizedText = finalizedText
          ? `${finalizedText} ${step.partial}`
          : step.partial;
        volatileText = '';
      } else {
        volatileText = step.partial;
      }
      syncUI();
    }, 155);
  }

  function finishSimulation(commit) {
    clearTimers();
    targetSimLevel = 0;

    if (!commit) {
      phase = 'cancelled';
      volatileText = '';
      syncUI();
      settleTimeout = setTimeout(() => {
        phase = 'idle';
        finalizedText = '';
        syncUI();
      }, 1200);
      return;
    }

    // Merge any remaining volatile words, or complete full utterance if stopped early
    const fullUtterance = currentScenario.utterance.join(' ');
    const captured = [finalizedText, volatileText].filter(Boolean).join(' ').trim() || fullUtterance;

    phase = 'finalizing';
    syncUI();

    const delay = engine === 'mlxWhisper' ? 480 : 220;
    settleTimeout = setTimeout(() => {
      finalizedText = captured;
      volatileText = '';
      clipboardText = captured;
      phase = 'pasted';
      if (clipboardStatusEl) {
        clipboardStatusEl.textContent = 'NSPasteboard ready — press ⌘V or click Paste';
      }
      syncUI();
    }, delay);
  }

  function toggleSimulation() {
    flashKeycaps(['key-ctrl', 'key-opt', 'key-d']);
    if (phase === 'listening') {
      finishSimulation(true);
    } else if (phase !== 'finalizing') {
      startSimulation();
    }
  }

  function pasteIntoEditor() {
    if (!clipboardText || !editorPastedTarget) return;
    flashKeycaps(['key-cmd', 'key-v']);
    editorPastedTarget.textContent = clipboardText;
    editorPastedTarget.classList.remove('flash');
    void editorPastedTarget.offsetWidth;
    editorPastedTarget.classList.add('flash');
    if (clipboardStatusEl) {
      clipboardStatusEl.textContent = 'Pasted into focused editor ✓ (zero Accessibility permission)';
    }
  }

  function loadScenario(id, autoStart = true) {
    const found = SCENARIOS.find((s) => s.id === id);
    if (!found) return;
    currentScenario = found;

    const appShort = found.appTitle.split(' — ')[0];
    if (menubarAppName) menubarAppName.textContent = appShort;
    if (editorWindowTitle) editorWindowTitle.textContent = found.appTitle;
    if (editorContextLine) editorContextLine.textContent = found.contextBefore;
    if (editorPrefixEl) editorPrefixEl.textContent = found.contextPrefix || '';
    if (editorSuffixEl) editorSuffixEl.textContent = found.contextSuffix || '';
    if (editorPastedTarget) editorPastedTarget.textContent = '';
    clipboardText = '';
    if (clipboardStatusEl) {
      clipboardStatusEl.textContent = 'Frontmost window stays focused while HUD floats';
    }

    document.querySelectorAll('[data-scenario]').forEach((btn) => {
      btn.classList.toggle('active', btn.dataset.scenario === id);
    });

    if (autoStart) {
      startSimulation();
    } else {
      syncUI();
    }
  }

  function flashKeycaps(ids) {
    ids.forEach((id) => {
      const el = document.getElementById(id);
      if (!el) return;
      el.classList.add('pressed');
      setTimeout(() => el.classList.remove('pressed'), 220);
    });
  }

  // Optional Real Microphone Toggle (100% browser-local WebAudio RMS)
  async function toggleRealMic() {
    if (micActive) {
      micActive = false;
      if (micStream) {
        micStream.getTracks().forEach((t) => t.stop());
        micStream = null;
      }
      if (audioCtx) {
        audioCtx.close().catch(() => {});
        audioCtx = null;
      }
      micToggleBtn.classList.remove('live');
      micToggleBtn.textContent = '◉ Test Live Mic Waveform';
      return;
    }

    if (!navigator.mediaDevices || !navigator.mediaDevices.getUserMedia) {
      micToggleBtn.textContent = 'Mic unavailable in browser';
      return;
    }

    try {
      micStream = await navigator.mediaDevices.getUserMedia({ audio: true });
      const AudioContextCtor = window.AudioContext || window.webkitAudioContext;
      audioCtx = new AudioContextCtor();
      const source = audioCtx.createMediaStreamSource(micStream);
      analyser = audioCtx.createAnalyser();
      analyser.fftSize = 512;
      pcmBuffer = new Float32Array(analyser.fftSize);
      source.connect(analyser);
      micActive = true;
      micToggleBtn.classList.add('live');
      micToggleBtn.textContent = '■ Stop Live Mic';
      if (phase !== 'listening') {
        startSimulation();
      }
    } catch {
      micToggleBtn.textContent = 'Mic permission declined';
      setTimeout(() => {
        if (!micActive) micToggleBtn.textContent = '◉ Test Live Mic Waveform';
      }, 2200);
    }
  }

  // Wire up HUD & Menu Bar Events
  if (hudDoneBtn) hudDoneBtn.addEventListener('click', toggleSimulation);
  if (hudCancelBtn) hudCancelBtn.addEventListener('click', () => finishSimulation(false));
  if (triggerChordBtn) triggerChordBtn.addEventListener('click', toggleSimulation);
  if (pasteNowBtn) pasteNowBtn.addEventListener('click', pasteIntoEditor);
  if (micToggleBtn) micToggleBtn.addEventListener('click', toggleRealMic);

  // Menu bar dropdown open/close
  if (statusItemBtn && dropdownEl) {
    statusItemBtn.addEventListener('click', (e) => {
      e.stopPropagation();
      const isHidden = dropdownEl.hasAttribute('hidden');
      if (isHidden) {
        dropdownEl.removeAttribute('hidden');
        statusItemBtn.setAttribute('aria-expanded', 'true');
      } else {
        dropdownEl.setAttribute('hidden', '');
        statusItemBtn.setAttribute('aria-expanded', 'false');
      }
    });

    document.addEventListener('click', (e) => {
      if (!dropdownEl.contains(e.target) && e.target !== statusItemBtn) {
        dropdownEl.setAttribute('hidden', '');
        statusItemBtn.setAttribute('aria-expanded', 'false');
      }
    });
  }

  if (menuToggleBtn) {
    menuToggleBtn.addEventListener('click', () => {
      dropdownEl.setAttribute('hidden', '');
      statusItemBtn.setAttribute('aria-expanded', 'false');
      toggleSimulation();
    });
  }

  if (menuCancelBtn) {
    menuCancelBtn.addEventListener('click', () => {
      dropdownEl.setAttribute('hidden', '');
      statusItemBtn.setAttribute('aria-expanded', 'false');
      finishSimulation(false);
    });
  }

  if (menuEngineApple) {
    menuEngineApple.addEventListener('click', () => {
      engine = 'appleSpeech';
      dropdownEl.setAttribute('hidden', '');
      statusItemBtn.setAttribute('aria-expanded', 'false');
      startSimulation();
    });
  }

  if (menuEngineMlx) {
    menuEngineMlx.addEventListener('click', () => {
      engine = 'mlxWhisper';
      dropdownEl.setAttribute('hidden', '');
      statusItemBtn.setAttribute('aria-expanded', 'false');
      startSimulation();
    });
  }

  // Scenario Switcher Pills
  document.querySelectorAll('[data-scenario]').forEach((btn) => {
    btn.addEventListener('click', () => loadScenario(btn.dataset.scenario, true));
  });

  // Real Keyboard Shortcuts on the Page:
  // Ctrl+Alt+D => Toggle Dictation, Ctrl+Alt+X or Esc => Cancel, Cmd/Ctrl+V => Paste into Stage Editor
  document.addEventListener('keydown', (e) => {
    if (e.ctrlKey && e.altKey && e.code === 'KeyD') {
      e.preventDefault();
      toggleSimulation();
    } else if ((e.ctrlKey && e.altKey && e.code === 'KeyX') || (e.key === 'Escape' && phase === 'listening')) {
      e.preventDefault();
      finishSimulation(false);
    } else if ((e.metaKey || e.ctrlKey) && e.code === 'KeyV' && clipboardText) {
      const tag = document.activeElement ? document.activeElement.tagName : '';
      if (tag !== 'INPUT' && tag !== 'TEXTAREA') {
        e.preventDefault();
        pasteIntoEditor();
      }
    }
  });

  // Interactive SetupProgressWindow "Details ▸" Disclosure in MLX Whisper Card
  const detailsBtn = document.getElementById('details-disclosure-btn');
  const setupLog = document.getElementById('setup-hud-log');
  if (detailsBtn && setupLog) {
    detailsBtn.addEventListener('click', () => {
      const expanded = !setupLog.hasAttribute('hidden');
      if (expanded) {
        setupLog.setAttribute('hidden', '');
        detailsBtn.textContent = 'Details ▸';
        detailsBtn.setAttribute('aria-expanded', 'false');
      } else {
        setupLog.removeAttribute('hidden');
        detailsBtn.textContent = 'Details ▾';
        detailsBtn.setAttribute('aria-expanded', 'true');
      }
    });
  }

  // Copy Build Commands Button
  const copyBuildBtn = document.getElementById('copy-build-btn');
  if (copyBuildBtn) {
    copyBuildBtn.addEventListener('click', async () => {
      const cmds = [
        'git clone https://github.com/guptap504/mlx-dictate.git',
        'cd mlx-dictate',
        './scripts/build.sh --run'
      ].join('\n');
      try {
        await navigator.clipboard.writeText(cmds);
        const prev = copyBuildBtn.textContent;
        copyBuildBtn.textContent = 'Copied ✓';
        setTimeout(() => {
          copyBuildBtn.textContent = prev;
        }, 1800);
      } catch {
        copyBuildBtn.textContent = 'Select below';
      }
    });
  }

  // Scroll Reveal Observer
  const revealEls = document.querySelectorAll('.reveal');
  if ('IntersectionObserver' in window) {
    const io = new IntersectionObserver(
      (entries) => {
        entries.forEach((entry) => {
          if (entry.isIntersecting) {
            entry.target.classList.add('is-visible');
            io.unobserve(entry.target);
          }
        });
      },
      { threshold: 0.12 }
    );
    revealEls.forEach((el) => io.observe(el));
  } else {
    revealEls.forEach((el) => el.classList.add('is-visible'));
  }

  // Initialize stage and auto-run first demo after a short beat
  loadScenario('review', false);
  const prefersReduced = window.matchMedia && window.matchMedia('(prefers-reduced-motion: reduce)').matches;
  if (!prefersReduced) {
    setTimeout(() => {
      startSimulation();
    }, 650);
  } else {
    finalizedText = currentScenario.utterance.join(' ');
    clipboardText = finalizedText;
    phase = 'pasted';
    syncUI();
  }
})();
