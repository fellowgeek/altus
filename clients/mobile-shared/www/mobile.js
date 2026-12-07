'use strict';
(() => {
  // Suppress the synthetic tap that WebKit can send after a two-finger gesture.
  document.addEventListener('touchstart', event => {
    if (event.touches.length > 1) event.preventDefault();
  }, { passive: false });

  const pending = new Map();
  window.altusBridgeReply = (id, value, error) => {
    const entry = pending.get(id);
    if (!entry) return;
    pending.delete(id);
    clearTimeout(entry.timer);
    if (error) entry.reject(new Error(error));
    else entry.resolve(value);
  };

  function call(action, payload = {}) {
    const id = crypto.randomUUID();
    return new Promise((resolve, reject) => {
      const transfers = ['upload', 'export', 'exportMany', 'preview'];
      const timer = transfers.includes(action) ? null : setTimeout(() => {
        pending.delete(id);
        reject(new Error('The server took too long to respond.'));
      }, 90000);
      pending.set(id, { resolve, reject, timer });
      if (window.AltusAndroid) window.AltusAndroid.postMessage(JSON.stringify({ id, action, payload }));
      else enClose({ nativeCall: 'altusRequest', data: { id, action, payload: JSON.stringify(payload) } });
    });
  }

  let offline = null;
  let profile = null;
  let reconnecting = false;

  function offlineResponse(path) {
    const url = new URL(path, 'https://altus.invalid');
    const query = url.searchParams;
    if (url.pathname.endsWith('/me')) return { user: profile };
    if (url.pathname === '/api/v1/files/search') {
      const term = (query.get('q') || '').trim().toLowerCase();
      const matches = row => term && row.NAME.toLowerCase().includes(term);
      return { folders: offline.folders.filter(matches), files: offline.files.filter(matches) };
    }
    const isFolder = url.pathname.endsWith('/folders');
    if (!isFolder && !url.pathname.endsWith('/files')) return {};
    const key = isFolder ? 'folders' : 'files';
    const parent = Number(query.get(isFolder ? 'parent_id' : 'folder_id'));
    let rows = offline[key];
    if (query.has('favorites')) rows = rows.filter(row => Number(row.IS_FAVORITE));
    else if (!query.has('all')) rows = rows.filter(row => Number(row[isFolder ? 'PARENT_ID' : 'FOLDER_ID']) === parent);
    const search = query.get('search')?.toLowerCase();
    if (search) rows = rows.filter(row => row.NAME.toLowerCase().includes(search));
    const [field, direction] = (query.get('sort') || 'name_asc').split('_');
    const sorted = [...rows].sort((a, b) => {
      const cmp = field === 'name' ? a.NAME.localeCompare(b.NAME, undefined, { sensitivity: 'base' })
        : Number(a[field.toUpperCase()]) - Number(b[field.toUpperCase()]);
      return direction === 'desc' ? -cmp : cmp;
    });
    return { [key]: sorted };
  }

  async function refresh() {
    if (document.hidden || reconnecting || !window.Altus?.state.user) return;
    reconnecting = true;
    try {
      const result = await call('api', { path: '/api/v1/auth/me', method: 'GET' });
      if (result.status === 401) { offline = null; window.Altus.handleUnauthenticated(); return; }
      if (result.offline || offline) {
        offline = result.offline || null;
        profile = result.user || result.body?.data?.user;
        window.AltusMobile.syncStatus(offline ? 'Offline · Favorites on this device' : 'Updating Favorites…');
        await window.Altus.fetchCurrentFolder();
        if (!offline) await window.AltusMobile.openInbox();
      }
    } finally { reconnecting = false; }
  }
  const refreshQuietly = () => refresh().catch(error => window.AltusMobile.syncStatus(error.message));
  document.addEventListener('visibilitychange', refreshQuietly);
  window.addEventListener('online', refreshQuietly);
  setInterval(() => { if (offline) refreshQuietly(); }, 30000);

  async function startLibrary() {
    const state = await call('state');
    if (state.locked) return showUnlock();
    if (!state.server) return showServerForm();
    window.AltusMobile.server = state.server;
    const result = await call('api', { path: '/api/v1/auth/me', method: 'GET' });
    offline = result.offline || null;
    profile = result.user || result.body?.data?.user || null;
    window.ALTUS_INITIAL_USER = profile;
    if (offline) window.AltusMobile.syncStatus('Offline · Favorites on this device');
    const script = document.createElement('script');
    script.src = 'assets/js/altus.js?v=16';
    script.onload = () => {
      window.AltusMobile.matchIcon(document.documentElement.dataset.accent || 'blue');
      call('transferInfo').then(info => updateResume(info.pending)).catch(() => {});
      window.AltusMobile.openInbox().catch(error => window.Altus.showToast(error.message, 'error'));
      const change = document.createElement('button');
      change.type = 'button';
      change.textContent = 'Change server';
      change.className = 'btn-secondary';
      change.addEventListener('click', async () => {
        change.disabled = true;
        try {
          await call('disconnect');
          location.reload();
        } catch (error) {
          change.disabled = false;
          window.Altus.showToast(error.message, 'error');
        }
      });
      document.querySelector('#authLoginForm .modal-footer').prepend(change);
    };
    document.body.append(script);
  }

  function showUnlock() {
    const overlay = document.getElementById('authOverlay');
    const login = document.getElementById('authLoginForm');
    login.hidden = true;
    overlay.classList.add('visible');
    overlay.querySelector('.brand-logo > span').textContent = 'Unlock Altus';
    login.insertAdjacentHTML('beforebegin', `<div id="faceUnlock">
      <div class="modal-body"><p>Use Face ID to open your saved session.</p><span role="alert"></span></div>
      <div class="modal-footer"><button class="btn-secondary" type="button">Use password</button>
      <button class="btn-primary" type="button">Unlock with Face ID</button></div></div>`);
    const panel = document.getElementById('faceUnlock');
    const [password, unlock] = panel.querySelectorAll('button');
    async function proceed(action) {
      password.disabled = unlock.disabled = true;
      try {
        await call(action);
        location.reload();
      } catch (error) {
        panel.querySelector('[role="alert"]').textContent = error.message;
        password.disabled = unlock.disabled = false;
      }
    }
    function showChoices() {
      password.textContent = 'Use password';
      unlock.textContent = 'Unlock with Face ID';
      panel.querySelector('p').textContent = 'Use Face ID to open your saved session.';
      password.onclick = () => {
        panel.querySelector('p').textContent = 'Signing in again removes your saved session and offline Favorites from this device.';
        panel.querySelector('[role="alert"]').textContent = '';
        password.textContent = 'Cancel';
        unlock.textContent = 'Continue to sign-in';
        password.onclick = showChoices;
        unlock.onclick = () => proceed('passwordInstead');
      };
      unlock.onclick = () => proceed('unlockFaceID');
    }
    showChoices();
    unlock.focus();
  }

  function showServerForm(message = '') {
    const overlay = document.getElementById('authOverlay');
    overlay.classList.add('visible');
    const login = document.getElementById('authLoginForm');
    login.hidden = true;
    overlay.querySelector('.brand-logo > span').textContent = 'Connect to Altus';
    if (!document.getElementById('serverForm')) {
      login.insertAdjacentHTML('beforebegin', `<form id="serverForm" novalidate>
        <div class="modal-body"><div class="form-group">
          <label class="form-label" for="serverAddress">Server address</label>
          <input class="form-input" id="serverAddress" aria-describedby="serverError" inputmode="url" autocomplete="url" autocapitalize="none" spellcheck="false" placeholder="cloud.example.com" required>
          <span id="serverError" role="alert"></span>
        </div></div>
        <div class="modal-footer"><button class="btn-primary" type="submit">Connect</button></div>
      </form>`);
      document.getElementById('serverForm').onsubmit = async event => {
        event.preventDefault();
        const button = event.target.querySelector('button');
        if (button.disabled) return;
        const input = document.getElementById('serverAddress');
        const warning = document.getElementById('serverError');
        const address = input.value.trim();
        warning.textContent = '';
        try {
          const url = new URL(address.includes('://') ? address : 'https://' + address);
          if (url.protocol !== 'https:' || !url.hostname || url.username || url.password || url.search || url.hash ||
              /[\s\\]/.test(address)) throw new Error();
        } catch {
          warning.textContent = 'Enter the HTTPS address of your Altus server, for example https://cloud.example.com.';
          input.setAttribute('aria-invalid', 'true');
          input.focus();
          return;
        }
        input.removeAttribute('aria-invalid');
        input.readOnly = button.disabled = true;
        button.textContent = 'Connecting…';
        try {
          await call('connect', { address });
          location.reload();
        } catch (error) {
          warning.textContent = error.message || 'Could not connect. Check the address and your network, then try again.';
        } finally {
          input.readOnly = button.disabled = false;
          button.textContent = 'Connect';
        }
      };
    }
    document.getElementById('serverError').textContent = message;
  }

  function anchor() {
    const rect = document.activeElement?.getBoundingClientRect();
    return rect && rect.width && rect.height ? { x: rect.x + rect.width / 2, y: rect.y + rect.height / 2 } : {};
  }

  async function loadThumbnail(target) {
    const mp3Cover = target.hasAttribute('data-mp3-cover');
    const id = target.dataset.thumbnail;
    if (mp3Cover && offline && !offline.ready.includes(id)) return;
    try {
      const { src } = await call('thumbnail', { id: Number(id), mp3Cover });
      if (!target.isConnected) return;
      if (mp3Cover) {
        const image = new Image();
        image.className = target.classList.contains('table-file-icon') ? 'table-cover-img' : 'file-thumb-img grid-cover-img';
        image.alt = '';
        image.src = src;
        await image.decode();
        if (target.isConnected) target.replaceWith(image);
      } else {
        target.src = src;
      }
    } catch {
      if (!mp3Cover) target.alt = 'Image';
    }
  }

  const thumbnails = new IntersectionObserver(entries => {
    for (const { isIntersecting, target } of entries) {
      if (!isIntersecting) continue;
      thumbnails.unobserve(target);
      if (target.isConnected) loadThumbnail(target);
    }
  });

  let downloadsPending = false;
  function updateResume(pending) {
    downloadsPending = pending;
    document.getElementById('downloadOperations').hidden = !pending || !!offline;
  }
  document.getElementById('resumeDownloads').onclick = async event => {
    const button = event.currentTarget;
    button.disabled = true;
    try {
      await call('retryFavorites');
      window.Altus.showToast('Resuming favorite downloads', 'info');
    } catch (error) { window.Altus.showToast(error.message, 'error'); }
    finally { button.disabled = false; }
  };

  let logRequest = 0;
  async function renderLogs() {
    const request = ++logRequest;
    const list = document.getElementById('transferLogEntries');
    const status = document.getElementById('transferLogStatus');
    const clear = document.getElementById('clearTransferLogs');
    try {
      const { logs } = await call('transferInfo');
      if (request !== logRequest) return;
      list.replaceChildren(...logs.map(entry => {
        const row = document.createElement('li');
        const title = document.createElement('strong');
        title.textContent = entry.operation;
        const time = document.createElement('time');
        const date = new Date(entry.time * 1000);
        time.dateTime = date.toISOString();
        time.textContent = date.toLocaleString();
        const detail = document.createElement('span');
        detail.textContent = entry.message;
        row.append(title, time);
        if (entry.filePath || Number.isSafeInteger(entry.fileSize)) {
          const file = document.createElement('span');
          const parts = [];
          if (entry.filePath) parts.push(entry.filePath);
          if (Number.isSafeInteger(entry.fileSize)) parts.push(entry.fileSize.toLocaleString() + ' bytes');
          file.textContent = (entry.currentDetails ? 'Currently indexed: ' : '') + parts.join(' · ');
          row.append(file);
        }
        row.append(detail);
        return row;
      }));
      status.textContent = logs.length ? '' : 'No transfer errors recorded.';
      clear.hidden = !logs.length;
    } catch (error) { status.textContent = error.message; }
  }
  document.getElementById('clearTransferLogs').onclick = async () => {
    try { await call('clearLogs'); await renderLogs(); }
    catch (error) { window.Altus.showToast(error.message, 'error'); }
  };

  window.AltusMobile = {
    renderLogs,
    matchIcon(accent) {
      call('matchIcon', { accent }).catch(error => window.Altus?.showToast(error.message, 'error'));
    },
    refreshConnection: refreshQuietly,
    get offline() { return !!offline; },
    loadThumbnails(container) {
      thumbnails.disconnect();
      container.querySelectorAll('[data-thumbnail]').forEach(target => thumbnails.observe(target));
    },
    async exportMany(files) {
      try { await call('exportMany', { files, offline: !!offline, anchor: anchor() }); }
      catch (error) { window.Altus.showToast(error.message, 'error'); }
    },
    pickFiles() {
      call('pickFiles', { folder: window.Altus.state.currentFolderId }).catch(error => window.Altus.showToast(error.message, 'error'));
    },
    audioRequest: 0,
    async openAudio(file, folderFiles) {
      const request = ++this.audioRequest;
      const available = row => !offline || offline.ready.includes(String(row.ID));
      if (!available(file)) {
        window.Altus.showToast('This track has not finished downloading.', 'info');
        return;
      }
      let rows;
      try { rows = await folderFiles(); }
      catch (error) {
        if (request !== this.audioRequest || !window.Altus.state.user) return;
        window.Altus.showToast('Could not load the folder. Playing the selected file.', 'info');
        rows = [file];
      }
      if (request !== this.audioRequest || !window.Altus.state.user || !available(file)) return;
      if (!rows.some(row => Number(row.ID) === Number(file.ID))) rows = [file, ...rows];
      const tracks = rows.filter(available).map(({ID, NAME, SIZE, MTIME, MIME_TYPE}) => ({
        ID: Number(ID), NAME, SIZE: Number(SIZE), MTIME, MIME_TYPE
      }));
      await this.audio('open', { ID: Number(file.ID), tracks, mode: this.player.mode.value });
    },
    async audio(command, payload = {}) {
      if (command === 'stop') ++this.audioRequest;
      try { this.audioState(await call('audio', { ...payload, command })); }
      catch (error) { window.Altus.showToast(error.message, 'error'); }
    },
    async readText(file) {
      const result = await call('readText', file);
      return result.text;
    },
    bindPlayer(player) {
      this.player = player;
      player.mode = document.getElementById('audioMode');
      player.mode.value = localStorage.getItem('altus_music_mode') || 'folder';
      if (!player.mode.value) player.mode.value = 'folder';
      player.mode.onchange = () => {
        localStorage.setItem('altus_music_mode', player.mode.value);
        this.audio('mode', { mode: player.mode.value });
      };
      player.previous = document.getElementById('audioPrevious');
      player.next = document.getElementById('audioNext');
      player.cast = document.getElementById('audioCast');
      player.previous.onclick = () => this.audio('previous');
      player.next.onclick = () => this.audio('next');
      player.cast.onclick = () => this.audio('cast');
      document.getElementById('audioShareBtn').addEventListener('click', () => this.fileAction('export', this.currentTrack));
      player.play.addEventListener('click', () => this.audio(this.playing ? 'pause' : 'resume'));
      player.seek.addEventListener('change', () => this.audio('seek', { position: player.seek.valueAsNumber }));
      player.dismiss.addEventListener('click', () => this.audio('stop'));
      this.audio('state');
    },
    audioState(state) {
      const dock = this.player;
      if (!dock) return;
      this.currentTrack = state.id ? { ID: state.id, NAME: state.title, SIZE: state.size } : null;
      this.playing = state.playing;
      dock.panel.hidden = !state.id;
      dock.title.textContent = state.title;
      if (state.id && state.mode) dock.mode.value = state.mode;
      dock.previous.disabled = !state.hasPrevious;
      dock.next.disabled = !state.hasNext;
      dock.cast.firstElementChild.textContent = state.device ? 'cast_connected' : 'cast';
      const castLabel = state.device ? 'Cast options for ' + state.device : 'Cast to a device';
      dock.cast.setAttribute('aria-label', castLabel);
      dock.cast.title = castLabel;
      const status = state.error || (state.device ? 'Casting to ' + state.device : '');
      if (dock.status.textContent !== status) dock.status.textContent = status;
      dock.title.title = state.title;
      dock.playIcon.textContent = state.playing ? 'pause' : 'play_arrow';
      dock.play.title = state.playing ? 'Pause' : 'Play';
      dock.play.setAttribute('aria-label', dock.play.title);
      const clock = seconds => Math.floor(seconds / 60) + ':' + String(Math.floor(seconds % 60)).padStart(2, '0');
      dock.elapsed.textContent = clock(state.position);
      dock.duration.textContent = clock(state.duration);
      dock.seek.disabled = !state.duration;
      dock.seek.max = state.duration || 1;
      dock.seek.value = state.position;
      dock.seek.style.setProperty('--range-progress', (100 * state.position / (state.duration || 1)) + '%');
    },
    async offlineStatus(id) {
      const states = await call('availability', { ids: [Number(id)] });
      return states[id] || 'Online only';
    },
    takePhoto() {
      call('takePhoto', { folder: window.Altus.state.currentFolderId }).catch(error => window.Altus.showToast(error.message, 'error'));
    },
    scanDocument() {
      call('scanDocument', { folder: window.Altus.state.currentFolderId }).catch(error => window.Altus.showToast(error.message, 'error'));
    },
    syncStatus(text, pending = downloadsPending) {
      updateResume(pending);
      if (document.querySelector('#settingsModal.visible #panelLogs.active')) renderLogs();
      let status = document.getElementById('mobileOfflineStatus');
      if (!status) {
        status = document.createElement('div');
        status.id = 'mobileOfflineStatus';
        status.setAttribute('role', 'status');
        document.querySelector('.sidebar-footer').prepend(status);
      }
      status.textContent = text;
      let banner = document.getElementById('mobileOfflineBanner');
      if (!banner) {
        banner = document.createElement('div');
        banner.id = 'mobileOfflineBanner';
        banner.setAttribute('role', 'status');
        document.getElementById('appContent').prepend(banner);
      }
      banner.hidden = !offline;
      if (offline) {
        const date = offline.lastScan ? new Date(offline.lastScan * 1000).toLocaleString() : '';
        banner.textContent = 'Offline · Showing downloaded Favorites' + (date ? ' · Last synced ' + date : '');
      }
      window.Altus?.refreshOpenFileInfo();

    },
    async fileAction(action, file) {
      if (!file) return;
      if (offline && !offline.ready.includes(String(file.ID))) {
        window.Altus.showToast('This file has not finished downloading.', 'info');
        return;
      }
      try { await call(action, { ...file, anchor: anchor() }); }
      catch (error) { window.Altus.showToast(error.message, 'error'); }
    },
    async request(path, options) {
      if (offline && (options.method || 'GET') !== 'GET' && !path.endsWith('/auth/logout')) {
        throw new Error('Reconnect to change your library.');
      }
      if (offline && (options.method || 'GET') === 'GET') {
        return Response.json({ success: true, data: offlineResponse(path) });
      }
      const result = await call('api', { path, method: options.method || 'GET', body: options.body });
      if (result.offline) {
        offline = result.offline;
        profile = result.user;
        this.syncStatus('Offline · Favorites on this device');
        return Response.json({ success: true, data: offlineResponse(path) });
      }
      return new Response(JSON.stringify(result.body), { status: result.status });
    }
  };
  installAltusInbox(window.AltusMobile, call);
  startLibrary().catch(error => showServerForm(error.message));
})();
