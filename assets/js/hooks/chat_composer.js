import { listenForPastedImages } from "./image_paste.js";

const MAX_HEIGHT = 160;

export const draftStore = {
  read(key) {
    try {
      return window.localStorage.getItem(key) || "";
    } catch {
      return "";
    }
  },
  write(key, value) {
    try {
      if (value.trim() === "") window.localStorage.removeItem(key);
      else window.localStorage.setItem(key, value);
    } catch {
    }
  }
};

export function hasPictures(form) {
  return form?.querySelector("[data-qa='image-chip']") != null;
}

export const ChatComposer = {
  mounted() {
    this.key = this.el.dataset.draftKey;
    this.restore();
    this.fit();

    this.el.addEventListener("keydown", (event) => {
      if (event.key !== "Enter" || event.shiftKey) return;

      if (event.isComposing || event.keyCode === 229) return;

      event.preventDefault();

      if (!this.el.disabled && (this.el.value.trim() !== "" || hasPictures(this.el.form))) {
        this.el.form?.requestSubmit();
      }
    });

    listenForPastedImages(this);

    this.el.addEventListener("input", () => {
      this.fit();
      if (this.key) draftStore.write(this.key, this.el.value);
    });

    this.el.form?.addEventListener("submit", () => {
      if (this.key) draftStore.write(this.key, "");
    });
  },

  restore() {
    const draft = this.key ? draftStore.read(this.key) : "";
    if (draft === "" || this.el.value !== "") return;

    this.el.value = draft;
    this.pushEventTo(this.el, "chat_input_change", { message: draft });
  },

  updated() {
    this.fit();
  },

  fit() {
    this.el.style.height = "auto";
    this.el.style.height = `${Math.min(this.el.scrollHeight, MAX_HEIGHT)}px`;
    this.el.style.overflowY = this.el.scrollHeight > MAX_HEIGHT ? "auto" : "hidden";
  }
};
