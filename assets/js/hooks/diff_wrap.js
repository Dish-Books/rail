const STORAGE_KEY = "diffWrap";

const storedWrap = () => (localStorage.getItem(STORAGE_KEY) === "wrap" ? "wrap" : "scroll");

const appliedWrap = () => (document.documentElement.hasAttribute("data-diff-wrap") ? "wrap" : "scroll");

const applyWrap = (wrap) => document.documentElement.toggleAttribute("data-diff-wrap", wrap === "wrap");

export const DiffWrap = {
  mounted() {
    this.sync();

    this.el.addEventListener("click", (event) => {
      const wrap = event.target.closest("[phx-value-wrap]")?.getAttribute("phx-value-wrap");
      if (!wrap || wrap === appliedWrap()) return;

      if (wrap === "wrap") {
        localStorage.setItem(STORAGE_KEY, wrap);
      } else {
        localStorage.removeItem(STORAGE_KEY);
      }

      window.dispatchEvent(new CustomEvent("diff:wrap-before"));
      applyWrap(wrap);
      window.dispatchEvent(new CustomEvent("diff:wrap-after"));
    });
  },

  reconnected() {
    this.sync();
  },

  sync() {
    const wrap = storedWrap();
    applyWrap(wrap);

    const pressed = this.el.querySelector("[aria-pressed='true']")?.getAttribute("phx-value-wrap");
    if (wrap !== pressed) this.pushEventTo(this.el.dataset.target, "select_diff_wrap", { wrap });
  }
};
