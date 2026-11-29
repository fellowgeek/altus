'use strict';

function installAltusInbox(mobile, call) {
  const link = document.createElement('button');
  link.className = 'dropdown-item';
  link.hidden = true;
  document.getElementById('actionUploadFile').after(link);
  link.onclick = () => mobile.openInbox();

  const dialog = document.createElement('dialog');
  dialog.className = 'modal-card mobile-inbox';
  dialog.setAttribute('aria-labelledby', 'inboxTitle');
  dialog.innerHTML = `<div class="modal-header"><h2 id="inboxTitle">Upload to Altus</h2></div>
    <div class="modal-body"><p id="inboxAccount"></p>
    <label class="form-label" for="inboxDestination">Destination folder</label>
    <select id="inboxDestination" class="form-input"></select>
    <div id="inboxItems"></div><p role="status" id="inboxMessage"></p></div>
    <div class="modal-footer"><button class="btn-secondary" id="inboxClose">Close</button></div>`;
  document.body.append(dialog);
  const select = dialog.querySelector('select');
  const list = dialog.querySelector('#inboxItems');
  const message = dialog.querySelector('#inboxMessage');
  dialog.querySelector('#inboxClose').onclick = () => dialog.close();

  const transfers = new Map();
  mobile.uploadProgress = (id, fraction) => {
    if (!transfers.has(id)) return;
    transfers.set(id, fraction);
    const indicator = list.querySelector(`progress[data-transfer="${CSS.escape(id)}"]`);
    if (indicator) indicator.value = fraction;
  };

  async function refresh() {
    const { items } = await call('inbox');
    link.hidden = !items.length;
    link.textContent = 'Shared files (' + items.length + ')';
    list.replaceChildren();
    for (const item of items) {
      const row = document.createElement('div');
      row.className = 'inbox-item';
      const label = document.createElement('span');
      label.textContent = item.name;
      row.append(label);
      const active = transfers.has(item.id);
      const progress = document.createElement('progress');
      progress.setAttribute('aria-label', 'Uploading ' + item.name);
      progress.max = 1;
      progress.value = transfers.get(item.id) || 0;
      progress.hidden = !active;
      progress.dataset.transfer = item.id;
      row.append(progress);
      for (const [action, title] of [['upload', 'Upload'], ['discard', 'Discard'], ['cancelUpload', 'Cancel']]) {
        const button = document.createElement('button');
        button.className = action === 'upload' ? 'btn-primary' : 'btn-secondary';
        button.textContent = title;
        button.hidden = action === 'cancelUpload' ? !active : active;
        button.disabled = action === 'upload' && mobile.offline;
        button.onclick = async () => {
          button.disabled = true;
          try {
            if (action === 'cancelUpload') { await call(action, { id: item.id }); return; }
            if (action === 'upload') {
              transfers.set(item.id, 0);
              message.textContent = 'Uploading ' + item.name + '…';
            }
            const folder = Number(select.value);
            const operation = call(action, { id: item.id, folder });
            if (action === 'upload') void refresh();
            await operation;
            message.textContent = action === 'upload' ? item.name + ' uploaded.' : item.name + ' discarded.';
            if (action === 'upload') await window.Altus.fetchCurrentFolder();
          } catch (error) {
            message.textContent = action === 'upload' ? error.message + ' Check the destination before retrying.' : error.message;
          } finally {
            if (action !== 'cancelUpload') {
              transfers.delete(item.id);
              await refresh();
            }
          }
        };
        row.append(button);
      }
      list.append(row);
    }
    return items.length;
  }
  mobile.openInbox = async () => {
    const app = window.Altus;
    if (!app?.state.user) return;
    select.replaceChildren(new Option('Home', '0'));
    for (const folder of app.state.allFolders) select.add(new Option(folder.PATH || folder.NAME, folder.ID));
    select.value = String(app.state.currentFolderId || 0);
    dialog.querySelector('#inboxAccount').textContent = app.state.user.username + ' · ' + mobile.server;
    message.textContent = '';
    if (await refresh() && !dialog.open) dialog.showModal();
  };
  document.addEventListener('visibilitychange', () => {
    if (!document.hidden) mobile.openInbox().catch(error => window.Altus?.showToast(error.message, 'error'));
  });
}
