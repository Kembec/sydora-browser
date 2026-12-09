// sydora.kembec.com goes to sydora.kembec.com, as it did on GitHub Pages. Every
// other request is answered with one of the site's files.
export default {
  async fetch(request, env) {
    const url = new URL(request.url);
    if (url.hostname === "sydora.kembec.com") {
      url.hostname = "sydora.kembec.com";
      return Response.redirect(url.toString(), 301);
    }
    return env.ASSETS.fetch(request);
  },
};
