'use strict';

const { contextBridge, ipcRenderer } = require('electron');

// Shim macOS WKWebView messageHandlers so the shared settings.html runs identically on Windows.
contextBridge.exposeInMainWorld('webkit', {
  messageHandlers: {
    agyPet: {
      postMessage(payload) {
        ipcRenderer.send('settings:msg', payload);
      }
    },
    pick3DModel: {
      postMessage(payload) {
        ipcRenderer.send('settings:msg', Object.assign({ type: 'pick3DModel' }, payload || {}));
      }
    }
  }
});

ipcRenderer.on('settings:eval', (_ev, { method, arg }) => {
  try {
    const api = window.agySettings;
    if (api && typeof api[method] === 'function') {
      api[method](arg);
    }
  } catch (err) {
    console.error('[agy-pet settings eval]', method, err);
  }
});
