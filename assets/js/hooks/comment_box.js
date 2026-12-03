export const KEPT_MS = 15000;

export function calculateReopenCommand(reopen, target) {
  const push = { event: reopen.event, value: reopen.value };
  if (target) push.target = target;
  return JSON.stringify([["push", push]]);
}

export function calculateTargetSelector(phxTarget, doc) {
  if (!phxTarget) return null;
  if (!/^\d+$/.test(phxTarget)) return phxTarget;
  const id = doc.querySelector(`[data-phx-component="${phxTarget}"]`)?.id;
  return id ? `[id="${id}"]` : undefined;
}

export function readReopen(json) {
  try {
    const reopen = JSON.parse(json);
    if (typeof reopen?.event !== "string") return null;
    const value = reopen.value && typeof reopen.value === "object" ? reopen.value : {};
    return { event: reopen.event, value };
  } catch (_unreadable) {
    return null;
  }
}

export function takeKept(kept, id, now) {
  for (const [key, entry] of kept) {
    if (now - entry.at > KEPT_MS) kept.delete(key);
  }

  const entry = kept.get(id);
  if (!entry) return null;
  kept.delete(id);
  return entry.body;
}

const kept = new Map();

export const CommentBox = {
  mounted() {
    this.reopen = readReopen(this.el.dataset.reopen);
    this.target = calculateTargetSelector(this.el.getAttribute("phx-target"), document);
    this.main = this.liveSocket.main;
    this.interrupted = false;

    const body = takeKept(kept, this.el.id, Date.now());
    if (body) this.restore(body);
  },

  disconnected() {
    this.interrupted = true;
  },

  reconnected() {
    this.interrupted = false;
  },

  destroyed() {
    if (!this.interrupted || !this.reopen || this.target === undefined) return;

    const { liveSocket, main, el, reopen, target } = this;
    kept.set(el.id, { body: el.querySelector("textarea")?.value ?? "", at: Date.now() });

    setTimeout(() => {
      if (liveSocket.main !== main) return;
      if (target && !document.querySelector(target)) return;
      liveSocket.execJS(main.el, calculateReopenCommand(reopen, target));
    }, 0);
  },

  restore(body) {
    const textarea = this.el.querySelector("textarea");
    if (!textarea || textarea.value === body) return;

    textarea.value = body;
    textarea.setSelectionRange(body.length, body.length);
    textarea.dispatchEvent(new Event("input", { bubbles: true }));
  }
};
