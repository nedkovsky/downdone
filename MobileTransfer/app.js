(() => {
  'use strict';

  const messages = {
    en: {
      title: 'Local transfer',
      disconnect: 'Disconnect',
      disconnecting: 'Disconnecting…',
      connecting: 'Connecting to your computer…',
      connected: 'Connected to your computer',
      reconnecting: 'Reconnecting…',
      reconnectHint: 'Reconnecting… Check Wi-Fi or scan a new QR code in DownDone.',
      pairFailed: 'Could not connect. Open the Share tab in DownDone and scan a new QR code.',
      disconnected: 'Disconnected. You can close this page.',
      sendHeading: 'Send to computer',
      sendHint: 'Choose photos, videos, or files, then accept them in DownDone on your computer.',
      chooseMedia: 'From gallery',
      chooseFiles: 'From files',
      cancel: 'Cancel sending',
      receiveHeading: 'From your computer',
      noDownloads: 'Files sent from DownDone will appear here.',
      download: 'Download',
      downloadFile: (name) => `Download ${name}`,
      saveToPhotos: 'Save to Photos',
      saveToFiles: 'Save to Files',
      closePhoto: 'Close',
      photoHint: 'Touch and hold the image, then choose Save to Photos.',
      photoError: 'Could not open this image. Close the preview and choose Save to Files.',
      waiting: 'Waiting for your computer to accept…',
      sending: 'Sending…',
      canceling: 'Canceling…',
      queued: (count) => `Files in queue: ${count}`,
      sent: (name) => `Sent ${name}`,
      declined: (name) => `Your computer declined ${name}`,
      failed: (name) => `Could not send ${name}. Choose the file to try again.`,
      canceled: 'Transfer canceled',
      cancelFailed: 'Could not cancel. Check your connection and try again.',
      units: ['B', 'KB', 'MB', 'GB', 'TB', 'PB'],
    },
    ru: {
      title: 'Передача по Wi-Fi',
      disconnect: 'Отключиться',
      disconnecting: 'Отключаемся…',
      connecting: 'Подключаемся к компьютеру…',
      connected: 'Компьютер подключён',
      reconnecting: 'Восстанавливаем подключение…',
      reconnectHint: 'Восстанавливаем подключение… Проверьте Wi-Fi или отсканируйте новый QR-код в DownDone.',
      pairFailed: 'Не удалось подключиться. Откройте раздел «Поделиться» в DownDone и отсканируйте новый QR-код.',
      disconnected: 'Соединение закрыто. Можно закрыть страницу.',
      sendHeading: 'Отправить на компьютер',
      sendHint: 'Выберите фото, видео или файлы, затем подтвердите приём в DownDone на компьютере.',
      chooseMedia: 'Из галереи',
      chooseFiles: 'Из файлов',
      cancel: 'Отменить отправку',
      receiveHeading: 'С компьютера',
      noDownloads: 'Здесь появятся файлы, отправленные из DownDone.',
      download: 'Скачать',
      downloadFile: (name) => `Скачать ${name}`,
      saveToPhotos: 'В «Фото»',
      saveToFiles: 'В «Файлы»',
      closePhoto: 'Закрыть',
      photoHint: 'Нажмите и удерживайте изображение, затем выберите «Сохранить в Фото».',
      photoError: 'Не удалось открыть изображение. Закройте просмотр и выберите «В Файлы».',
      waiting: 'Ожидаем подтверждения на компьютере…',
      sending: 'Отправка…',
      canceling: 'Отмена…',
      queued: (count) => `Файлов в очереди: ${count}`,
      sent: (name) => `Файл отправлен: ${name}`,
      declined: (name) => `Компьютер отклонил файл: ${name}`,
      failed: (name) => `Не удалось отправить ${name}. Выберите файл ещё раз.`,
      canceled: 'Передача отменена',
      cancelFailed: 'Не удалось отменить отправку. Проверьте подключение и попробуйте ещё раз.',
      units: ['Б', 'КБ', 'МБ', 'ГБ', 'ТБ', 'ПБ'],
    },
  };

  const language = /^ru\b/i.test(navigator.language) ? 'ru' : 'en';
  const t = messages[language];
  document.documentElement.lang = language;
  document.title = `DownDone · ${t.title}`;
  for (const element of document.querySelectorAll('[data-text]')) {
    element.textContent = t[element.dataset.text];
  }

  const byId = (id) => document.getElementById(id);
  const connectionStatus = byId('connection-status');
  const disconnectButton = byId('disconnect');
  const fileInputs = [byId('media'), byId('files')];
  const cancelButton = byId('cancel');
  const uploadPanel = byId('upload');
  const uploadName = byId('upload-name');
  const uploadStatus = byId('upload-status');
  const uploadProgress = byId('upload-progress');
  const uploadResult = byId('upload-result');
  const downloadsList = byId('downloads');
  const emptyDownloads = byId('empty-downloads');
  const photoViewer = byId('photo-viewer');
  const photoImage = byId('photo-image');
  const photoError = byId('photo-error');
  const photoHint = byId('photo-hint');
  const appleMobile = /iPhone|iPad|iPod/i.test(navigator.userAgent) ||
    (navigator.platform === 'MacIntel' && navigator.maxTouchPoints > 1);
  const numberFormat = new Intl.NumberFormat(language, { maximumFractionDigits: 1 });
  const storageKey = 'downdone.mobile.session';
  const pathIdentifier = /^[A-Za-z0-9_-]{1,128}$/;

  let session = null;
  let socket = null;
  let connected = false;
  let disconnecting = false;
  let retryTimer;
  let attempts = 0;
  let lastDownloadList = '';
  let remoteUpload = null;
  let queuedFiles = [];
  let activeUpload = null;

  function setConnection(state, message) {
    connectionStatus.dataset.state = state;
    if (connectionStatus.textContent !== message) connectionStatus.textContent = message;
    for (const input of fileInputs) input.disabled = !connected || disconnecting;
    disconnectButton.hidden = !session;
    disconnectButton.disabled = disconnecting;
  }

  function readSession() {
    try {
      return sessionStorage.getItem(storageKey);
    } catch {
      return null;
    }
  }

  function storeSession(value) {
    try {
      if (value) sessionStorage.setItem(storageKey, value);
      else sessionStorage.removeItem(storageKey);
    } catch {
      // The current page can still transfer files if session storage is unavailable.
    }
  }

  function deviceName() {
    const ua = navigator.userAgent;
    let device = 'Phone';
    if (/iPhone/i.test(ua)) device = 'iPhone';
    else if (/iPad/i.test(ua) || (navigator.platform === 'MacIntel' && navigator.maxTouchPoints > 1)) device = 'iPad';
    else if (/Android/i.test(ua)) device = 'Android';

    if (/CriOS|Chrome/i.test(ua)) return `${device} · Chrome`;
    if (/FxiOS|Firefox/i.test(ua)) return `${device} · Firefox`;
    if (/Safari/i.test(ua)) return `${device} · Safari`;
    return device;
  }

  async function request(path, method, payload, expectsJson = false) {
    const controller = new AbortController();
    const timeout = window.setTimeout(() => controller.abort(), 15000);
    try {
      const response = await fetch(path, {
        method,
        headers: payload ? { 'Content-Type': 'application/json' } : undefined,
        body: payload ? JSON.stringify(payload) : undefined,
        cache: 'no-store',
        credentials: 'omit',
        redirect: 'error',
        signal: controller.signal,
      });
      if (!response.ok) throw new Error('Request failed');
      if (expectsJson) return await response.json();
    } finally {
      window.clearTimeout(timeout);
    }
  }

  function sessionPath(path) {
    return `/s/${session}/${path}`;
  }

  function scheduleReconnect() {
    if (!session || disconnecting || retryTimer !== undefined) return;
    const delay = Math.min(8000, 500 * (2 ** Math.min(attempts, 4)));
    attempts += 1;
    setConnection('connecting', attempts >= 4 ? t.reconnectHint : t.reconnecting);
    retryTimer = window.setTimeout(openSocket, delay);
  }

  function openSocket() {
    window.clearTimeout(retryTimer);
    retryTimer = undefined;
    if (!session || disconnecting || socket) return;

    let connection;
    try {
      connection = new WebSocket(`${location.origin.replace(/^http/, 'ws')}${sessionPath('events')}`);
    } catch {
      scheduleReconnect();
      return;
    }
    socket = connection;
    const snapshotTimeout = window.setTimeout(() => {
      if (socket === connection && !connected) connection.close();
    }, 12000);

    connection.addEventListener('message', ({ data }) => {
      if (socket !== connection || disconnecting || typeof data !== 'string') return;
      let snapshot;
      try {
        snapshot = JSON.parse(data);
      } catch {
        return;
      }
      if (!snapshot || !Array.isArray(snapshot.downloads)) return;
      window.clearTimeout(snapshotTimeout);
      connected = true;
      attempts = 0;
      setConnection('connected', t.connected);
      renderDownloads(snapshot.downloads);
      remoteUpload = snapshot.upload;
      applyUploadStatus();
      sendNextFile();
    });

    connection.addEventListener('close', ({ code }) => {
      window.clearTimeout(snapshotTimeout);
      if (socket !== connection) return;
      connected = false;
      socket = null;
      if (code === 1008) clearConnection('error', t.pairFailed);
      else scheduleReconnect();
    });
  }

  function formatBytes(size) {
    let unit = 0;
    while (size >= 1024 && unit < t.units.length - 1) {
      size /= 1024;
      unit += 1;
    }
    return `${numberFormat.format(size)} ${t.units[unit]}`;
  }

  function renderDownloads(downloads) {
    const key = JSON.stringify(downloads);
    if (key === lastDownloadList) return;
    lastDownloadList = key;
    const list = document.createDocumentFragment();
    for (const download of [...downloads].reverse()) {
      if (!download || typeof download.id !== 'string' || !pathIdentifier.test(download.id) ||
          typeof download.name !== 'string' || !Number.isSafeInteger(download.size) || download.size < 0) continue;
      const item = document.createElement('li');
      const details = document.createElement('div');
      details.className = 'download-details';
      const name = document.createElement('p');
      name.className = 'file-name';
      name.textContent = download.name;
      const size = document.createElement('p');
      size.className = 'file-size';
      size.textContent = formatBytes(download.size);
      details.append(name, size);

      const link = document.createElement('a');
      link.className = 'button';
      link.href = sessionPath(`download/${download.id}`);
      link.download = download.name;
      if (appleMobile && download.image === true && typeof photoViewer.showModal === 'function') {
        const actions = document.createElement('div');
        actions.className = 'download-destinations';
        const photos = document.createElement('button');
        photos.type = 'button';
        photos.className = 'button';
        photos.textContent = t.saveToPhotos;
        photos.addEventListener('click', () => {
          photoError.hidden = true;
          photoHint.hidden = false;
          photoImage.hidden = false;
          photoImage.alt = download.name;
          photoImage.src = sessionPath(`preview/${download.id}`);
          photoViewer.showModal();
        });
        link.className = 'quiet';
        link.textContent = t.saveToFiles;
        actions.append(photos, link);
        item.append(details, actions);
      } else {
        link.textContent = t.download;
        link.setAttribute('aria-label', t.downloadFile(download.name));
        item.append(details, link);
      }
      if (download.preview === true) {
        const image = document.createElement('img');
        image.className = 'download-preview';
        image.alt = '';
        image.loading = 'lazy';
        image.addEventListener('error', () => image.remove());
        image.src = sessionPath(`preview/${download.id}`);
        item.append(image);
      }
      list.append(item);
    }
    emptyDownloads.hidden = list.childElementCount !== 0;
    downloadsList.replaceChildren(list);
  }

  function renderUpload() {
    uploadPanel.hidden = !activeUpload;
    if (!activeUpload) return;
    const status = activeUpload.canceling ? t.canceling : activeUpload.xhr ? t.sending : t.waiting;
    const detail = queuedFiles.length ? `${status} ${t.queued(queuedFiles.length)}` : status;
    uploadName.textContent = activeUpload.file.name;
    if (uploadStatus.textContent !== detail) uploadStatus.textContent = detail;
    uploadProgress.hidden = !activeUpload.xhr;
    cancelButton.disabled = activeUpload.canceling;
  }

  function finishUpload(job, state) {
    if (job !== activeUpload) return;
    activeUpload = null;
    if (state !== 'completed') job.xhr?.abort();
    const fileName = job.file.name;
    const result = {
      completed: t.sent(fileName),
      declined: t.declined(fileName),
      failed: t.failed(fileName),
      canceled: t.canceled,
    };
    uploadResult.dataset.error = String(state === 'failed');
    uploadResult.textContent = result[state];
    renderUpload();
    sendNextFile();
  }

  function applyUploadStatus() {
    const job = activeUpload;
    if (!job?.id || remoteUpload?.id !== job.id) return;
    switch (remoteUpload.state) {
      case 'accepted':
        if (!job.xhr && !job.canceling) uploadFile(job);
        break;
      case 'completed':
      case 'declined':
      case 'failed':
        finishUpload(job, job.canceling && remoteUpload.state !== 'completed' ? 'canceled' : remoteUpload.state);
        break;
    }
  }

  async function sendNextFile() {
    if (!connected || disconnecting || activeUpload || queuedFiles.length === 0) return;
    const job = { file: queuedFiles.shift(), id: null, xhr: null, canceling: false };
    activeUpload = job;
    uploadProgress.value = 0;
    renderUpload();
    try {
      const offer = await request(sessionPath('offer'), 'POST', { name: job.file.name, size: job.file.size }, true);
      if (activeUpload !== job) return;
      if (typeof offer?.id !== 'string' || !pathIdentifier.test(offer.id)) throw new Error('Invalid offer');
      job.id = offer.id;
      if (job.canceling) await cancelOffer(job);
      else applyUploadStatus();
    } catch {
      if (activeUpload !== job) return;
      queuedFiles = [];
      finishUpload(job, job.canceling ? 'canceled' : 'failed');
    }
  }

  function uploadFile(job) {
    const xhr = new XMLHttpRequest();
    job.xhr = xhr;
    xhr.upload.addEventListener('progress', ({ lengthComputable, loaded, total }) => {
      if (activeUpload === job && lengthComputable && total > 0) uploadProgress.value = loaded / total;
    });
    xhr.addEventListener('load', () => {
      if (xhr.status >= 200 && xhr.status < 300) finishUpload(job, 'completed');
      else void failTransfer(job);
    });
    xhr.addEventListener('error', () => void failTransfer(job));
    try {
      xhr.open('PUT', sessionPath(`upload/${job.id}`));
      xhr.setRequestHeader('Content-Type', 'application/octet-stream');
      xhr.send(job.file);
      renderUpload();
    } catch {
      void failTransfer(job);
    }
  }

  async function failTransfer(job) {
    if (job !== activeUpload || job.canceling) return;
    try {
      await request(sessionPath(`upload/${job.id}`), 'DELETE');
    } catch {
      if (job === activeUpload) queuedFiles = [];
    }
    finishUpload(job, 'failed');
  }

  async function cancelOffer(job) {
    if (!job.id) return;
    try {
      await request(sessionPath(`upload/${job.id}`), 'DELETE');
      finishUpload(job, 'canceled');
    } catch {
      if (job !== activeUpload) return;
      job.canceling = false;
      uploadResult.dataset.error = 'true';
      uploadResult.textContent = t.cancelFailed;
      renderUpload();
    }
  }

  function clearConnection(state, message) {
    session = null;
    connected = false;
    disconnecting = false;
    storeSession(null);
    window.clearTimeout(retryTimer);
    retryTimer = undefined;
    const connection = socket;
    socket = null;
    connection?.close();
    const upload = activeUpload;
    activeUpload = null;
    upload?.xhr?.abort();
    queuedFiles = [];
    remoteUpload = null;
    uploadResult.textContent = '';
    if (photoViewer.open) photoViewer.close();
    renderDownloads([]);
    renderUpload();
    setConnection(state, message);
  }

  for (const input of fileInputs) {
    input.addEventListener('change', () => {
      if (session && !disconnecting) {
        for (const file of input.files) queuedFiles.push(file);
      }
      input.value = '';
      if (activeUpload) renderUpload();
      else void sendNextFile();
    });
  }
  byId('photo-close').addEventListener('click', () => photoViewer.close());
  photoViewer.addEventListener('close', () => {
    if (!photoViewer.open) photoImage.removeAttribute('src');
  });
  photoImage.addEventListener('error', () => {
    if (!photoViewer.open) return;
    photoImage.hidden = true;
    photoHint.hidden = true;
    photoError.hidden = false;
  });
  cancelButton.addEventListener('click', () => {
    if (!activeUpload || activeUpload.canceling) return;
    const job = activeUpload;
    queuedFiles = [];
    job.canceling = true;
    job.xhr?.abort();
    renderUpload();
    void cancelOffer(job);
  });
  disconnectButton.addEventListener('click', async () => {
    if (!session || disconnecting) return;
    disconnecting = true;
    if (activeUpload) {
      activeUpload.canceling = true;
      activeUpload.xhr?.abort();
      renderUpload();
    }
    setConnection('connecting', t.disconnecting);
    try {
      await request(sessionPath('disconnect'), 'POST');
    } catch {
      // Clear the phone immediately even if the computer is no longer reachable.
    }
    clearConnection('idle', t.disconnected);
  });
  window.addEventListener('online', openSocket);
  document.addEventListener('visibilitychange', () => {
    if (!document.hidden) openSocket();
  });

  async function start() {
    const pairPath = /^\/m\/([A-Za-z0-9_-]{1,128})$/.exec(location.pathname);
    try {
      if (pairPath) {
        storeSession(null);
        history.replaceState(null, '', '/phone');
        const result = await request(pairPath[0], 'POST', { name: deviceName() }, true);
        session = result?.session;
      } else {
        session = readSession();
      }
      if (typeof session !== 'string' || !pathIdentifier.test(session)) throw new Error('Invalid session');
      setConnection('connecting', t.connecting);
      storeSession(session);
      openSocket();
    } catch {
      clearConnection('error', t.pairFailed);
    }
  }

  void start();
})();
