export const formSubmitButton = (target) =>
  Array.from(target.form?.elements ?? []).find((element) => element.type === "submit") ?? null;

export const modalOpen = (doc) => doc.querySelector("div.fixed[id$='-modal'], [role='dialog']") !== null;

export const pageSaveButton = (target, doc) => {
  const page = doc.getElementById("project-settings");
  return page?.contains(target) ? doc.getElementById("save-project-button") : null;
};

export const submitsOnEnter = (event) =>
  event.key === "Enter" &&
  !(event.shiftKey || event.metaKey || event.ctrlKey || event.altKey) &&
  !(event.isComposing || event.keyCode === 229) &&
  !event.defaultPrevented &&
  event.target?.tagName === "TEXTAREA" &&
  !event.target.hasAttribute("data-external") &&
  !event.target.readOnly &&
  !event.target.disabled;

export const enterSubmitTarget = (textarea, doc) => {
  const pageSave = pageSaveButton(textarea, doc);
  if (pageSave) return pageSave;

  const button = formSubmitButton(textarea);
  if (button) return button;

  return textarea.form?.hasAttribute("phx-submit") ? textarea.form : null;
};

export const Shortcuts = {
  mounted() {
    this.handleKeyDown = (e) => {
      if (submitsOnEnter(e)) {
        const target = enterSubmitTarget(e.target, document);
        if (!target) return;

        e.preventDefault();
        if (target.tagName === "FORM") target.requestSubmit();
        else target.click();
        return;
      }

      const isInput = e.target.matches("input, textarea, select, [contenteditable='true']");

      if ((e.metaKey || e.ctrlKey) && (e.key === "n" || e.key === "N")) {
        if (!isInput) {
          e.preventDefault();
          if (modalOpen(document)) return;
          document.querySelector("[data-qa='global_capture_idea_button']")?.click();
        }
      }

      if ((e.metaKey || e.ctrlKey) && e.key === "Enter") {
        const pageSave = pageSaveButton(e.target, document);
        if (pageSave) {
          e.preventDefault();
          pageSave.click();
          return;
        }

        const modal = document.querySelector("[data-qa='capture_dialog'], #new-issue-modal");
        if (modal?.contains(e.target)) {
          e.preventDefault();
          formSubmitButton(e.target)?.click();
        }
      }
    };

    window.addEventListener("keydown", this.handleKeyDown);
  },

  destroyed() {
    window.removeEventListener("keydown", this.handleKeyDown);
  }
};
