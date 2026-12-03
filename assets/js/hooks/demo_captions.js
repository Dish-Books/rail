export const DemoCaptions = {
  mounted() {
    this.beats = JSON.parse(this.el.dataset.beats || "[]");
    this.caption = this.el.querySelector("#demo-caption");

    const rendered = this.el.querySelector("video");
    this.video = document.createElement("video");
    for (const { name, value } of rendered.attributes) this.video.setAttribute(name, value);
    this.video.src = rendered.dataset.src;
    rendered.replaceWith(this.video);

    this.onTime = () => this.paint(this.video.currentTime * 1000);
    this.video.addEventListener("timeupdate", this.onTime);
    this.video.addEventListener("seeked", this.onTime);

    this.onSeek = (event) => {
      const row = event.target.closest("[data-at-ms]");
      if (!row) return;

      this.video.currentTime = Number(row.dataset.atMs) / 1000;
      this.video.play();
    };
    document.addEventListener("click", this.onSeek);

    this.paint(0);
  },

  destroyed() {
    this.video.removeEventListener("timeupdate", this.onTime);
    this.video.removeEventListener("seeked", this.onTime);
    document.removeEventListener("click", this.onSeek);
  },

  paint(atMs) {
    const playing = this.beats.filter((beat) => beat.at_ms <= atMs).pop();

    this.caption.textContent = playing ? playing.text : "";

    document.querySelectorAll("[data-at-ms]").forEach((row) => {
      if (playing && Number(row.dataset.atMs) === playing.at_ms) {
        if (!row.hasAttribute("aria-current")) row.scrollIntoView?.({ block: "nearest" });
        row.setAttribute("aria-current", "true");
      } else {
        row.removeAttribute("aria-current");
      }
    });
  }
};
