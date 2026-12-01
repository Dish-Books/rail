import { calculateNextItem } from "./menu_keys.js";

const GAP = 4;
const MARGIN = 8;

export function calculateMenuPosition(trigger, menu, viewport) {
  const below = trigger.bottom + GAP;
  const above = trigger.top - GAP - menu.height;
  const fits = below + menu.height <= viewport.height - MARGIN;
  const roomier = viewport.height - trigger.bottom >= trigger.top;
  const top = fits || roomier ? below : above;
  const maxTop = viewport.height - menu.height - MARGIN;
  const maxLeft = viewport.width - menu.width - MARGIN;

  return {
    top: Math.max(MARGIN, Math.min(top, maxTop)),
    left: Math.max(MARGIN, Math.min(trigger.left, maxLeft))
  };
}

export function calculateAwayAction({ inMenu, onTrigger, picking }) {
  if (inMenu) return "none";
  if (picking) return "stop";
  return onTrigger ? "none" : "close";
}

export function returnFocus(doc, trigger) {
  const focusTrigger = () => trigger?.focus({ preventScroll: true });
  const watching = new AbortController();
  const { signal } = watching;

  focusTrigger();
  doc.addEventListener(
    "phx:update",
    () => {
      if (doc.activeElement !== doc.body) return;
      watching.abort();
      focusTrigger();
    },
    { signal }
  );
  doc.addEventListener("keydown", () => watching.abort(), { capture: true, signal });
  doc.addEventListener("pointerdown", () => watching.abort(), { capture: true, signal });
}

export const StatusMenu = {
  mounted() {
    this.triggerEl = this.trigger();
    this.place = () => this.position();
    this.keepOpen = () => {
      if (this.shown) this.show();
    };
    this.onKey = (event) => this.step(event);
    this.onAway = (event) => this.closeOnAway(event);
    this.onEscape = (event) => this.holdEscape(event);

    this.reveal();

    window.addEventListener("scroll", this.place, true);
    window.addEventListener("resize", this.place);
    document.addEventListener("phx:update", this.keepOpen);
    document.addEventListener("click", this.onAway, true);
    document.addEventListener("keydown", this.onEscape, true);
    this.el.addEventListener("keydown", this.onKey);
  },

  updated() {
    this.reveal();
    if (!this.shown) return;
    this.show();
    if (this.el.offsetHeight !== this.height) this.position();
    if (document.activeElement === document.body) this.focusCurrent();
  },

  destroyed() {
    window.removeEventListener("scroll", this.place, true);
    window.removeEventListener("resize", this.place);
    document.removeEventListener("phx:update", this.keepOpen);
    document.removeEventListener("click", this.onAway, true);
    document.removeEventListener("keydown", this.onEscape, true);
    if (this.shown && document.activeElement === document.body) returnFocus(document, this.triggerEl);
  },

  trigger() {
    return document.getElementById(this.el.dataset.trigger);
  },

  reveal() {
    if (this.shown || !this.el.querySelector("button")) return;
    const active = document.activeElement;
    if (active !== document.body && !this.triggerEl?.contains(active)) {
      this.pushEventTo(this.el, "close");
      return;
    }
    this.shown = true;
    this.show();
    this.position();
    this.focusCurrent();
  },

  show() {
    if (this.el.isConnected && !this.el.matches(":popover-open")) this.el.showPopover();
  },

  position() {
    const trigger = this.trigger();
    if (!trigger) return;

    const { top, left } = calculateMenuPosition(trigger.getBoundingClientRect(), this.el.getBoundingClientRect(), {
      width: window.innerWidth,
      height: window.innerHeight
    });
    this.el.style.top = `${top}px`;
    this.el.style.left = `${left}px`;
    this.height = this.el.offsetHeight;
  },

  picking() {
    return this.el.querySelector('[role="menuitem"].phx-click-loading') !== null;
  },

  closeOnAway(event) {
    const action = calculateAwayAction({
      inMenu: this.el.contains(event.target),
      onTrigger: Boolean(this.trigger()?.contains(event.target)),
      picking: this.picking()
    });
    if (action === "stop") {
      event.preventDefault();
      event.stopPropagation();
    }
    if (action === "close") this.pushEventTo(this.el, "close");
  },

  holdEscape(event) {
    if (event.key === "Escape" && this.picking()) event.stopPropagation();
  },

  items() {
    return Array.from(this.el.querySelectorAll("button"));
  },

  focusCurrent() {
    (this.el.querySelector('[aria-current="true"]') ?? this.items()[0])?.focus();
  },

  step(event) {
    const items = this.items();
    const next = calculateNextItem(items.indexOf(document.activeElement), items.length, event.key);
    if (next === null) return;
    event.preventDefault();
    items[next].focus();
  }
};
