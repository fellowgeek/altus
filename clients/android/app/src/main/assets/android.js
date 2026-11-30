'use strict';

// The native listener is available only to the packaged application origin.
window.altusAndroidEvent = (method, args) => {
  if (method === 'signedOut') { location.reload(); return; }
  if (method === 'notice') { window.Altus?.showToast(args[0], 'error'); return; }
  if (['syncStatus', 'openInbox', 'audioState', 'uploadProgress'].includes(method)) {
    window.AltusMobile?.[method](...args);
  }
};

window.altusAndroidBack = () => {
  const privacy = document.getElementById('androidPrivacy');
  if (privacy?.open) { privacy.close(); return true; }
  const app = window.Altus;
  if (!app || document.querySelector('#authOverlay.visible')) return false;
  if (app.state.preview.isOpen) { app.closePreview(); return true; }
  if (document.querySelector('.modal-backdrop.visible, .mobile-action-sheet.open, .dropdown-menu.visible, #fileContextMenu.visible')) {
    window.dispatchEvent(new KeyboardEvent('keydown', { key: 'Escape' }));
    return true;
  }
  if (document.querySelector('#appSidebar.open')) { document.querySelector('#sidebarCloseBtn').click(); return true; }
  if (!document.querySelector('#librarySearch').hidden) { document.querySelector('#searchToggle').click(); return true; }
  if (app.state.currentFolderId) {
    const current = app.state.allFolders?.find(row => Number(row.ID) === Number(app.state.currentFolderId));
    app.navigateToFolder(Number(current?.PARENT_ID) || 0);
    return true;
  }
  if (app.state.activeNav !== 'root') { app.setNav('root'); return true; }
  return false;
};

document.querySelectorAll('.privacy-policy-link').forEach(link => {
  link.addEventListener('click', event => {
    event.preventDefault();
    document.getElementById('androidPrivacy').showModal();
  });
});
