// Battleships — desktop app (Electron). This is what goes on Steam.
// The game itself is game/index.html; this file only opens the game window.
const { app, BrowserWindow, Menu, ipcMain, shell } = require("electron");
const path = require("path");

app.setName("Battleships");
let win = null;

function createWindow() {
  win = new BrowserWindow({
    width: 1600, height: 900, minWidth: 960, minHeight: 540,
    fullscreen: true,                       // games start full screen; the ⛶ button in the game switches to a window
    backgroundColor: "#020814",
    title: "Battleships",
    icon: path.join(__dirname, "icon.png"),
    show: false,
    webPreferences: {
      preload: path.join(__dirname, "preload.js"),
      contextIsolation: true, nodeIntegration: false, sandbox: true,
      backgroundThrottling: false,          // keep online matches running when you alt-tab
    },
  });
  Menu.setApplicationMenu(null);
  win.once("ready-to-show", () => win.show());
  win.loadFile(path.join(__dirname, "game", "index.html"));

  // links to websites open in the normal web browser, never inside the game window
  win.webContents.setWindowOpenHandler(({ url }) => { if (/^https?:/.test(url)) shell.openExternal(url); return { action: "deny" }; });
  win.webContents.on("will-navigate", (e, url) => { if (!url.startsWith("file:")) { e.preventDefault(); if (/^https?:/.test(url)) shell.openExternal(url); } });

  const tellFs = () => win.webContents.send("fs-changed", win.isFullScreen());
  win.on("enter-full-screen", tellFs); win.on("leave-full-screen", tellFs);
  win.webContents.on("did-finish-load", tellFs);
  // F11 also switches full screen
  win.webContents.on("before-input-event", (e, input) => {
    if (input.type === "keyDown" && input.key === "F11") { win.setFullScreen(!win.isFullScreen()); e.preventDefault(); }
  });
}

ipcMain.on("fs-toggle", () => { if (win) win.setFullScreen(!win.isFullScreen()); });
ipcMain.on("quit", () => app.quit());

// only one copy of the game at a time (two copies would share the same account)
if (!app.requestSingleInstanceLock()) app.quit();
else {
  app.on("second-instance", () => { if (win) { if (win.isMinimized()) win.restore(); win.focus(); } });
  app.whenReady().then(createWindow);
  app.on("window-all-closed", () => app.quit());
}
