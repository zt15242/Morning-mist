import { setTimeout as delay } from 'node:timers/promises';

// Chrome may enable its accessibility tree only after the first UIA read.
// Retry the read (never the input) while only the browser frame is visible.
export function waitForWebContent(executor, sleep = delay) {
  const read = executor.ax.bind(executor);
  executor.ax = async (app, full = true) => {
    let tree = await read(app, full);
    if (!full || !['chrome.exe', 'msedge.exe'].includes(windowsNames.resolve(app)?.toLowerCase())) return tree;
    for (const ms of [400, 1000]) {
      if (!/\btab item\b/.test(tree) || /\bRootWebArea\b|\d+ document\b/.test(tree)) break;
      await sleep(ms);
      tree = await read(app, full);
    }
    return tree;
  };
}

// The helper accepts image names. Resolve common localized names before
// the first read so opening, observing and acting target the same process.
// Leave other names, paths and AppUserModelIDs to the native/Start menu lookup.
export const windowsNames = {
  resolve(app) {
    if (typeof app !== 'string') return app;
    switch (app.trim().toLowerCase()) {
      case 'google chrome':
      case 'chrome':
        return 'chrome.exe';
      case 'microsoft edge':
      case 'edge':
        return 'msedge.exe';
      case '画图':
      case '画图工具':
      case 'paint':
      case 'ms paint':
      case 'microsoft paint':
        return 'mspaint';
      case '记事本':
      case 'windows notepad':
        return 'notepad';
      default:
        return app;
    }
  },
};
