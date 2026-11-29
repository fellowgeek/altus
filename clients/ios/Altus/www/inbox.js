'use strict';

function installAltusInbox(mobile, call) {
  const app = () => window.Altus;
  const report = error => app()?.showToast(error.message || 'Upload failed', 'error');
  let work = Promise.resolve();
  let progressBar = null;
  let activeID = null;

  function menuAction(label, action) {
    const button = document.createElement('button');
    button.className = 'dropdown-item';
    button.textContent = label;
    button.hidden = true;
    document.getElementById('actionUploadFile').after(button);
    button.onclick = () => {
      const folder = app().state.currentFolderId;
      enqueue(() => process(action, folder));
    };
    return button;
  }

  const shared = menuAction('Upload shared files here', 'shared');
  const retry = menuAction('Retry uploads', 'retry');

  // Serialize batches as well as individual files. Picker dismissal and returning
  // to the app can both signal the same inbox update.
  function enqueue(operation) {
    work = work.then(operation).catch(report);
    return work;
  }

  mobile.uploadProgress = (id, fraction) => {
    if (id === activeID && progressBar) progressBar.style.transform = 'scaleX(' + fraction + ')';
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

    const list = ui.dom.uploadQueueList;
    list.replaceChildren();
    ui.dom.uploadQueueWidget.classList.add('visible');
    list.style.display = 'flex';
    let completed = 0;
    const user = ui.state.user;
    for (const [index, file] of files.entries()) {
      if (!ui.state.user || ui.state.user.id !== user.id) break;
      ui.dom.uploadQueueTitleText.textContent = 'Uploading ' + (index + 1) + ' of ' + files.length;
      const row = ui.createQueueItemDOM(file);
      list.prepend(row);
      activeID = file.id;
      progressBar = row.querySelector('.upload-progress-bar');
      const icon = row.querySelector('.upload-item-status-icon');
      const cancel = document.createElement('button');
      cancel.className = 'btn-icon-subtle';
      cancel.textContent = 'Cancel';
      cancel.setAttribute('aria-label', 'Cancel upload of ' + file.name);
      cancel.onclick = () => call('cancelUpload', { id: file.id }).catch(report);
      row.querySelector('.upload-queue-item-info').append(cancel);
      try {
        await call('upload', { id: file.id, folder: file.folder ?? folder });
        completed++;
        progressBar.style.transform = 'scaleX(1)';
        progressBar.classList.add('complete');
        icon.textContent = 'check_circle';
        icon.classList.add('success');
      } catch (error) {
        progressBar.classList.add('failed');
        icon.textContent = 'error';
        icon.classList.add('error');
        icon.title = error.message;
        ui.showToast(file.name + ' · ' + error.message, 'error');
      } finally {
        cancel.remove();
        icon.classList.remove('pending');
        activeID = null;
        progressBar = null;
      }
    }
    ui.dom.uploadQueueTitleText.textContent = completed + ' of ' + files.length + ' uploaded';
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
