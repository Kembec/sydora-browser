// Netflix and Disney+ in Chromium (protected-video.js): that script has to
// run before the page's own, so the extension's background registers it,
// only while Sydora's setting is on.
// The background cannot ask Sydora, a page can: this script says hello
// through the console, Sydora answers with an "sydora-pv-config" DOM
// event ("on" or "off"), and the background gets the answer, with whether
// protected-video.js ran in this page. When that does not match the
// setting, the background loads the page once more.
(() => {
  let answered = false;
  document.addEventListener('sydora-pv-config', (event) => {
    if (event.detail !== 'on' && event.detail !== 'off') return;
    answered = true;
    // protected-video.js, in the page's world, cancels this event.
    const present = !document.dispatchEvent(new CustomEvent('sydora-pv-ping', { cancelable: true }));
    chrome.runtime.sendMessage({ sydora: 'protected-video', on: event.detail === 'on', present }).catch(() => {});
  });
  const hello = () => console.debug('__sydora_pv__ hello');
  hello();
  // Once more, in case Sydora did not know the page yet.
  for (const delay of [1000, 4000]) setTimeout(() => answered || hello(), delay);
})();
