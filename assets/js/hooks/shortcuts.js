export const formSubmitButton = (target) =>
  Array.from(target.form?.elements ?? []).find((element) => element.type === "submit") ?? null;

export const modalOpen = (doc) => doc.querySelector("div.fixed[id$='-modal'], [role='dialog']") !== null;

export const pageSaveButton = (target, doc) => {
  const page = doc.getElementById("project-settings");
  return page?.contains(target) ? doc.getElementById("save-project-button") : null;
};

export const Shortcuts = {
  mounted() {
    this.handleKeyDown = (e) => {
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
