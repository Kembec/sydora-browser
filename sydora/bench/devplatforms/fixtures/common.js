// Shared by the fixtures: the page's state in its title and in
// window.__bench, so the benchmark (CDP) and the tab list can read it.
window.__bench = { name: document.currentScript?.dataset.name || location.pathname, events: 0, state: "loading" };
function benchState(state, extra) {
  window.__bench.state = state;
  window.__bench.events += 1;
  if (extra) Object.assign(window.__bench, extra);
  document.title = `${window.__bench.name}: ${state}`;
}
function param(name, fallback) {
  const value = new URLSearchParams(location.search).get(name);
  return value === null ? fallback : value;
}
document.addEventListener("visibilitychange", () => { window.__bench.visibility = document.visibilityState; });
