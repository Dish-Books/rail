export function calculateFocusTarget(doc, chipId, placeIds, view) {
  const seen = (element) => {
    const box = element?.getBoundingClientRect();
    return box !== undefined && box.bottom > view.top && box.top < view.bottom;
  };
  const chip = doc.getElementById(chipId);
  if (seen(chip)) return chip;
  return placeIds.map((id) => doc.getElementById(id)).find(seen) ?? chip;
}

export function handFocus(doc, hadFocus, chipId, placeIds, viewport) {
  if (!hadFocus || !doc.getElementById(chipId)) return;

  const settle = () => {
    if (doc.activeElement !== doc.body) return;
    calculateFocusTarget(doc, chipId, placeIds, viewport())?.focus({ preventScroll: true });
  };
  const watching = new AbortController();
  const { signal } = watching;

  settle();
  doc.addEventListener("phx:update", settle, { signal });
  doc.addEventListener("keydown", () => watching.abort(), { capture: true, signal });
  doc.addEventListener("pointerdown", () => watching.abort(), { capture: true, signal });
}

export function holdsPlace(target, button, row) {
  if (!target?.matches(":focus-visible")) return false;
  if (!row) return target === button;
  return row.contains(target) && !target.closest("[id^='status-picker-']");
}

export function restoreFocus(doc, hadFocus, focused, button) {
  if (!hadFocus || !button.isConnected || doc.activeElement !== doc.body) return;
  (focused?.isConnected ? focused : button).focus({ preventScroll: true });
}

export const StartFocus = {
  mounted() {
    this.row = this.el.closest("[id^='issue-card-']");
    this.notePlace();
    this.noteFocus(document.activeElement);
    this.onFocusIn = (event) => this.noteFocus(event.target);
    this.onPointerDown = () => {
      this.hadFocus = false;
    };
    this.onUpdate = () => restoreFocus(document, this.hadFocus, this.focused, this.el);
    document.addEventListener("focusin", this.onFocusIn);
    document.addEventListener("pointerdown", this.onPointerDown, true);
    document.addEventListener("phx:update", this.onUpdate);
  },

  updated() {
    this.notePlace();
  },

  destroyed() {
    document.removeEventListener("focusin", this.onFocusIn);
    document.removeEventListener("pointerdown", this.onPointerDown, true);
    document.removeEventListener("phx:update", this.onUpdate);
    const viewport = () =>
      document.getElementById("main-content")?.getBoundingClientRect() ?? { top: 0, bottom: window.innerHeight };
    handFocus(document, this.hadFocus, this.el.dataset.chip, this.placeIds, viewport);
  },

  noteFocus(target) {
    this.hadFocus = holdsPlace(target, this.el, this.row);
    if (!this.hadFocus) return;
    this.focused = target;
    this.notePlace();
  },

  notePlace() {
    const starts = [...document.querySelectorAll("[phx-hook=StartFocus]")].map((start) => start.id);
    const at = starts.indexOf(this.el.id);
    this.placeIds = [...starts.slice(at + 1), ...starts.slice(0, at).reverse()];
  }
};
