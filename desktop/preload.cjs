const { contextBridge, ipcRenderer } = require('electron')

function listen(channel, callback) {
  const handler = (_event, value) => callback(value)
  ipcRenderer.on(channel, handler)
  return () => ipcRenderer.removeListener(channel, handler)
}

contextBridge.exposeInMainWorld('desktop', {
  request: (method, params = {}) => ipcRenderer.invoke('desktop:request', method, params),
  pick: kind => ipcRenderer.invoke('desktop:pick', kind),
  open: url => ipcRenderer.invoke('desktop:open', url),
  command: (command, value) => ipcRenderer.invoke('desktop:command', command, value),
  onChange: callback => listen('desktop:change', callback),
  onNavigate: callback => listen('desktop:navigate', callback)
})
