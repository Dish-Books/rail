const lineOf = (button) => {
  const row = button.closest(".diff-line");
  const [oldLine, newLine] = row.querySelectorAll(".diff-num");

  return { kind: row.dataset.kind, oldLine: oldLine.textContent.trim(), newLine: newLine.textContent.trim() };
};

export const DiffSection = {
  mounted() {
    this.el.addEventListener("click", (event) => {
      const button = event.target.closest(".diff-comment-add");
      if (!button) return;

      const { kind, oldLine, newLine } = lineOf(button);

      this.pushEventTo(this.el.dataset.commentTarget, "open_diff_comment", {
        path: this.el.dataset.path,
        kind,
        old_line: oldLine,
        new_line: newLine
      });
    });

    const name = (event) => {
      const button = event.target.closest?.(".diff-comment-add");
      if (!button || button.title) return;

      const { kind, oldLine, newLine } = lineOf(button);
      const label = `Comment on line ${kind === "deleted" ? oldLine : newLine}`;

      button.title = label;
      button.setAttribute("aria-label", label);
    };

    this.el.addEventListener("pointerover", name);
    this.el.addEventListener("focusin", name);
  },

  beforeUpdate() {
    this.el.dispatchEvent(new CustomEvent("diff:section-before-update", { bubbles: true }));
  },

  updated() {
    this.el.dispatchEvent(new CustomEvent("diff:section-updated", { bubbles: true }));
  }
};
