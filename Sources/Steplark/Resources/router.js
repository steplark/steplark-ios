// Steplark WebView runtime. Hand-written, no build step.
//
// Native owns loading state — a ShimmerView sits behind a transparent
// WebView until this JS posts `ready`, which only fires once there's
// something visually finished to show (mounted Router + fonts loaded,
// or rendered retry UI).
//
// Bridge events: ping, ready, open, screen_view, advance, back,
// complete, retry, purchase, restore, haptic, action.

(function () {
  'use strict';

  // ── Bridge ─────────────────────────────────────────────────────────

  // post() sends one event; postBatch() sends several in one postMessage
  // (used for the advance/screen_view pair to halve the IPC).

  const bridge = window.webkit?.messageHandlers?.steplarkBridge;
  const toEvent = (e) => ({
    eventName: e.eventName,
    value: e.value == null ? null : String(e.value),
    ...(e.extra || {}),
  });
  const postBatch = (events) => {
    if (!bridge || !events || !events.length) return;
    bridge.postMessage(JSON.stringify({ version: 1, payload: { events: events.map(toEvent) } }));
  };
  const post = (eventName, value, extra) => postBatch([{ eventName, value, extra }]);

  // ── Stylesheet ─────────────────────────────────────────────────────
  //
  // Positions layers and the error screen; the slide itself is WAAPI
  // keyframes applied per layer below.

  const style = document.createElement('style');
  style.textContent = `
    :root { color-scheme: light dark; --sl-bg: #FAFAFA; }
    @media (prefers-color-scheme: dark) { :root { --sl-bg: #000; } }
    html, body { margin:0; padding:0; height:100%; width:100%; overflow:hidden; background:transparent; }
    body { -webkit-font-smoothing: antialiased; -webkit-user-select: none; user-select: none; -webkit-touch-callout: none; -webkit-tap-highlight-color: transparent; touch-action: manipulation; }
    * { -webkit-tap-highlight-color: transparent; }
    button, a, [role="button"] { outline: none; -webkit-appearance: none; appearance: none; }
    button:focus, button:focus-visible, a:focus, a:focus-visible, [role="button"]:focus, [role="button"]:focus-visible { outline: none; }
    #root { position:relative; width:100%; height:100%; overflow:hidden; background: var(--sl-bg); }

    /* GPU-promoted up front (translate3d + backface-visibility) so WebKit
       has the compositing texture ready before the slide starts. */
    .sl-layer {
      position:absolute; inset:0;
      background: var(--sl-bg);
      will-change: transform, opacity;
      -webkit-backface-visibility: hidden; backface-visibility: hidden;
      transform: translate3d(0,0,0);
    }
    /* The elevated card rounds its leading edge to match the device corner
       (--sl-corner-radius from Swift). Gated to :not([data-animating]) so
       the rounded clip doesn't re-raster every frame mid-slide; the card is
       square for the ~450ms of motion, then clips once at rest. */
    .sl-layer[data-elevated="true"]:not([data-animating]) {
      border-radius: var(--sl-corner-radius, 0); overflow: hidden;
    }

    /* Dim scrim on the under card. Animating opacity over #000 (0.1 ==
       brightness 0.9) is compositor-only, unlike filter:brightness. */
    .sl-dim { position:absolute; inset:0; background:#000; opacity:0; pointer-events:none; will-change:opacity; }

    /* Leading-edge shadow on the elevated card: a static gradient whose
       opacity animates 1→0, so it's never re-blurred. */
    .sl-edge-shadow { position:absolute; top:0; bottom:0; left:-12px; width:12px; pointer-events:none;
      background: linear-gradient(to right, rgba(0,0,0,0), rgba(0,0,0,0.15)); will-change:opacity; }

    .sl-error { width:100%; height:100%; display:flex; flex-direction:column; align-items:center; justify-content:center; padding:24px; box-sizing:border-box; font-family:-apple-system,BlinkMacSystemFont,sans-serif; background: var(--sl-bg); }
    .sl-error-msg { color:#6b7280; font-size:14px; margin-bottom:24px; text-align:center; max-width:280px; }
    .sl-retry { padding:12px 24px; font-size:16px; font-weight:600; background:#111827; color:#fff; border:none; border-radius:8px; cursor:pointer; }
    .sl-retry:disabled { opacity:0.5; cursor:default; }
  `;
  document.head.appendChild(style);

  // ── Screen registry + inputs ───────────────────────────────────────

  let screens = {};
  let inputsByScreen = {};
  let errors = {};
  let edges = [];
  let products = {};
  let currentInputs = {};

  const read = (name, expected, fallback) => {
    const v = currentInputs[name];
    return typeof v === expected ? v : fallback;
  };

  const findNextEdge = (currentId, value) => {
    const candidates = edges.filter(e => e.source === currentId);
    if (typeof value === 'string') {
      const match = candidates.find(e => e.condition === value);
      if (match) return match;
    }
    return candidates.find(e => !e.condition) || null;
  };

  // ── Animation recipe ───────────────────────────────────────────────
  //
  // A UINavigationController-style push: 450ms, 30% parallax, a dim scrim
  // on the under card and a leading-edge shadow on the top one. Only
  // transform and opacity animate, so it stays on the compositor.

  const SLIDE = {
    duration: 450, delay: 0,
    easing: 'cubic-bezier(0.65, 0, 0.35, 1)',
    fill: 'both',
  };
  const DIM_MAX = 0.1; // == brightness(0.9)

  // Slide transform keyframes for one layer.
  // role: 'incoming' | 'outgoing', direction: 'forward' | 'back'.
  const keyframesFor = (role, direction) => {
    if (direction === 'forward') return role === 'outgoing'
      ? { keyframes: [{ transform: 'translate3d(0,0,0)' },    { transform: 'translate3d(-30%,0,0)' }], options: SLIDE }
      : { keyframes: [{ transform: 'translate3d(100%,0,0)' }, { transform: 'translate3d(0,0,0)' }],    options: SLIDE };
    return role === 'outgoing'
      ? { keyframes: [{ transform: 'translate3d(0,0,0)' },     { transform: 'translate3d(100%,0,0)' }], options: SLIDE }
      : { keyframes: [{ transform: 'translate3d(-30%,0,0)' },  { transform: 'translate3d(0,0,0)' }],    options: SLIDE };
  };

  // Scrim opacity for the under card: dims in on forward, out on back.
  // null when this layer shows no dim.
  const dimKeyframesFor = (role, direction, animation) => {
    if (animation !== 'slide') return null;
    if (direction === 'forward' && role === 'outgoing') return [{ opacity: 0 }, { opacity: DIM_MAX }];
    if (direction === 'back'    && role === 'incoming') return [{ opacity: DIM_MAX }, { opacity: 0 }];
    return null;
  };

  // The top card: incoming on a forward push, outgoing on a back pop.
  // It carries the corner radius and leading-edge shadow.
  const isElevated = (role, direction, animation) =>
    animation === 'slide' && (
      (role === 'incoming' && direction === 'forward') ||
      (role === 'outgoing' && direction === 'back')
    );

  const zIndexFor = (role, direction, animation) => {
    if (animation !== 'slide') return role === 'incoming' ? 2 : 1;
    return (role === 'incoming' && direction === 'forward') || (role === 'outgoing' && direction === 'back') ? 2 : 1;
  };

  // ── Reducer ────────────────────────────────────────────────────────
  //
  // Pure: computes nav state and records the bridge events to emit on
  // `emit`. NavigationStack flushes those off the dispatch tick so the
  // IPC doesn't share the frame that starts the slide. A terminal advance
  // has no transition, so it posts `complete` synchronously here.

  let dispatchNav = null;
  let currentScreenId = null;
  // Delay (seconds) a back should wait — the delay of the edge that
  // reached the current screen, so back mirrors advance. Set on PUSH/POP.
  let currentBackDelay = null;

  const reducer = (state, action) => {
    if ((action.type === 'PUSH' || action.type === 'POP') && state.outgoing) return state;
    switch (action.type) {
      case 'PUSH': {
        const edge = findNextEdge(state.current, action.value);
        // Terminal advance — no transition starts, so fire complete now.
        if (!edge) { post('complete', action.value); return state; }
        currentScreenId = edge.target;
        // Backing out of the target later mirrors this edge's delay.
        currentBackDelay = typeof edge.delay === 'number' ? edge.delay : null;
        return {
          current: edge.target,
          outgoing: state.current,
          direction: 'forward',
          animation: edge.animation || 'slide',
          history: [...state.history, { id: state.current, animation: edge.animation || 'slide', delay: edge.delay }],
          // animation rides on advance so native records the transition
          // that reached this screen, to replay in reverse on back —
          // including after a resume, where it rehydrates from disk.
          emit: [
            { eventName: 'advance', value: action.value, extra: { animation: edge.animation || 'slide' } },
            { eventName: 'screen_view', value: edge.target },
          ],
        };
      }
      case 'POP': {
        if (state.history.length === 0) return state;
        const hist = state.history.slice();
        const prev = hist.pop();
        currentScreenId = prev.id;
        // Next back mirrors the delay of the edge that led to the screen we're
        // landing on (the new top of history), or none at the root.
        const newTop = hist[hist.length - 1];
        currentBackDelay = newTop && typeof newTop.delay === 'number' ? newTop.delay : null;
        return {
          current: prev.id,
          outgoing: state.current,
          direction: 'back',
          animation: prev.animation || 'slide',
          history: hist,
          emit: [{ eventName: 'back', value: null }, { eventName: 'screen_view', value: prev.id }],
        };
      }
      case 'COMPLETE':
        return { ...state, outgoing: null, direction: null, animation: null, emit: null };
      default:
        return state;
    }
  };

  // ── React components ───────────────────────────────────────────────

  const ScreenLayer = ({ id }) => {
    // In a ref so a re-render mid-transition reads this screen's inputs.
    const ref = React.useRef(inputsByScreen[id] || {});
    currentInputs = ref.current;

    if (errors[id]) {
      return React.createElement('div', { className: 'sl-error' },
        React.createElement('div', { className: 'sl-error-msg' }, `Screen "${id}" error: ${errors[id]}`));
    }
    const Comp = screens[id];
    if (!Comp) {
      return React.createElement('div', { className: 'sl-error' },
        React.createElement('div', { className: 'sl-error-msg' }, `Screen not found: ${id}`));
    }
    return React.createElement(Comp);
  };

  const Layer = ({ id, role, direction, animation, onDone }) => {
    const ref = React.useRef(null);
    const dimRef = React.useRef(null);
    const shadowRef = React.useRef(null);

    const elevated = isElevated(role, direction, animation);
    const dimKf = role !== 'active' ? dimKeyframesFor(role, direction, animation) : null;

    // Park the layer off-screen before paint, then wait two rAFs (one
    // full paint) before animating, so a heavy screen rasterizes at rest
    // and the slide doesn't stutter.
    React.useLayoutEffect(() => {
      if (role === 'active') return;
      const el = ref.current;
      if (!el || typeof el.animate !== 'function' || animation === 'none') {
        onDone?.();
        return;
      }
      el.setAttribute('data-animating', ''); // drop the rounded clip before raster

      let cardAnim = null, dimAnim = null, shadowAnim = null, raf2 = 0, done = false;

      const raf1 = requestAnimationFrame(() => {
        raf2 = requestAnimationFrame(() => {
          const { keyframes, options } = keyframesFor(role, direction);
          cardAnim = el.animate(keyframes, options);

          // Decorations ride the SAME slide timeline so they can't desync.
          if (dimKf && dimRef.current) dimAnim = dimRef.current.animate(dimKf, options);
          if (elevated && shadowRef.current) {
            shadowAnim = shadowRef.current.animate([{ opacity: 1 }, { opacity: 0 }], options);
          }

          const finish = () => {
            if (done) return;
            done = true;
            // Bake the end state so COMPLETE can't revert it for a frame.
            try { cardAnim.commitStyles(); } catch (_) {}
            // Restore the rounded clip only on the surviving (incoming) layer.
            if (role !== 'outgoing') el.removeAttribute('data-animating');
            onDone?.();
          };
          cardAnim.finished.then(finish, finish);
        });
      });

      return () => {
        if (done) return;
        done = true;
        cancelAnimationFrame(raf1);
        cancelAnimationFrame(raf2);
        // On interrupt, bake the current position so it doesn't flash back.
        if (cardAnim) { try { cardAnim.commitStyles(); } catch (_) {} cardAnim.cancel(); }
        if (dimAnim) dimAnim.cancel();
        if (shadowAnim) shadowAnim.cancel();
      };
    }, [role, direction, animation, onDone]);

    // Render the layer at its start position on the first commit.
    const initialStyle = role !== 'active' && animation !== 'none'
      ? keyframesFor(role, direction).keyframes[0]
      : null;

    const style = {
      zIndex: role === 'active' ? 'auto' : zIndexFor(role, direction, animation),
      pointerEvents: role === 'outgoing' ? 'none' : 'auto',
      ...(initialStyle || {}),
    };

    const children = [React.createElement(ScreenLayer, { key: 'screen', id })];
    // Leading-edge shadow on the elevated card.
    if (elevated)
      children.push(React.createElement('div', { key: '__edge', ref: shadowRef, className: 'sl-edge-shadow', 'aria-hidden': 'true' }));
    // Dim scrim on the under card; seed its start opacity so back doesn't
    // flash undimmed.
    if (dimKf)
      children.push(React.createElement('div', {
        key: '__dim', ref: dimRef, className: 'sl-dim', 'aria-hidden': 'true',
        style: { opacity: dimKf[0].opacity },
      }));

    return React.createElement('div', {
      ref, className: 'sl-layer',
      'data-role': role,
      'data-elevated': elevated ? 'true' : 'false',
      style,
    }, children);
  };

  const NavigationStack = ({ initial, initialHistory }) => {
    const [state, dispatch] = React.useReducer(reducer, {
      current: initial,
      outgoing: null,
      direction: null,
      animation: null,
      // Back stack from a resume; empty on a fresh start.
      history: initialHistory || [],
      emit: null,
    });

    React.useEffect(() => {
      dispatchNav = dispatch;
      return () => { dispatchNav = null; };
    }, [dispatch]);

    // Emit post-commit, off the slide's tick. queueMicrotask runs after
    // this commit but before the next frame, so advance/screen_view still
    // reach native before anything the new screen fires. Flushed
    // unconditionally so events are never dropped.
    const pending = React.useRef([]);
    React.useEffect(() => {
      if (!state.emit) return;
      pending.current.push(state.emit);
      queueMicrotask(() => {
        const batches = pending.current;
        pending.current = [];
        batches.forEach(postBatch);
      });
    }, [state.emit]);

    const complete = React.useCallback(() => dispatch({ type: 'COMPLETE' }), [dispatch]);

    // Keys are screen ids, so the active layer becomes the outgoing one
    // without remounting — the screen keeps its state and effects across
    // the slide.
    return React.createElement(React.Fragment, null,
      state.outgoing && React.createElement(Layer, {
        key: state.outgoing,
        id: state.outgoing,
        role: 'outgoing',
        direction: state.direction,
        animation: state.animation,
        onDone: complete,
      }),
      React.createElement(Layer, {
        key: state.current,
        id: state.current,
        role: state.outgoing ? 'incoming' : 'active',
        direction: state.direction,
        animation: state.animation,
      })
    );
  };

  // ── Public API ─────────────────────────────────────────────────────

  // Optional pause (seconds) between tap and transition, so the user
  // sees the selected state first.
  const dispatchAfter = (delaySec, action) => {
    const ms = typeof delaySec === 'number' ? Math.max(0, delaySec * 1000) : 0;
    if (ms > 0) setTimeout(() => dispatchNav?.(action), ms);
    else dispatchNav?.(action);
  };

  window.Steplark = {
    advance: (value) => dispatchAfter(findNextEdge(currentScreenId, value)?.delay, { type: 'PUSH', value }),
    back:    ()      => dispatchAfter(currentBackDelay, { type: 'POP' }),
    string:   (name)    => read(name, 'string',  `{${name}} unset`),
    number:   (name)    => read(name, 'number',  0),
    boolean:  (name)    => read(name, 'boolean', false),
    product:  (storeId) => products[storeId] ?? { storeId, name: `{${storeId}} unset`, price: '—', period: 'monthly', trial: 0 },
    purchase: (storeId) => post('purchase', storeId),
    restore:  ()        => post('restore', null),
    haptic: (style, intensity) => post(
      'haptic',
      style,
      intensity == null ? undefined : { intensity: Number(intensity) }
    ),

    // Host-defined action by name, with an optional string payload. For
    // screen work without a dedicated bridge call (permissions, URLs).
    action: (name, value) => post(
      'action',
      name,
      value == null ? undefined : { actionValue: String(value) }
    ),

    // Load a stylesheet (usually @font-face). Call at module top, not in
    // useEffect, so fonts start fetching before the readiness gate.
    font: (url) => {
      if (!url) return;
      const id = '__sl_font_' + String(url).replace(/[^a-z0-9]/gi, '_');
      if (document.getElementById(id)) return;
      const link = document.createElement('link');
      link.id = id;
      link.rel = 'stylesheet';
      link.href = url;
      document.head.appendChild(link);
    }
  };

  // ── Retry UI ───────────────────────────────────────────────────────

  let reactRoot = null;

  const showError = (message) => {
    if (reactRoot) { try { reactRoot.unmount(); } catch (_) {} reactRoot = null; }
    const rootEl = document.getElementById('root');
    if (!rootEl) return;
    rootEl.innerHTML = '';
    const box = document.createElement('div');
    box.className = 'sl-error';
    box.innerHTML = '<div class="sl-error-msg"></div><button class="sl-retry">Tap to retry</button>';
    box.querySelector('.sl-error-msg').textContent = message || "Couldn't load onboarding.";
    const btn = box.querySelector('.sl-retry');
    btn.onclick = () => {
      btn.disabled = true;
      btn.textContent = 'Retrying…';
      post('retry', null);
    };
    rootEl.appendChild(box);
    post('ready', null);
  };

  // ── Screen compilation ─────────────────────────────────────────────
  //
  // All screens compile at init, so their module-top Steplark.font()
  // calls run before the font gate and there's no FOUT on later screens.

  const loadScreens = (list) => {
    screens = {};
    inputsByScreen = {};
    errors = {};
    (list || []).forEach((s) => {
      inputsByScreen[s.id] = s.inputs || {};
      let __STEPLARK_DEFAULT__;
      try {
        const safe = (s.compiledCode || '').replace(/export default /g, '__STEPLARK_DEFAULT__ = ');
        // eslint-disable-next-line no-eval
        eval(safe);
        if (typeof __STEPLARK_DEFAULT__ !== 'function') {
          throw new Error('Screen must `export default` a React component.');
        }
        screens[s.id] = __STEPLARK_DEFAULT__;
      } catch (e) {
        errors[s.id] = e?.stack || String(e);
      }
    });
  };

  // ── Font readiness ─────────────────────────────────────────────────
  //
  // document.fonts.ready alone resolves too early: the font <link>s are
  // still loading, so the FontFaceSet is empty. Instead: wait for each
  // link to parse, one rAF for the @font-face rules to register, then
  // force-load every face before revealing.

  const waitForFonts = async () => {
    const links = Array.from(document.querySelectorAll('link[id^="__sl_font_"]'));
    await Promise.all(links.map(link =>
      link.sheet ? null : new Promise(r => {
        link.addEventListener('load',  r, { once: true });
        link.addEventListener('error', r, { once: true });
      })
    ));
    await new Promise(r => requestAnimationFrame(r));
    if (document.fonts) {
      await Promise.all(Array.from(document.fonts).map(f =>
        f.status === 'loaded' ? null : f.load().catch(() => {})
      ));
    }
  };

  // ── Native entry points ────────────────────────────────────────────

  window.STEPLARK_INIT = (flow, resume) => {
    if (!flow || !flow.startScreenId) { showError('Empty flow.'); return; }
    edges = flow.edges || [];
    products = {};
    (flow.products || []).forEach(p => { products[p.storeId] = p; });

    // On a resume, start at the saved screen and back stack (native
    // already clamped them against this flow).
    const initialScreen = (resume && resume.screenId) || flow.startScreenId;
    const initialHistory = (resume && resume.history) || [];
    currentInputs = inputsByScreen[initialScreen] || {};
    currentScreenId = initialScreen;

    loadScreens(flow.screens);

    const rootEl = document.getElementById('root');
    if (!rootEl) { showError('No #root element.'); return; }

    if (reactRoot) { try { reactRoot.unmount(); } catch (_) {} }
    rootEl.innerHTML = '';
    try {
      reactRoot = ReactDOM.createRoot(rootEl);
      reactRoot.render(React.createElement(NavigationStack, {
        initial: initialScreen,
        initialHistory: initialHistory,
      }));
    } catch (e) {
      showError('Router mount failed: ' + (e?.message || String(e)));
      return;
    }

    // Hold `ready` until fonts load, with a 2.5s cap so a stalled font
    // CDN can't strand the user.
    let revealed = false;
    const reveal = () => {
      if (revealed) return;
      revealed = true;
      post('ready', null);
      post('open', null);
      post('screen_view', initialScreen);
    };
    waitForFonts().then(reveal);
    setTimeout(reveal, 2500);
  };

  window.STEPLARK_ERROR = (message) => showError(message);

  // Tell native we're alive so it can drain queued evaluateJS.
  post('ping', null);
})();
