// The helper accepts image names. Resolve common localized names before
// the first read so opening, observing and acting target the same process.
// Leave other names, paths and AppUserModelIDs to the native/Start menu lookup.
export const windowsNames = {
  resolve(app) {
    if (typeof app !== 'string') return app;
    switch (app.trim().toLowerCase()) {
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
