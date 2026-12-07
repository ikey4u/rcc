const { app, BrowserWindow } = require('electron');
const assert = require('node:assert/strict');
const { readFileSync } = require('node:fs');

function assertProcessUsesLibc(pid) {
  const maps = readFileSync(`/proc/${pid}/maps`, 'utf8');
  assert(maps.split('\n').some(line => line.endsWith(' ' + process.env.EXPECT_LIBC)),
    `process ${pid} did not map the expected glibc`);
}

app.whenReady().then(async () => {
  assertProcessUsesLibc(process.pid);
  assert.equal(process.report.getReport().header.glibcVersionRuntime, '2.17');
  const window = new BrowserWindow({ show: false });
  await window.loadURL('data:text/html,<h1>Electron glibc 2.17</h1>');
  const text = await window.webContents.executeJavaScript('document.querySelector("h1").textContent');
  assert.equal(text, 'Electron glibc 2.17');
  const renderer = window.webContents.getOSProcessId();
  assert(renderer > 0 && renderer !== process.pid);
  assertProcessUsesLibc(renderer);
  console.log(`Electron ${process.versions.electron}, Chromium ${process.versions.chrome}: rendered on glibc 2.17`);
  app.exit(0);
}).catch((error) => {
  console.error(error);
  app.exit(1);
});
