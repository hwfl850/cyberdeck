ObjC.import('AppKit');
function hex(h, a) {
  const n = parseInt(h.slice(1), 16);
  const c = $.NSColor.colorWithSRGBRedGreenBlueAlpha(((n >> 16) & 255) / 255, ((n >> 8) & 255) / 255, (n & 255) / 255, a === undefined ? 1 : a);
  return $.NSKeyedArchiver.archivedDataWithRootObjectRequiringSecureCodingError(c, false, null);
}
const font = $.NSFont.fontWithNameSize('JetBrainsMonoNFM-Regular', 12) || $.NSFont.userFixedPitchFontOfSize(13);
const d = $.NSMutableDictionary.alloc.init;
const set = (k, v) => d.setObjectForKey(v, k);
set('name', 'Cyberpunk'); set('type', 'Window Settings'); set('ProfileCurrentVersion', 2.07);
set('BackgroundColor', hex('#0a0014', 0.88)); set('BackgroundBlur', 0.6);
set('TextColor', hex('#e0f7ff')); set('TextBoldColor', hex('#ffffff'));
set('CursorColor', hex('#ff00c8')); set('SelectionColor', hex('#5a1a8c'));
set('CursorType', 0); set('CursorBlink', true);
const ansi = {
  ANSIBlackColor: '#120a1f', ANSIRedColor: '#ff2a6d', ANSIGreenColor: '#05ffa1', ANSIYellowColor: '#f9f871',
  ANSIBlueColor: '#3d7bff', ANSIMagentaColor: '#ff00c8', ANSICyanColor: '#00f0ff', ANSIWhiteColor: '#d1d1e0',
  ANSIBrightBlackColor: '#6a5a8a', ANSIBrightRedColor: '#ff5c8a', ANSIBrightGreenColor: '#5dffc0',
  ANSIBrightYellowColor: '#fffb96', ANSIBrightBlueColor: '#7aa2ff', ANSIBrightMagentaColor: '#ff66e0',
  ANSIBrightCyanColor: '#7af8ff', ANSIBrightWhiteColor: '#ffffff'
};
Object.keys(ansi).forEach(k => set(k, hex(ansi[k])));
set('Font', $.NSKeyedArchiver.archivedDataWithRootObjectRequiringSecureCodingError(font, false, null));
set('FontAntialias', true); set('UseBrightBold', true);
set('columnCount', 110); set('rowCount', 32);
// Title bar shows only the custom title ("CYBERDECK"): no user/dir, process, args, size or tty.
['ShowWindowSettingsNameInTitle', 'ShowActiveProcessInTitle', 'ShowActiveProcessArgumentsInTitle',
 'ShowRepresentedURLInTitle', 'ShowRepresentedURLPathInTitle', 'ShowComponentsWhenTabHasCustomTitle',
 'ShowTTYNameInTitle', 'ShowDimensionsInTitle', 'ShowShellCommandInTitle', 'ShowCommandKeyInTitle'].forEach(k => set(k, false));
set('shellExitAction', 1); set('useOptionAsMetaKey', true);
const out = $.NSString.stringWithString(ObjC.unwrap($.NSProcessInfo.processInfo.environment.objectForKey('HOME')) + '/.cyberdeck/Cyberpunk.terminal');
d.writeToFileAtomically(out, true);
console.log('wrote', ObjC.unwrap(out), 'font=', ObjC.unwrap(font.fontName));
