'use strict';

const { contextBridge, ipcRenderer } = require('electron');

contextBridge.exposeInMainWorld('agyWinPet', {
  send(channel, payload) {
    const allowed = [
      'pet:ready',
      'pet:drag-start',
      'pet:drag-move',
      'pet:drag-end',
      'pet:context-menu',
      'pet:scale-delta',
      'pet:open-settings',
      'pet:click',
      'pet:audio-stop',
      'bubble:close',
      'bubble:approve',
      'bubble:resize'
    ];
    if (allowed.includes(channel)) {
      ipcRenderer.send(channel, payload);
    }
  },
  on(channel, handler) {
    const allowed = [
      'pet:bootstrap',
      'pet:config',
      'pet:state',
      'pet:cue',
      'pet:play-motion',
      'pet:showcase',
      'pet:audio',
      'pet:audio-stop',
      'pet:metrics',
      'bubble:show',
      'bubble:approval',
      'bubble:quota',
      'bubble:hide',
      'bubble:scale'
    ];
    if (!allowed.includes(channel)) return () => {};
    const listener = (_ev, data) => handler(data);
    ipcRenderer.on(channel, listener);
    return () => ipcRenderer.removeListener(channel, listener);
  }
});
