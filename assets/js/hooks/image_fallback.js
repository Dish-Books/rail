export const ImageFallback = {
  mounted() {
    const img = this.el.querySelector("img");

    if (img.complete && img.naturalWidth > 0) return this.loaded(img);
    if (img.complete && img.currentSrc) return this.failed();

    img.addEventListener("load", () => this.loaded(img), { once: true });
    img.addEventListener("error", () => this.failed(), { once: true });
  },

  loaded(img) {
    this.js().setAttribute(
      this.el,
      "style",
      `--natural-width: ${img.naturalWidth}; --natural-height: ${img.naturalHeight}`
    );
    this.js().setAttribute(this.el, "data-image", "loaded");
  },

  failed() {
    this.js().setAttribute(this.el, "data-image", "failed");
  }
};
