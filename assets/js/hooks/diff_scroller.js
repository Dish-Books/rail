const SETTLE_FRAMES = 3;
const SETTLE_CAP = 30;
const READER_SCROLLS = ["wheel", "touchstart", "keydown"];

const keyOf = (row) => {
  const { kind } = row.dataset;

  return kind === "added"
    ? `added:${row.querySelector(".diff-text")?.textContent}`
    : `${kind}:${row.querySelector(".diff-num").textContent}`;
};

export const DiffScroller = {
  mounted() {
    this.anchor = null;
    this.scrolledTo = null;
    this.pendingComment = null;
    this.settling = null;

    this.stopSettling = () => {
      this.settling = null;
      for (const type of READER_SCROLLS) this.el.removeEventListener(type, this.stopSettling);
    };

    this.honorScrollTo();

    this.handleEvent("diff:scroll_to", ({ path, id }) => (id ? this.scrollToComment(id) : this.scrollTo(path)));

    this.stuck = new IntersectionObserver(
      (entries) => {
        for (const entry of entries) entry.target.toggleAttribute("data-stuck", entry.intersectionRatio < 1);
      },
      { root: this.el, threshold: [1] }
    );

    this.el.addEventListener("diff:section-before-update", () => {
      if (!this.anchor) this.anchor = this.currentAnchor();
    });

    this.el.addEventListener("diff:section-updated", () => {
      if (this.retryComment()) {
        this.anchor = null;
        return;
      }

      this.restoreAnchor();
    });

    this.holdForWrap = () => {
      this.anchor = this.currentAnchor();
    };
    this.restoreForWrap = () => this.restoreAnchor();
    window.addEventListener("diff:wrap-before", this.holdForWrap);
    window.addEventListener("diff:wrap-after", this.restoreForWrap);

    this.watchHeaders();
  },

  destroyed() {
    this.stuck.disconnect();
    this.stopSettling();
    window.removeEventListener("diff:wrap-before", this.holdForWrap);
    window.removeEventListener("diff:wrap-after", this.restoreForWrap);
  },

  watchHeaders() {
    this.stuck.disconnect();

    for (const header of this.el.querySelectorAll("[data-qa='diff_file_header']")) {
      this.stuck.observe(header);
    }
  },

  beforeUpdate() {
    this.anchor = this.currentAnchor();
  },

  updated() {
    this.watchHeaders();

    if (this.honorScrollTo() || this.retryComment()) {
      this.anchor = null;
      return;
    }

    this.restoreAnchor();
  },

  restoreAnchor() {
    if (!this.anchor) return;

    const section = this.el.querySelector(`#${CSS.escape(this.anchor.id)}`);
    const row = section && this.anchor.key ? this.rowFor(section, this.anchor) : null;

    if (row) {
      this.el.scrollTop += this.offsetOf(row) - this.anchor.rowOffset;
    } else if (section) {
      this.el.scrollTop += this.offsetOf(section) - this.anchor.offset;
    }

    this.anchor = null;
  },

  rowFor(section, { key, rowOffset }) {
    let found = null;
    let distance = Infinity;

    for (const candidate of section.querySelectorAll(".diff-line")) {
      if (keyOf(candidate) !== key) continue;

      const away = Math.abs(this.offsetOf(candidate) - rowOffset);
      if (away < distance) [found, distance] = [candidate, away];
    }

    return found;
  },

  honorScrollTo() {
    const path = this.el.dataset.scrollTo;
    if (!path || path === this.scrolledTo) return false;
    if (!this.scrollTo(path)) return false;

    this.scrolledTo = path;
    return true;
  },

  scrollTo(path) {
    return this.jump(
      () => this.sectionFor(path),
      () => 0
    );
  },

  scrollToComment(id) {
    this.pendingComment = this.commentJump(id) ? null : id;
  },

  retryComment() {
    const id = this.pendingComment;
    this.pendingComment = null;

    return id ? this.commentJump(id) : false;
  },

  commentJump(id) {
    return this.jump(
      () => this.el.querySelector(`#${CSS.escape(id)}`),
      (comment) => {
        const header = comment.closest("[data-qa='diff_file_section']")?.querySelector("[data-qa='diff_file_header']");

        return (header ? header.offsetHeight : 0) + 8;
      }
    );
  },

  jump(find, under) {
    const target = find();
    if (!target) return false;

    this.el.scrollTop += this.offsetOf(target) - under(target);

    this.stopSettling();
    const token = {};
    this.settling = token;
    for (const type of READER_SCROLLS) this.el.addEventListener(type, this.stopSettling, { passive: true });
    this.settle(find, under, 0, token);

    return true;
  },

  settle(find, under, frame, token) {
    requestAnimationFrame(() => {
      if (this.settling !== token) return;

      const target = find();
      if (!target) return this.stopSettling();

      const offset = this.offsetOf(target) - under(target);
      const moved = Math.abs(offset) > 1;
      if (moved) this.el.scrollTop += offset;

      if ((moved || frame + 1 < SETTLE_FRAMES) && frame + 1 < SETTLE_CAP) {
        this.settle(find, under, frame + 1, token);
      } else {
        this.stopSettling();
      }
    });
  },

  sectionFor(path) {
    for (const section of this.sections()) {
      if (section.dataset.path === path) return section;
    }

    return null;
  },

  currentAnchor() {
    let section = null;

    for (const candidate of this.sections()) {
      const offset = this.offsetOf(candidate);

      if (offset <= 0 || section === null) section = candidate;
      if (offset > 0) break;
    }

    if (!section) return null;

    const row = this.rowAtTop(section);
    const anchor = { id: section.id, offset: this.offsetOf(section) };

    return row ? { ...anchor, key: keyOf(row), rowOffset: this.offsetOf(row) } : anchor;
  },

  rowAtTop(section) {
    const rows = section.querySelectorAll(".diff-line");
    const top = this.el.getBoundingClientRect().top;
    let low = 0;
    let high = rows.length;

    while (low < high) {
      const middle = (low + high) >> 1;

      if (rows[middle].getBoundingClientRect().bottom <= top) {
        low = middle + 1;
      } else {
        high = middle;
      }
    }

    return rows[low] || null;
  },

  sections() {
    return this.el.querySelectorAll("[data-qa='diff_file_section']");
  },

  offsetOf(element) {
    return element.getBoundingClientRect().top - this.el.getBoundingClientRect().top;
  }
};
