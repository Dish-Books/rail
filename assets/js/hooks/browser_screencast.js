export const BrowserScreencast = {
  mounted() {
    this.handleEvent("browser:frame", ({ data }) => this.paint(data));
  },

  destroyed() {
    this.pending = null;
  },

  paint(data) {
    const next = new Image();

    next.onload = () => {
      if (this.pending !== next) return;

      this.el.src = next.src;
      this.el.dataset.live = "true";
    };

    this.pending = next;
    next.src = `data:image/jpeg;base64,${data}`;
  }
};
