// The only things the game page may ask the app to do: switch full screen and quit.
const { contextBridge, ipcRenderer } = require("electron");
contextBridge.exposeInMainWorld("desktop", {
  toggleFullscreen: () => ipcRenderer.send("fs-toggle"),
  quit: () => ipcRenderer.send("quit"),
  onFullscreen: cb => ipcRenderer.on("fs-changed", (_e, on) => cb(!!on)),
});
