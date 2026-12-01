'use strict';

function installAltusInbox(mobile, call) {
  const app = () => window.Altus;
  const report = error => app()?.showToast(error.message || 'Upload failed', 'error');
  let work = Promise.resolve();
  const progress = document.getElementById('mobileUploadProgress');
  let hideTimer;
  let fileIndex = 0;
  let activeID = null;

  function menuAction(label, action) {
    const button = document.createElement('button');
    button.className = 'dropdown-item';
    button.textContent = label;
    button.hidden = true;
    document.getElementById('actionUploadFile').after(button);
    button.onclick = () => {
      if (action === 'cancel') {
        if (activeID) call('cancelUpload', { id: activeID }).catch(report);
        return;
      }
      const folder = app().state.currentFolderId;
      enqueue(() => process(action, folder));
    };
    return button;
  }

  const shared = menuAction('Upload shared files here', 'shared');
  const retry = menuAction('Retry uploads', 'retry');
  const cancel = menuAction('Cancel current upload', 'cancel');

  // Serialize batches as well as individual files. Picker dismissal and returning
  // to the app can both signal the same inbox update.
  function enqueue(operation) {
    work = work.then(operation).catch(report);
    return work;
  }

  mobile.uploadProgress = (id, fraction) => {
    if (id === activeID && Number.isFinite(fraction)) progress.value = fileIndex + Math.min(1, Math.max(0, fraction));
  };

  function updateActions(items) {
    const sharedCount = items.filter(item => item.folder == null).length;
    shared.hidden = !sharedCount;
    shared.textContent = 'Upload shared files here (' + sharedCount + ')';
    retry.hidden = !items.some(item => item.attempted);
  }

  async function process(action, folder) {
    const ui = app();
    if (!ui?.state.user) return;
    const { items } = await call('inbox');
    updateActions(items);
    const files = items.filter(item => {
      if (action === 'shared') return item.folder == null;
      return item.folder != null && Boolean(item.attempted) === (action === 'retry');
    });
    if (!files.length) return;
    if (mobile.offline) {
      ui.showToast('Uploads are waiting for a connection.', 'info');
      return;
    }

    clearTimeout(hideTimer);
    progress.max = files.length;
    progress.removeAttribute('value');
    progress.hidden = false;
    let completed = 0;
    const user = ui.state.user;
    try {
      for (const [index, file] of files.entries()) {
        if (ui.state.user?.id !== user.id) break;
        activeID = file.id;
        fileIndex = index;
        cancel.hidden = false;
        try {
          await call('upload', { id: file.id, folder: file.folder ?? folder });
          completed++;
        } catch (error) {
          ui.showToast(file.name + ' · ' + error.message, 'error');
        } finally {
          activeID = null;
          progress.value = index + 1;
        }
      }
    } finally {
      cancel.hidden = true;
      hideTimer = setTimeout(() => { progress.hidden = true; }, 2000);
    }
    if (completed) {
      void ui.refreshStorageUsage();
      await ui.fetchCurrentFolder();
    }
    updateActions((await call('inbox')).items);
  }

  mobile.openInbox = () => enqueue(() => process('automatic'));
  document.addEventListener('visibilitychange', () => {
    if (!document.hidden) mobile.openInbox();
  });
}
