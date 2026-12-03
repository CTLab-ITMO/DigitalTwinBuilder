/* Coffee Brewer demo UI logic */
(function () {
  'use strict';

  // --- state WebSocket -----------------------------------------------------
  function connect() {
    const ws = new WebSocket('ws://' + location.host + '/ws/state');
    ws.onmessage = function (ev) {
      try { update(JSON.parse(ev.data)); } catch (e) { /* ignore */ }
    };
    ws.onclose = function () { setTimeout(connect, 2000); };
  }

  function setText(sel, text) {
    const el = document.querySelector(sel);
    if (el) el.textContent = text;
  }

  function setFill(sel, pct) {
    const fill = document.querySelector(sel + ' .fill');
    if (fill) fill.style.width = Math.max(0, Math.min(100, pct)) + '%';
  }

  function update(s) {
    const badge = document.getElementById('state-badge');
    badge.textContent = s.state;
    badge.className = 'badge';
    if (s.state === 'READY') badge.classList.add('ready');
    else if (s.state === 'HEATING' || s.state === 'IDLE') badge.classList.add('heating');
    else if (s.state.indexOf('BREWING') === 0 || s.state === 'STEAMING') badge.classList.add('brewing');
    else if (s.state === 'ERROR') badge.classList.add('error');

    setText('#gauge-temp .value', s.boiler_temp_c.toFixed(1) + ' °C');
    setFill('#gauge-temp', (s.boiler_temp_c / 120) * 100);

    setText('#gauge-pressure .value', s.pump_pressure_bar.toFixed(2) + ' bar');
    setFill('#gauge-pressure', (s.pump_pressure_bar / 12) * 100);

    setText('#gauge-tank .value', (s.water_tank * 100).toFixed(0) + '%');
    setFill('#gauge-tank', s.water_tank * 100);

    setText('#gauge-coffee .value', (s.coffee_level * 100).toFixed(0) + '%');
    setFill('#gauge-coffee', s.coffee_level * 100);

    setText('#gauge-flow .value', s.flow_rate_ml_s.toFixed(2) + ' ml/s');
    setFill('#gauge-flow', (s.flow_rate_ml_s / 5) * 100);

    const err = document.getElementById('error-msg');
    if (s.error_msg) { err.textContent = 'Error: ' + s.error_msg; err.classList.remove('hidden'); }
    else { err.classList.add('hidden'); }

    const anom = document.getElementById('anomaly-status');
    if (s.anomaly) {
      anom.textContent = 'injected: ' + s.anomaly.replace(/_/g, ' ');
      anom.classList.add('active');
    } else {
      anom.textContent = 'no injected anomaly';
      anom.classList.remove('active');
    }
  }

  // --- controls -------------------------------------------------------------
  async function sendBrew(payload) {
    try {
      await fetch('/brew', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify(payload),
      });
    } catch (e) { /* ignore */ }
  }

  document.getElementById('btn-espresso').onclick = function () {
    sendBrew({ type: 'espresso', volume_ml: +document.getElementById('slider-espresso').value });
  };
  document.getElementById('btn-americano').onclick = function () {
    sendBrew({ type: 'americano', total_ml: +document.getElementById('slider-americano').value });
  };
  document.getElementById('btn-stop').onclick = function () {
    fetch('/stop', { method: 'POST' });
  };

  document.getElementById('slider-espresso').oninput = function (e) {
    setText('#val-espresso', e.target.value + ' ml');
  };
  document.getElementById('slider-americano').oninput = function (e) {
    setText('#val-americano', e.target.value + ' ml');
  };

  // --- anomaly injection ----------------------------------------------------
  function injectAnomaly(kind) {
    fetch('/anomaly', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ kind: kind }),
    }).catch(function () { /* ignore */ });
  }

  document.querySelectorAll('[data-anomaly]').forEach(function (btn) {
    btn.onclick = function () { injectAnomaly(btn.getAttribute('data-anomaly')); };
  });
  document.getElementById('btn-anomaly-clear').onclick = function () {
    injectAnomaly('none');
  };

  // --- HLS video -------------------------------------------------------------
  function initVideo() {
    const video = document.getElementById('player');
    const status = document.getElementById('video-status');
    const src = 'http://' + location.hostname + ':8888/live/brewer/index.m3u8';

    if (window.Hls && Hls.isSupported()) {
      const hls = new Hls({ lowLatencyMode: false });
      hls.loadSource(src);
      hls.attachMedia(video);
      hls.on(Hls.Events.MANIFEST_PARSED, function () {
        status.textContent = 'streaming (HLS)';
        video.play();
      });
      hls.on(Hls.Events.ERROR, function (_ev, data) {
        if (data.fatal) status.textContent = 'stream error — is Godot rendering?';
      });
    } else if (video.canPlayType('application/vnd.apple.mpegurl')) {
      video.src = src;
      status.textContent = 'streaming (native HLS)';
    } else {
      status.textContent = 'HLS not supported in this browser';
    }
  }

  connect();
  initVideo();
})();
